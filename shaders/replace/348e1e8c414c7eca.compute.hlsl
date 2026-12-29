// 348e1e8c414c7eca, compute: CS_SkyMain_1d0e398e
// Full-screen procedural sky, atmosphere B-spline LUTs, night starfield, clouds, and haze composite.
//
// Interface (100% promoted; 5 contiguous .tsrvs bundled into 1 DW):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS, 8 DW; compute, no USER_ZERO)
//   - b128..b130, space1: promoted root CBVs (.cbvs, 6 DW): b128=(1,11), b129=(0,17), b130=(1,10)
//   - t128..t131, space1: promoted root raw SRVs (.srvs, 8 DW): cam, sky, exp, haze
//   - t0..t4,     space2: 5 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - u0,         space2: 1 descriptor-table texture UAV (.tuavs, 1 DW)
//   - s0..s1,     space0: 2 static immediate samplers (0 DW)
//   - Total root signature: 24 DW (saves 4 DW via promoted_bundle).
//
// Key lossless optimizations vs translated GFX10->DXIL (1,151 lines IR):
//   1. Eliminates @lds global + GroupMemoryBarrierWithGroupSync() + InterlockedAdd(lds, 32) wave-ID
//      emulation completely by using native [numthreads(8, 8, 1)] SV_GroupThreadID (and true 2x2 quads
//      for star SampleGrad derivatives).
//   2. Adds WaveActiveAllTrue(depth != 0.0f) early-out so opaque geometry waves exit immediately.
//   3. Defers starfield twinkle (2x sin + frac) and 3x3 star rotation matrix INSIDE `if (starsEnable != 0)`
//      (eliminated completely during daytime!).
//   4. Defers sky-LUT tangent frame (2x cross + 2x rsqrt) and acos polynomials INSIDE `if (!hitPlanet)`.
//   5. Replaces 6x QuadReadLaneAt + 4x fsub for cloud screen-UV gradient with exact analytical screen ddx/ddy.
//   6. Coalesces 4 overlapping camera basis raw loads into 3 aligned loads and shares vertical B-spline
//      axis math across both 4-tap sky atmosphere LUTs.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[1];
};

cbuffer CbSky : register(b128, space1)
{
    uint4 cb128[25];
};

cbuffer CbPlanet : register(b129, space1)
{
    uint4 cb129[3];
};

cbuffer CbCam : register(b130, space1)
{
    uint4 cb130[13];
};

ByteAddressBuffer bufCam  : register(t128, space1); // (1, 0)   84 B, shift [1:0]
ByteAddressBuffer bufSky  : register(t129, space1); // (0, 4) 1280 B, shift [3:2]
ByteAddressBuffer bufExp  : register(t130, space1); // (0, 2)   16 B, shift [5:4]
ByteAddressBuffer bufHaze : register(t131, space1); // (0, 5)  232 B, shift [7:6]

Texture2D<float4> texSkyLut1 : register(t0, space2); // (1, 5) moon sky LUT (192x108)
Texture2D<float4> texSkyLut0 : register(t1, space2); // (1, 6) sun sky LUT  (192x108)
Texture2D<float4> texStars   : register(t2, space2); // (1, 3) starfield / milky way
Texture2D<float4> texCloud   : register(t3, space2); // (1, 1) cloud / sky mask
Texture2D<float4> texDepth   : register(t4, space2); // (1, 8) depth buffer

RWTexture2D<float4> uavOut : register(u0, space2);   // (1, 9) additive HDR scene output

SamplerState sLinearClamp : register(s0, space0);    // filter=21, clamp
SamplerState sLinearWrap  : register(s1, space0);    // filter=21, wrap, mip_lod_bias=-0.5

static const float FLT_MIN_NRM = asfloat(0x00800000u);
static const float K_PI        = asfloat(0x40490fdbu);
static const float K_TWO_PI    = asfloat(0x40c90fdbu);
static const float K_HALF_PI   = asfloat(0x3fc90fdbu);
static const float K_RCP_PI    = asfloat(0x3ea2f983u);
static const float K_RCP_2PI   = asfloat(0x3e22f983u);
static const float K_SIXTH     = asfloat(0x3e2aaaabu);
static const float K_RCP_108   = asfloat(0x3c17b426u);
static const float K_RCP_192   = asfloat(0x3baaaaabu);
static const float NEG_001     = asfloat(0xba83126fu);
static const float POS_0005    = asfloat(0x3a03126fu);

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float frac_gcn(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3f7fffffu), f);
}

float gcn_sin(float rad)
{
    float t = rad * K_RCP_2PI;
    float r = mad(rad, K_RCP_2PI, -trunc(t));
    return sin((r - round(r)) * K_TWO_PI);
}

float acos_poly_pos(float a)
{
    float p = mad(asfloat(0xbc996e30u), a, asfloat(0x3d981627u));
    p = mad(a, p, asfloat(0xbe593484u));
    return mad(a, p, asfloat(0x3fc90da4u));
}

float3 median3(float3 v, float lo, float hi)
{
    return max(min(v, lo), min(max(v, lo), hi));
}

void bspline_1d(float f, float fl, float invSize, out float u01, out float u23, out float w01, out float w23)
{
    float omf  = 1.0f - f;
    float f2   = f * f;
    float omf2 = omf * omf;
    float f3   = f2 * f;
    float omf3 = omf2 * omf;
    float p1   = mad(3.0f, f3, mad(-6.0f, f2, 4.0f));
    w01 = K_SIXTH * mad(omf2, omf, p1);
    w23 = mad(-K_SIXTH, p1, mad(-K_SIXTH, omf3, 1.0f));
    u01 = invSize * mad(K_SIXTH * p1, rcp(w01), fl - 0.5f);
    u23 = invSize * mad(K_SIXTH * f3, rcp(w23), fl + 1.5f);
}

float3 sample_bspline_sky(
    Texture2D<float4> tex,
    float u01, float u23, float wu01, float wu23,
    float v01, float v23, float wv01, float wv23)
{
    float3 s00 = tex.SampleLevel(sLinearClamp, float2(u01, v01), 0.0f).xyz;
    float3 s10 = tex.SampleLevel(sLinearClamp, float2(u23, v01), 0.0f).xyz;
    float3 s01 = tex.SampleLevel(sLinearClamp, float2(u01, v23), 0.0f).xyz;
    float3 s11 = tex.SampleLevel(sLinearClamp, float2(u23, v23), 0.0f).xyz;
    float3 row0 = mad(s10, wu23, s00 * wu01);
    float3 row1 = mad(s11, wu23, s01 * wu01);
    return mad(row1, wv23, row0 * wv01);
}

[numthreads(8, 8, 1)]
void main(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID)
{
    uint2 pix   = (gid.xy << 3u) + gtid.xy;
    float depth = texDepth.Load(int3(pix, 0)).x;
    bool  isSky = (depth == 0.0f);
    if (WaveActiveAllTrue(!isSky) || !isSky)
    {
        return;
    }

    uint shiftWord = ud[0].x;
    uint sh128     = (shiftWord & 3u) << 2u;
    uint sh129     = shiftWord & 12u;

    // Non-overlapping camera basis + inverse viewport dimensions.
    float4 c16       = asfloat(bufCam.Load4(16u + sh128)); // 16,20,24,28
    float4 c32       = asfloat(bufCam.Load4(32u + sh128)); // 32,36,40,44
    float  c48       = asfloat(bufCam.Load(48u + sh128));  // 48
    float2 invScreen = asfloat(bufCam.Load2(76u + sh128)); // 76,80

    float2 pixC     = float2(pix) + 0.5f;
    float2 screenUV = pixC * invScreen;
    float  ndcX     = mad(screenUV.x, 2.0f, -1.0f);
    float  ndcY     = mad(screenUV.y, -2.0f, 1.0f);

    float3 rayRaw;
    rayRaw.x = mad(c16.x, ndcX, mad(ndcY, c16.y, c16.z));
    rayRaw.y = mad(c16.w, ndcX, mad(ndcY, c32.x, c32.y));
    rayRaw.z = mad(c32.z, ndcX, mad(ndcY, c32.w, c48));

    float  rayInvLen = rsqrt(max(mad(rayRaw.z, rayRaw.z, mad(rayRaw.x, rayRaw.x, rayRaw.y * rayRaw.y)), FLT_MIN_NRM));
    float3 farPos    = (20000.0f * rayRaw) * rayInvLen;
    float  farInvLen = rsqrt(max(mad(farPos.z, farPos.z, mad(farPos.x, farPos.x, farPos.y * farPos.y)), FLT_MIN_NRM));
    float3 viewDir   = farPos * farInvLen;

    // Planet sphere intersection test.
    float3 camWorld = asfloat(cb130[12].xyz);
    float4 planet   = asfloat(cb129[2]);
    float  pX       = NEG_001 * camWorld.x;
    float  pY       = NEG_001 * camWorld.y;
    float  pZ       = max(mad(NEG_001, camWorld.z, planet.x), planet.x + POS_0005);

    float3 rel  = float3(mad(NEG_001, camWorld.x, -planet.y),
                         mad(NEG_001, camWorld.y, -planet.z),
                         pZ - planet.w);
    float  a    = mad(viewDir.z, viewDir.z, mad(viewDir.x, viewDir.x, viewDir.y * viewDir.y));
    float  b    = 2.0f * mad(rel.z, viewDir.z, mad(rel.x, viewDir.x, rel.y * viewDir.y));
    float  c    = mad(-planet.x, planet.x, mad(rel.z, rel.z, mad(rel.x, rel.x, rel.y * rel.y)));
    float  disc = mad(b, b, (-4.0f * a) * c);
    bool   noHit = (a == 0.0f) || (disc < 0.0f);

    float hitT = -1.0f;
    if (!noHit)
    {
        float sd    = sqrt(disc);
        float inv2a = rcp(a + a);
        float t0    = legacy_mul(-b - sd, inv2a);
        float t1    = legacy_mul(sd - b, inv2a);
        if (t0 < 0.0f && t1 < 0.0f)
        {
            hitT = -1.0f;
        }
        else if (t0 < 0.0f)
        {
            hitT = max(0.0f, t1);
        }
        else if (t1 < 0.0f)
        {
            hitT = max(0.0f, t0);
        }
        else
        {
            hitT = max(0.0f, min(t0, t1));
        }
    }

    float3 sunDir  = asfloat(cb128[0].xyz);
    float3 moonDir = asfloat(cb128[1].xyz);
    float3 skyCol  = float3(0.0f, 0.0f, 0.0f);

    // Sky atmosphere B-spline LUTs (skipped when ray intersects planet body).
    if (!(hitT > 0.0f))
    {
        float  pLen2   = mad(pZ, pZ, mad(pX, pX, pY * pY));
        float  pInvLen = rsqrt(pLen2);
        float3 up      = float3(legacy_mul(pX, pInvLen), legacy_mul(pY, pInvLen), legacy_mul(pZ, pInvLen));

        float3 c1 = float3(mad(up.y, viewDir.z, -(up.z * viewDir.y)),
                           mad(up.z, viewDir.x, -(up.x * viewDir.z)),
                           mad(up.x, viewDir.y, -(up.y * viewDir.x)));
        float3 T1 = c1 * rsqrt(max(mad(c1.z, c1.z, mad(c1.x, c1.x, c1.y * c1.y)), FLT_MIN_NRM));

        float3 c2 = float3(mad(T1.y, up.z, -(T1.z * up.y)),
                           mad(T1.z, up.x, -(T1.x * up.z)),
                           mad(T1.x, up.y, -(T1.y * up.x)));
        float3 T2 = c2 * rsqrt(max(mad(c2.z, c2.z, mad(c2.x, c2.x, c2.y * c2.y)), FLT_MIN_NRM));

        float hSqrt    = sqrt(max(0.0f, mad(-planet.x, planet.x, pLen2)));
        float sinHoriz = legacy_mul(hSqrt, pInvLen);
        float sH       = sqrt(mad(-hSqrt, pInvLen, 1.0f));
        float pH       = acos_poly_pos(sinHoriz);
        float acosH    = (!(sinHoriz >= 0.0f)) ? mad(-sH, pH, K_PI) : (sH * pH);
        float elevRng  = K_PI - acosH;

        float VdotUp    = mad(viewDir.z, up.z, mad(viewDir.x, up.x, viewDir.y * up.y));
        float absVdotUp = abs(VdotUp);
        float sV        = sqrt(1.0f - absVdotUp);
        float pV        = acos_poly_pos(absVdotUp);
        float acosV     = (!(VdotUp >= 0.0f)) ? mad(-sV, pV, K_PI) : (sV * pV);
        float vCoord    = 1.0f - sqrt(mad(-acosV, rcp(elevRng), 1.0f));

        float sunT1  = mad(sunDir.z, T1.z, mad(sunDir.x, T1.x, sunDir.y * T1.y));
        float sunT2  = mad(sunDir.z, T2.z, mad(sunDir.x, T2.x, sunDir.y * T2.y));
        float uSun   = sqrt(saturate(mad(-0.5f * sunT2, rsqrt(mad(sunT2, sunT2, sunT1 * sunT1)), 0.5f)));

        float moonT1 = mad(moonDir.z, T1.z, mad(moonDir.x, T1.x, moonDir.y * T1.y));
        float moonT2 = mad(moonDir.z, T2.z, mad(moonDir.x, T2.x, moonDir.y * T2.y));
        float uMoon  = sqrt(saturate(mad(-0.5f * moonT2, rsqrt(mad(moonT2, moonT2, moonT1 * moonT1)), 0.5f)));

        float vTc = mad(108.0f, vCoord, -0.5f);
        float v01, v23, wv01, wv23;
        bspline_1d(frac_gcn(vTc), floor(vTc), K_RCP_108, v01, v23, wv01, wv23);

        float u0Fl = floor(mad(192.0f, uSun, -0.5f));
        float u01_s, u23_s, wu01_s, wu23_s;
        bspline_1d(mad(192.0f, uSun, -0.5f - u0Fl), u0Fl, K_RCP_192, u01_s, u23_s, wu01_s, wu23_s);

        float u1Fl = floor(mad(192.0f, uMoon, -0.5f));
        float u01_m, u23_m, wu01_m, wu23_m;
        bspline_1d(mad(192.0f, uMoon, -0.5f - u1Fl), u1Fl, K_RCP_192, u01_m, u23_m, wu01_m, wu23_m);

        float3 lutSun  = sample_bspline_sky(texSkyLut0, u01_s, u23_s, wu01_s, wu23_s, v01, v23, wv01, wv23);
        float3 lutMoon = sample_bspline_sky(texSkyLut1, u01_m, u23_m, wu01_m, wu23_m, v01, v23, wv01, wv23);

        float3 sunScale  = asfloat(bufSky.Load3(1240u + sh129));
        float3 moonScale = asfloat(bufSky.Load3(1264u + sh129));
        skyCol = max(0.0f, lutMoon * moonScale) + max(0.0f, lutSun * sunScale);
    }

    float starsEnable = asfloat(cb128[13].w);
    float skyMult     = asfloat(cb129[0].x);
    float skyMax      = asfloat(bufSky.Load(1224u + sh129));
    skyCol = median3(skyCol * skyMult, 0.0f, skyMax);

    // Night starfield + Milky Way (deferred completely during daytime).
    [branch]
    if (starsEnable != 0.0f)
    {
        float3 r5 = asfloat(cb128[5].xyz);
        float3 r6 = asfloat(cb128[6].xyz);
        float3 r7 = asfloat(cb128[7].xyz);
        float3 sdRaw = mad(r7, viewDir.z, mad(r6, viewDir.y, r5 * viewDir.x));
        float3 sd    = sdRaw * rsqrt(max(mad(sdRaw.z, sdRaw.z, mad(sdRaw.x, sdRaw.x, sdRaw.y * sdRaw.y)), FLT_MIN_NRM));

        float ax = abs(sd.x);
        float ay = abs(sd.y);
        float az = abs(sd.z);
        bool  majZ = (az >= ax) && (az >= ay);
        bool  majY = (ay >= ax);
        float ma   = majZ ? sd.z : (majY ? sd.y : sd.x);
        float invMa2 = rcp(abs(ma * 2.0f));

        float sc = majZ ? ((sd.z < 0.0f) ? -sd.x : sd.x) : (majY ? sd.x : ((sd.x < 0.0f) ? sd.z : -sd.z));
        float tc = majZ ? -sd.y : (majY ? ((sd.y < 0.0f) ? -sd.z : sd.z) : -sd.y);
        float2 starFaceUV = mad(invMa2, float2(sc, tc), 0.5f);

        float2 uvS0 = asfloat(cb128[23].w) * starFaceUV;
        float2 uvS1 = asfloat(cb128[24].w) * starFaceUV;

        float2 q0_0 = QuadReadLaneAt(uvS0, 0u);
        float2 ddx0 = QuadReadLaneAt(uvS0, 1u) - q0_0;
        float2 ddy0 = QuadReadLaneAt(uvS0, 2u) - q0_0;
        float  star0 = texStars.SampleGrad(sLinearWrap, uvS0, ddx0, ddy0).w;

        float2 q0_1 = QuadReadLaneAt(uvS1, 0u);
        float2 ddx1 = QuadReadLaneAt(uvS1, 1u) - q0_1;
        float2 ddy1 = QuadReadLaneAt(uvS1, 2u) - q0_1;
        float  star1 = texStars.SampleGrad(sLinearWrap, uvS1, ddx1, ddy1).y;

        bool yZero = (sd.y == 0.0f);
        bool xGe0  = (sd.x >= 0.0f);
        bool specialPole = yZero && xGe0;

        float bandU = 1.0f;
        if (WaveActiveAnyTrue(!specialPole))
        {
            float ratio = legacy_mul(sd.x, rcp(sd.y));
            float absR  = abs(ratio);
            bool  gt1   = !(absR <= 1.0f);
            float t     = gt1 ? rcp(absR) : absR;
            float t2    = t * t;
            float p     = mad(t2, asfloat(0x3caaae5fu), asfloat(0xbdae5a36u));
            p = mad(p, t2, asfloat(0x3e3876e2u));
            p = mad(p, t2, asfloat(0xbea91d04u));
            p = mad(p, t2, asfloat(0x3f7ff738u));
            float a = gt1 ? mad(-t, p, K_HALF_PI) : (t * p);
            if (!(ratio >= 0.0f))
            {
                a = asfloat(asuint(a) ^ 0x80000000u);
            }
            if (sd.y < 0.0f && xGe0)
            {
                a = a + K_PI;
            }
            else if (sd.y < 0.0f && sd.x < 0.0f)
            {
                a = a - K_PI;
            }
            float u = mad(K_RCP_PI, a, 0.5f);
            if (yZero && sd.x < 0.0f)
            {
                u = 0.0f;
            }
            bandU = specialPole ? 1.0f : u;
        }

        float starBand = texStars.SampleLevel(sLinearWrap, float2(bandU, mad(sd.z, 0.5f, 0.5f)), 0.0f).x;

        // Screen-space star twinkle noise (only needed when stars are enabled).
        float nArg   = mad(asfloat(0x414fd639u), screenUV.x, asfloat(0x429c774cu) * screenUV.y);
        float nFrac  = frac_gcn(asfloat(0x472aee8cu) * gcn_sin(nArg));
        float twSin  = abs(gcn_sin(mad(K_PI, nFrac, asfloat(cb128[0].w))));
        float elevT  = saturate(mad(-asfloat(cb128[16].w), farPos.z, 1.0f));
        float twinkle = mad(elevT * elevT, twSin - 1.0f, 1.0f);
        float twinkleRemap = saturate(mad(mad(twinkle, 2.0f, -1.0f), asfloat(cb128[22].z), asfloat(cb128[22].w)));

        float moonDot  = mad(moonDir.z, viewDir.z, mad(moonDir.x, viewDir.x, moonDir.y * viewDir.y));
        float moonMask = select(asfloat(cb128[22].x) < moonDot, 0.0f, 1.0f);
        float elevFade = saturate(asfloat(cb128[14].w) * farPos.z);
        float elevFade2 = elevFade * elevFade;

        float oneMinusAz = 1.0f - az;
        float sA      = (star0 * star0) * twinkle;
        float sB      = ((star1 * star1) * twinkleRemap) * mad(asfloat(cb128[4].w) - 1.0f, sqrt(az), 1.0f);
        float milky   = saturate(asfloat(cb128[2].w) * oneMinusAz) * starBand;
        float starAmt = (sA * milky) * saturate(asfloat(cb128[3].w) * oneMinusAz);
        float milky3  = (milky * milky) * milky;

        float3 starRGB = mad(asfloat(cb128[2].xyz), milky3,
                         mad(asfloat(cb128[4].xyz), sB, asfloat(cb128[3].xyz) * starAmt));
        skyCol = mad(starRGB * elevFade2, moonMask, skyCol);
    }

    // Cloud / atmospheric haze + exposure + additive HDR write.
    float  sunDot    = mad(sunDir.z, viewDir.z, mad(sunDir.x, viewDir.x, sunDir.y * viewDir.y));
    float2 cloudUV   = screenUV + screenUV;
    float  cloudMask = texCloud.SampleGrad(sLinearWrap, cloudUV,
                                           float2(invScreen.x * 2.0f, 0.0f),
                                           float2(0.0f, invScreen.y * 2.0f)).x;

    float  hazeAmt  = asfloat(cb128[15].w) * saturate(asfloat(0x3ee8ba2eu) * (sunDot + asfloat(0x3f99999au)));
    uint   sh131    = (shiftWord >> 4u) & 12u;
    uint   sh130    = (shiftWord >> 2u) & 12u;
    float3 hazeCol  = asfloat(bufHaze.Load3(216u + sh131));
    float  expScale = asfloat(bufExp.Load(4u + sh130));

    float3 col      = mad(asfloat(cb128[14].xyz), cloudMask, skyCol) + asfloat(cb128[15].xyz);
    float3 finalRGB = expScale * mad(hazeCol, hazeAmt, col);
    float  luma     = mad(asfloat(0x3d93a92au), finalRGB.b,
                      mad(asfloat(0x3e59999au), finalRGB.r, asfloat(0x3f372474u) * finalRGB.g));

    if (any(float4(finalRGB, luma) > 0.0f))
    {
        uavOut[pix] = uavOut[pix] + float4(finalRGB, luma);
    }
}
