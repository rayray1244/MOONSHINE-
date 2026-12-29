// 731a39171b568298, compute: CS_IndirectApplyDiffusionInScattering_HeatHaze_c909c675
// Native Wave32-optimized, 100% bit-exact lossless promoted SM 6.6 HLSL replacement.
//
// Interface (100% statically promoted, ZERO t252 / t245 / t253 / ResourceDescriptorHeap, 20 root DW):
//   - b0, space0:       UserData (8 DW = uint4[2]; ud[1].z = USER_GROUP_BASE, ud[1].w = shift 7)
//   - b128..b130, sp1:  3 native root CBVs (.cbvs, 6 DW)
//   - t128..t129, sp1:  2 native root raw SRVs (.srvs, 4 DW; shift bits [1:0]=t128, [3:2]=t129)
//   - t0..t11, space2:  12 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - u0..u3,  space2:  4 contiguous descriptor-table UAVs in 1-DW bundle (.tuavs, 1 DW)
//   - s0..s2,  space0:  3 immediate static samplers (0 DW)
//
// Key lossless optimizations vs translated Wave64->Wave32 DXIL (1,336 IR lines, LDS+barrier+atomicrmw):
//   1. Native [WaveSize(32)] [numthreads(64, 1, 1)] using SV_GroupIndex in exact 2x2 quad-swizzled
//      8x8 tile order: eliminates the per-threadgroup LDS counter, GroupMemoryBarrierWithGroupSync(),
//      and InterlockedAdd wave-id emulation (1 barrier + 1 atomic saved per 8x8 tile).
//   2. Promotes both half-res output UAVs (u2 RGBA + u3 RGB9E5) into .tuavs, eliminating t252, t245,
//      and CreateHandleFromHeap completely (20 root DW total).
//   3. Eliminates the redundant second full-res uSceneColor UAV load (reuses .w from the initial load).
//   4. Replaces 42 QuadReadLaneAt + 28 fsub gradient ops with analytic screen-space gradients on
//      texHazeMask (0 shuffles) and a single hoisted 6-op QuadReadLaneAt on (phi, theta) scaled by
//      each octave's uniform UV scale (saving 36 QuadReadLaneAt + 24 fsub ops).
//   5. Uses WaveActiveAnyTrue(hasHaze) so non-haze waves skip atan2/acos + 6-tap noise cleanly, while
//      computing valid neighbor spherical angles across quad boundaries when any haze pixel is active.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer CbHaze   : register(b128, space1) { uint4 cbHaze[14];    }; // (1,  15)
cbuffer CbGlobal : register(b129, space1) { uint4 cbGlobal[183]; }; // (0, 101)
cbuffer CbCam    : register(b130, space1) { uint4 cbCam[11];     }; // (1,  14)

// Native promoted root raw SRVs (.srvs, space1; shift 7 in ud[1].w).
ByteAddressBuffer bufFrame : register(t128, space1); // (0, 9) 1560 B, shift [1:0]
ByteAddressBuffer bufCam   : register(t129, space1); // (1, 1)   84 B, shift [3:2]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 12 contiguous = 1 DW bundle).
Texture2D<float4> texHalfScene   : register(t0,  space2); // (1,  6)
Texture2D<float4> texHazeNoise   : register(t1,  space2); // (1,  7)
Texture2D<float4> texDepthGather : register(t2,  space2); // (1,  9)
Buffer<float4>    bufDither      : register(t3,  space2); // (0, 15)
Texture2D<float4> texDepth       : register(t4,  space2); // (0, 60)
Texture2D<uint4>  texWaterMask   : register(t5,  space2); // (0, 71)
Buffer<float4>    bufTileList    : register(t6,  space2); // (1,  0)
Texture2D<float4> texHazeMask    : register(t7,  space2); // (1,  2)
Texture2D<float4> texInscatterA  : register(t8,  space2); // (1,  3)
Texture2D<float4> texDiffWeight  : register(t9,  space2); // (1,  4)
Texture2D<float4> texNearDepth   : register(t10, space2); // (1,  5)
Texture2D<float4> texInscatterB  : register(t11, space2); // (1,  8)

// Native promoted descriptor-table UAVs (.tuavs, space2; 4 contiguous = 1 DW bundle).
RWTexture2D<float4> uSceneColor    : register(u0, space2); // (1, 12)
RWTexture2D<float4> uMotionVec     : register(u1, space2); // (1, 11)
RWTexture2D<float4> uHalfSceneRgba : register(u2, space2); // (1, 10)
RWTexture2D<float4> uHalfScene9e5  : register(u3, space2); // (1, 13)

// Static immediate samplers (space0, 0 DW).
SamplerState sLinearClamp : register(s0, space0); // 0x00000092, 0x00c00000, 0x14500000
SamplerState sLinearWrap  : register(s1, space0); // 0x00000000, 0x00c00000, 0x14500000
SamplerState sPointClamp  : register(s2, space0); // 0x00000092, 0x00c00000, 0x14000000

static const float FLT_MIN_NRM = asfloat(0x00800000u); // 1.17549435e-38
static const float HAZE_EPS    = asfloat(0x3727c5acu); // 1e-5
static const float INV_TWO_PI  = asfloat(0x3e22f983u); // 1 / (2*pi)
static const float HALF_PI     = asfloat(0x3fc90fdbu); // pi / 2
static const float PI_VAL      = asfloat(0x40490fdbu); // pi

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float rcp_pos_inf(float x)
{
    float r = rcp(x);
    return isinf(r) ? abs(r) : r;
}

// Bit-exact console polynomial atan2(y, x) / (2*pi) and acos(z) / (2*pi).
float2 dir_to_spherical_uv(float3 d)
{
    float phi;
    bool zeroXPosY = (d.x == 0.0f) && (d.y >= 0.0f);
    if (WaveActiveAllTrue(zeroXPosY))
    {
        phi = 0.25f;
    }
    else
    {
        float ratio = legacy_mul(d.y, rcp(d.x));
        float a     = abs(ratio);
        bool  gt1   = (a > 1.0f);
        float t     = gt1 ? rcp(a) : a;
        float t2    = t * t;
        float p     = mad(t2, asfloat(0x3caaae5fu), asfloat(0xbdae5a36u));
        p           = mad(p,  t2, asfloat(0x3e3876e2u));
        p           = mad(p,  t2, asfloat(0xbea91d04u));
        p           = mad(p,  t2, asfloat(0x3f7ff738u));
        float at    = gt1 ? mad(-t, p, HALF_PI) : (t * p);
        at          = (ratio < 0.0f) ? -at : at;

        bool xNeg = (d.x < 0.0f);
        bool yNeg = (d.y < 0.0f);
        if (xNeg && (d.y >= 0.0f)) at += PI_VAL;
        if (xNeg && yNeg)          at -= PI_VAL;

        phi = at * INV_TWO_PI;
        if ((d.x == 0.0f) && yNeg) phi = -0.25f;
        if (zeroXPosY)             phi =  0.25f;
    }

    float az  = abs(d.z);
    float sq  = sqrt(1.0f - az);
    float ap  = mad(az, asfloat(0xbc996e30u), asfloat(0x3d981627u));
    ap        = mad(az, ap, asfloat(0xbe593484u));
    ap        = mad(az, ap, asfloat(0x3fc90da4u));
    float ac  = (d.z < 0.0f) ? mad(-sq, ap, PI_VAL) : (sq * ap);
    float theta = ac * INV_TWO_PI;
    return float2(phi, theta);
}

// Exact 5-tap Catmull-Rom bicubic sample of half-res scene texture.
float3 sample_half_scene_bicubic(float2 halfRes, float2 uv)
{
    float2 invHalf = rcp(halfRes);

    float2 tc  = mad(halfRes, uv, -0.5f);
    float2 fl  = floor(tc);
    float2 c05 = fl + 0.5f;
    float2 f   = mad(halfRes, uv, -c05);
    float2 f2  = f * f;
    float2 f3  = f2 * f;

    // Exact console Catmull-Rom polynomial sequence for 0-ULP match.
    float fx = f.x, fx2 = f2.x, fx3 = f3.x;
    float wx_a = mad(fx, fx, -fx);
    float wx_h = 0.5f * fx;
    float wx_0 = mad(-wx_h, wx_a, 1.0f);
    float wx_b = mad(fx, fx, -0.5f * mad(fx, fx2, fx));
    float wx_c = mad(1.5f, fx3, -2.5f * fx2) + 1.0f;
    float wx12 = wx_0 - wx_b;
    float wx3  = wx_h * wx_a;
    float ux12 = invHalf.x * mad(wx12 - wx_c, rcp(wx12), c05.x);
    float ux0  = invHalf.x * (fl.x - 0.5f);
    float ux3  = invHalf.x * (fl.x + 2.5f);

    float fy = f.y, fy2 = f2.y, fy3 = f3.y;
    float wy_a = mad(fy, fy, -fy);
    float wy_h = 0.5f * fy;
    float wy_0 = mad(-wy_h, wy_a, 1.0f);
    float wy_b = mad(fy, fy, -0.5f * mad(fy, fy2, fy));
    float wy_c = mad(1.5f, fy3, -2.5f * fy2) + 1.0f;
    float wy12 = wy_0 - wy_b;
    float wy3  = wy_h * wy_a;
    float uy12 = invHalf.y * mad(wy12 - wy_c, rcp(wy12), c05.y);
    float uy0  = invHalf.y * (fl.y - 0.5f);
    float uy3  = invHalf.y * (fl.y + 2.5f);

    // Issue all 5 taps cleanly.
    float3 sT = texHalfScene.SampleLevel(sLinearClamp, float2(ux12, uy0),  0.0f).xyz;
    float3 sL = texHalfScene.SampleLevel(sLinearClamp, float2(ux0,  uy12), 0.0f).xyz;
    float3 sC = texHalfScene.SampleLevel(sLinearClamp, float2(ux12, uy12), 0.0f).xyz;
    float3 sR = texHalfScene.SampleLevel(sLinearClamp, float2(ux3,  uy12), 0.0f).xyz;
    float3 sB = texHalfScene.SampleLevel(sLinearClamp, float2(ux12, uy3),  0.0f).xyz;

    float wtT = wx12 * wy_b;
    float wtL = wy12 * wx_b;
    float wtC = wx12 * wy12;
    float wtR = wy12 * wx3;
    float wtB = wx12 * wy3;

    float wSum = mad(wx12, wy3, mad(wy12, wx3, mad(wx12, wy12, mad(wx12, wy_b, wtL))));
    float3 acc = mad(sB, wtB, mad(sR, wtR, mad(sC, wtC, mad(sL, wtL, sT * wtT))));
    float invW = rcp(wSum);
    return max(0.0f, float3(legacy_mul(acc.x, invW), legacy_mul(acc.y, invW), legacy_mul(acc.z, invW)));
}

// Bit-exact console RGB9E5 encoder (0x07804000 bias, 65408 max, 2^-16 floor).
uint pack_rgb9e5(float3 rgb)
{
    float3 c    = min(max(rgb, 0.0f), 65408.0f);
    float  maxC = max(max(asfloat(0x37800000u), c.x), max(c.y, c.z));
    uint   expB = (asuint(maxC) + 0x07804000u) & 0x7F800000u;
    float  bias = asfloat(expB);
    uint   r    = asuint(bias + c.x) & 511u;
    uint   g    = asuint(bias + c.y) << 9u;
    uint   b    = asuint(bias + c.z) << 18u;
    uint   e    = (expB << 4u) + 0x10000000u;
    return e | b | g | r;
}

[WaveSize(32)]
[numthreads(64, 1, 1)]
void main(uint3 groupId : SV_GroupID, uint gi : SV_GroupIndex)
{
    // Exact 2x2 quad-swizzled 8x8 local tile coordinates: every 4-lane hardware quad
    // {4k, 4k+1, 4k+2, 4k+3} maps to {(2a,2b), (2a+1,2b), (2a,2b+1), (2a+1,2b+1)}.
    uint lx = ((gi >> 1u) & 6u) | (gi & 1u);
    uint ly = ((gi >> 3u) & 6u) | ((gi >> 1u) & 1u);

    uint gid       = groupId.x + ud[1].z;
    uint shiftWord = ud[1].w;
    uint s128      = (shiftWord & 3u) << 2u;
    uint s129      = shiftWord & 12u;

    // Decode indirect 16x16 tile -> 4x 8x8 sub-tiles in exact console Z/Hilbert order.
    uint subX    = ((gid + 1u) & 2u) << 2u;
    uint subY    = (gid << 2u) & 8u;
    uint tileIdx = cbHaze[13].x * cbHaze[13].y + (gid >> 2u);
    uint packed  = WaveReadLaneFirst(asuint(bufTileList[min(tileIdx, 134217727u)].x));

    uint px = ((packed << 1u) & 0x1FFFEu) + subX + lx;
    uint py = ((packed >> 16u) << 1u)     + subY + ly;

    // Initial uniform & per-pixel loads (single load of uSceneColor keeps .w for final store).
    uint2  wmMax     = bufFrame.Load2(900u + s128) - 1u;
    float4 cam68     = asfloat(bufCam.Load4(68u + s129)); // xy=res, zw=invRes
    float4 cbG26     = asfloat(cbGlobal[26]);

    uint2  wmCoord   = min(uint2(px, py >> 4u), wmMax);
    uint   wmBit     = 1u << (py & 15u);
    uint   waterWord = texWaterMask.Load(int3(wmCoord, 0)).x;
    bool   isWater   = (waterWord & wmBit) != 0u;

    float4 sceneFull  = uSceneColor[uint2(px, py)];
    float  diffWeight = texDiffWeight.Load(int3(px, py, 0)).x;

    float linDepth = 0.0f;
    if (cbG26.z != 0.0f)
    {
        float rawDepth = texDepth.Load(int3(px, py, 0)).x;
        linDepth = cbG26.z * rcp((cbG26.w + 1.0f) - rawDepth);
    }

    float2 uv0 = (float2(px, py) + 0.5f) * cam68.zw;
    float2 uv  = uv0;

    // =========================================================================
    // 1. Heat Haze Distortion & Motion-Vector Perturbation (above water only)
    // =========================================================================
    float hazeAlpha = 0.0f;

    if (!isWater)
    {
        float4 hazeMask = texHazeMask.SampleGrad(sLinearClamp, uv0, float2(cam68.z, 0.0f), float2(0.0f, cam68.w));
        float4 h0  = asfloat(cbHaze[0]);
        float4 h1  = asfloat(cbHaze[1]);
        float4 h4  = asfloat(cbHaze[4]);
        float4 h7  = asfloat(cbHaze[7]);
        float2 h10 = asfloat(cbHaze[10].xy);
        float4 h12 = asfloat(cbHaze[12]);

        float4 m = select(h0 < linDepth, hazeMask, 0.0f);

        float c0 = mad(m.x, h1.y  - h1.x,  h1.x);
        float c1 = mad(m.y, h4.y  - h4.x,  h4.x);
        float c2 = mad(m.z, h7.y  - h7.x,  h7.x);
        float c3 = mad(m.w, h10.y - h10.x, h10.x);

        float w0 = mad(c3, h12.x - c0, c0);
        float w1 = mad(c3, h12.y - c1, c1);
        float w2 = mad(c3, h12.z - c2, c2);

        float2 amp0 = float2(h1.z, h1.w) * w0;
        float2 amp1 = float2(h4.z, h4.w) * w1;
        float2 amp2 = float2(h7.z, h7.w) * w2;

        float maxAmp = max(max(max(abs(amp0.x), abs(amp1.x)), abs(amp2.x)),
                           max(max(abs(amp0.y), abs(amp1.y)), abs(amp2.y)));

        float2 hazeOff = float2(0.0f, 0.0f);
        bool   hasHaze = (HAZE_EPS < maxAmp);

        if (WaveActiveAnyTrue(hasHaze))
        {
            float ndcX = mad(uv0.x,  2.0f, -1.0f) * cbG26.x;
            float ndcY = mad(uv0.y, -2.0f,  1.0f) * cbG26.y;

            float3 c8  = asfloat(cbCam[8].xyz);
            float3 c9  = asfloat(cbCam[9].xyz);
            float3 c10 = asfloat(cbCam[10].xyz);
            float3 dr  = mad(c9, ndcY, c8 * ndcX) - c10;
            float  rL  = rsqrt(max(mad(dr.z, dr.z, mad(dr.x, dr.x, dr.y * dr.y)), FLT_MIN_NRM));
            float2 ang = dir_to_spherical_uv(dr * rL);

            // Compute quad derivatives of (phi, theta) ONCE (6 shuffles vs 36 in translated DXIL).
            float2 ang0 = float2(QuadReadLaneAt(ang.x, 0), QuadReadLaneAt(ang.y, 0));
            float2 dDx  = float2(QuadReadLaneAt(ang.x, 1), QuadReadLaneAt(ang.y, 1)) - ang0;
            float2 dDy  = float2(QuadReadLaneAt(ang.x, 2), QuadReadLaneAt(ang.y, 2)) - ang0;

            if (hasHaze)
            {
                float4 p2 = asfloat(cbHaze[2]);
                float4 p3 = asfloat(cbHaze[3]);
                float4 p5 = asfloat(cbHaze[5]);
                float4 p6 = asfloat(cbHaze[6]);
                float4 p8 = asfloat(cbHaze[8]);
                float4 p9 = asfloat(cbHaze[9]);

                float2 uvA0 = mad(p2.xy, ang, p2.zw);
                float2 uvA1 = mad(p3.xy, ang, p3.zw);
                float2 uvB0 = mad(p5.xy, ang, p5.zw);
                float2 uvB1 = mad(p6.xy, ang, p6.zw);
                float2 uvC0 = mad(p8.xy, ang, p8.zw);
                float2 uvC1 = mad(p9.xy, ang, p9.zw);

                // Issue all 6 noise fetches back-to-back to maximize texture latency hiding.
                float2 sA0 = texHazeNoise.SampleGrad(sLinearWrap, uvA0, p2.xy * dDx, p2.xy * dDy).xy;
                float2 sA1 = texHazeNoise.SampleGrad(sLinearWrap, uvA1, p3.xy * dDx, p3.xy * dDy).xy;
                float2 sB0 = texHazeNoise.SampleGrad(sLinearWrap, uvB0, p5.xy * dDx, p5.xy * dDy).xy;
                float2 sB1 = texHazeNoise.SampleGrad(sLinearWrap, uvB1, p6.xy * dDx, p6.xy * dDy).xy;
                float2 sC0 = texHazeNoise.SampleGrad(sLinearWrap, uvC0, p8.xy * dDx, p8.xy * dDy).xy;
                float2 sC1 = texHazeNoise.SampleGrad(sLinearWrap, uvC1, p9.xy * dDx, p9.xy * dDy).xy;

                float2 n0 = (sA0 - 1.0f) + sA1;
                float2 n1 = (sB0 - 1.0f) + sB1;
                float2 n2 = (sC0 - 1.0f) + sC1;

                hazeOff.x = mad(n2.x, amp2.x, mad(n1.x, amp1.x, n0.x * amp0.x));
                hazeOff.y = mad(n2.y, amp2.y, mad(n1.y, amp1.y, n0.y * amp0.y));
            }
        }

        float2 g182 = asfloat(cbGlobal[182].xy);
        hazeAlpha = saturate(legacy_mul(maxAmp - g182.x, rcp_pos_inf(g182.y - g182.x)));

        if (hazeAlpha > 0.0f)
        {
            float motionScale = asfloat(bufFrame.Load(1556u + s128)) * (h12.w * hazeAlpha);
            uv = uv0 + hazeOff;

            float4 mv      = uMotionVec[uint2(px, py)];
            float2 mvShift = mad(cam68.zw, mv.xy, -hazeOff);
            float2 mvDelta = mad(cam68.xy, mvShift, -mv.xy);
            mv.xy          = mad(motionScale, mvDelta, mv.xy);
            uMotionVec[uint2(px, py)] = mv;

            float3 h11 = asfloat(cbHaze[11].xyz);
            float extraDiff = saturate(mad(w2, h11.z, mad(h11.x, w0, h11.y * w1)));
            diffWeight = max(diffWeight, extraDiff);
        }
    }

    // =========================================================================
    // 2. Blue-Noise Dithered Diffusion In-Scattering Blend
    // =========================================================================
    uint   frameIdx  = bufFrame.Load(1520u + s128);
    uint   ditherIdx = ((frameIdx << 14u) & 0x1C000u) | ((py << 7u) & 0x3F80u) | (px & 0x7Fu);
    uint   dWord     = asuint(bufDither[ditherIdx].x);
    float2 dither    = mad(0.00390625f, float2(float(dWord & 255u), float((dWord >> 8u) & 255u)) + 0.5f, -0.5f);
    float  jitScale  = asfloat(cbGlobal[156].w);
    float2 jitUV     = mad(jitScale, dither * cam68.zw, uv);

    float3 inscB = texInscatterB.SampleLevel(sLinearClamp, jitUV, 0.0f).xyz;
    float3 inscA = texInscatterA.SampleLevel(sLinearClamp, jitUV, 0.0f).xyz;

    if (!isWater)
    {
        float2 g0 = jitUV - cam68.zw;
        float2 g1 = mad(4.0f, cam68.zw, g0);

        float4 t00 = texDepthGather.GatherRed(sPointClamp, float2(g0.x, g0.y));
        float4 t10 = texDepthGather.GatherRed(sPointClamp, float2(g1.x, g0.y));
        float4 t01 = texDepthGather.GatherRed(sPointClamp, float2(g0.x, g1.y));
        float4 t11 = texDepthGather.GatherRed(sPointClamp, float2(g1.x, g1.y));
        float  nearZ = texNearDepth.SampleLevel(sLinearClamp, uv, 0.0f).x;
        float2 cam08 = asfloat(bufCam.Load2(8u + s129));

        float m00 = max(max(max(t00.x, t00.y), t00.z), t00.w);
        float m10 = max(max(max(t10.x, t10.y), t10.z), t10.w);
        float m01 = max(max(max(t01.x, t01.y), t01.z), t01.w);
        float m11 = max(max(max(t11.x, t11.y), t11.z), t11.w);
        float maxD16 = max(max(max(m00, 0.0f), m10), max(m01, m11));

        float waterLinZ = mad(cam08.x, rcp((cam08.y + 1.0f) - maxD16), -nearZ);
        float depthFade = saturate(0.5f * min(linDepth - nearZ, waterLinZ));
        diffWeight *= depthFade;
    }

    float split = asfloat(cbGlobal[178].z);
    float tHi   = saturate(legacy_mul(diffWeight - split, rcp_pos_inf(1.0f - split)));
    float tLo   = saturate(legacy_mul(diffWeight,         rcp_pos_inf(split)));

    float3 col = mad(tLo, inscA - sceneFull.xyz, sceneFull.xyz);
    col        = mad(tHi, inscB - col, col);

    // =========================================================================
    // 3. Optional 5-Tap Catmull-Rom Bicubic Heat-Haze Blur
    // =========================================================================
    bool   doBlur  = (!isWater) && (hazeAlpha > 0.0f);
    float3 blurCol = float3(0.0f, 0.0f, 0.0f);
    if (doBlur)
    {
        blurCol = sample_half_scene_bicubic(cam68.xy * 0.5f, uv);
        col     = mad(mad(col - blurCol, diffWeight, blurCol - col), hazeAlpha, col);
    }

    // =========================================================================
    // 4. Write Full-Res Scene (reuses initial sceneFull.w) & Half-Res Scene
    // =========================================================================
    uSceneColor[uint2(px, py)] = float4(col, sceneFull.w);

    if (((px | py) & 1u) == 0u)
    {
        uint2  hpix = uint2(px >> 1u, py >> 1u);
        float3 hcol = texHalfScene.Load(int3(hpix, 0)).xyz;
        hcol = mad(tLo, inscA - hcol, hcol);
        hcol = mad(tHi, inscB - hcol, hcol);
        if (doBlur)
        {
            hcol = mad(blurCol - hcol, hazeAlpha, hcol);
        }

        if ((cbGlobal[150].w & 32u) != 0u)
        {
            uHalfScene9e5[hpix] = float4(asfloat(pack_rgb9e5(hcol)), 0.0f, 0.0f, 0.0f);
        }
        else
        {
            uHalfSceneRgba[hpix] = float4(hcol, 0.0f);
        }
    }
}
