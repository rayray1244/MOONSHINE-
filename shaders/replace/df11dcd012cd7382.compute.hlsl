// df11dcd012cd7382, compute: CS_TAA2_Resolve_dcad0c81 (TAA2 temporal resolve + flicker/aliasing detection + mask resolve).
//
// 100% bit-exact lossless native [WaveSize(32)] [numthreads(8, 8, 1)] promoted HLSL replacement.
//
// Interface (20 root DWORDs total, ZERO t252/t253):
// - b0, space0: UserData (8 dwords): ud[1].z (dword 6) = USER_PROMOTED_SRV_SHIFTS
// - b128..b129, space1: promoted root CBVs (.cbvs: slot1/22, slot1/21)
// - t128..t130, space1: promoted root raw SRVs (.srvs: slot0/4, slot1/0, slot0/7; shift 6)
// - t0..t14, space2: contiguous 15-entry 1-DW descriptor-table SRV bundle (.tsrvs)
// - u0..u5, space2: contiguous 6-entry 1-DW descriptor-table UAV bundle (.tuavs)
// - s0..s1, space0: immediate static samplers (s0 linear clamp, s1 point clamp)
//
// Key lossless optimizations vs translated DXIL:
// - Native [WaveSize(32)] [numthreads(8, 8, 1)] eliminates manual WaveReadLaneFirst/Ubfe thread decoding.
// - Hoists uniform exposure load (t128) out of the 10x10 tile preload loop and replaces 64-bit div-by-10
//   with exact 16-bit reciprocal multiply ((idx * 205u) >> 11u) for idx in 0..99, using a zero-precheck do..while.
// - Uniformly skips the expensive 10x10 CIELAB + atan2 + sin Helmholtz-Kohlrausch lightness computation
//   when cb128[10].y == 0 (gsLight is only read when flicker detection is enabled).
// - Uses row-major Structure-of-Arrays LDS (gsDepth/gsY/gsCo/gsCg/gsA/gsLight[100], 2,400 B vs 3,072 B):
//   eliminates transpose math, eliminates 40x float4*4 address muls, eliminates 4-way LDS bank conflicts,
//   and drops the dead write-only 256-byte LDS array at offset 2400.
// - Runs streaming 3x3 color stats BEFORE depth dilation/MV/mask loads, keeps tight live ranges (recomputing
//   1-VGPR gidx -> (lx,ly) inside flicker/store, collapsing histYCoCg/confFinal/mvNormMag/reprojDenom early,
//   deferring gsLight LDS reads into the flicker branch), slashing peak live VGPRs by ~2x for Blackwell occupancy.
// - Uses branchless HLSL 2021 select()/any()/all() throughout so CFG branches stay minimal (14 br i1).
// - Deduplicates the identical t5 (tMaskFlag) textureLoad in the auxiliary mask resolve path and CSEs cb128[5].
// - Replaces 4-op AMD med3 emulations with native 2-op clamp where lo <= hi is mathematically guaranteed,
//   and removes provably redundant zero-guards on strictly finite Catmull-Rom UV/weight divisions.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer CbTaa : register(b128, space1)
{
    uint4 cb128[12];
};

cbuffer CbCamMat : register(b129, space1)
{
    uint4 cb129[30];
};

ByteAddressBuffer tExp     : register(t128, space1); // slot 0, entry 4 (expMul, invExpMul)
ByteAddressBuffer tCam     : register(t129, space1); // slot 1, entry 0 (linearZ + view ray basis)
ByteAddressBuffer tPrevExp : register(t130, space1); // slot 0, entry 7 (prevExpScale)

Texture2D<float4> tDepth        : register(t0,  space2); // slot 1, entry 4
Texture2D<float4> tColor        : register(t1,  space2); // slot 1, entry 7
Texture2D<float4> tMask1Cur     : register(t2,  space2); // slot 1, entry 6
Texture2D<float4> tMask0Cur     : register(t3,  space2); // slot 1, entry 12
Texture2D<float4> tHistory      : register(t4,  space2); // slot 1, entry 14
Texture2D<uint4>  tMaskFlag     : register(t5,  space2); // slot 1, entry 1
Texture2D<float4> tMotionVec    : register(t6,  space2); // slot 1, entry 10
Texture2D<uint4>  tMatFlags     : register(t7,  space2); // slot 0, entry 11
Texture2D<uint4>  tMask0Raw     : register(t8,  space2); // slot 1, entry 2
Texture2D<float4> tFlickerHist  : register(t9,  space2); // slot 1, entry 3
Texture2D<float4> tReactiveMask : register(t10, space2); // slot 1, entry 5
Texture2D<uint4>  tMask1Raw     : register(t11, space2); // slot 1, entry 8
Texture2D<float4> tFrameParam   : register(t12, space2); // slot 1, entry 9
Texture2D<float4> tGatherMask   : register(t13, space2); // slot 1, entry 11
Texture2D<float4> tHistConf     : register(t14, space2); // slot 1, entry 13

RWTexture2D<float4> uMask0Out   : register(u0, space2); // slot 1, entry 15
RWTexture2D<float4> uMask1Out   : register(u1, space2); // slot 1, entry 16
RWTexture2D<float4> uOutRgba    : register(u2, space2); // slot 1, entry 17
RWTexture2D<float4> uFlickerOut : register(u3, space2); // slot 1, entry 18
RWTexture2D<float4> uOutRgb9e5  : register(u4, space2); // slot 1, entry 19
RWTexture2D<float4> uHistoryOut : register(u5, space2); // slot 1, entry 20

SamplerState s0 : register(s0, space0); // linear clamp
SamplerState s1 : register(s1, space0); // point clamp

// Row-major SoA LDS (2,400 B total): stride-1 across lx -> zero bank conflicts, zero *4 address math.
groupshared float gsDepth[100];
groupshared float gsY[100];
groupshared float gsCo[100];
groupshared float gsCg[100];
groupshared float gsA[100];
groupshared float gsLight[100]; // Helmholtz-Kohlrausch perceptual lightness L_hk / 100

static const float FLT_MAX_F = asfloat(0x7F7FFFFFu);
static const float FLT_NMAX  = asfloat(0xFF7FFFFFu);
static const float INV_9     = asfloat(0x3DE38E39u);

float mul_legacy(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float med3f(float a, float b, float c)
{
    return max(min(a, b), min(max(a, b), c));
}

// Exact bit-for-bit match to GFX10 polynomial atan2(y, x) emitted in the native shader (branchless inside wave-any).
float exact_atan2(float y, float x)
{
    bool yGe0 = (0.0f <= y);
    bool xEq0 = (0.0f == x);
    bool isZeroPosY = xEq0 & yGe0;
    float res = asfloat(0x3FC90FDBu); // +pi/2

    if (WaveActiveAnyTrue(!isZeroPosY))
    {
        float invX = rcp(x);
        bool xLt0 = (0.0f > x);
        bool yLt0 = (0.0f > y);
        float t = mul_legacy(y, invX);
        float absT = abs(t);
        bool gt1 = !(absT <= 1.0f);
        float z = select(gt1, rcp(absT), absT);
        float z2 = z * z;

        float p = mad(z2, asfloat(0x3CAAAE5Fu), asfloat(0xBDAE5A36u));
        p = mad(p, z2, asfloat(0x3E3876E2u));
        p = mad(p, z2, asfloat(0xBEA91D04u));
        p = mad(p, z2, asfloat(0x3F7FF738u));

        float a = select(gt1, mad(-z, p, asfloat(0x3FC90FDBu)), z * p);
        bool tLt0 = !(0.0f <= t);
        float r = select(tLt0, asfloat(asuint(a) ^ 0x80000000u), a);

        float rPlusPi  = asfloat(0x40490FDBu) + r;
        float rMinusPi = asfloat(0xC0490FDBu) + r;
        r = select(yGe0 & xLt0, rPlusPi, r);
        r = select(yLt0 & xLt0, rMinusPi, r);
        r = select(xEq0 & yLt0, asfloat(0xBFC90FDBu), r); // -pi/2
        r = select(isZeroPosY,  asfloat(0x3FC90FDBu), r); // +pi/2
        res = r;
    }
    return res;
}

void PreloadTileSample(uint idx, int2 tileOrigin, float expMul, float tonemapK, bool enableFlicker)
{
    uint dy = (idx * 205u) >> 11u; // exact idx / 10 for idx in [0, 99]
    uint dx = idx - dy * 10u;
    int2 coord = tileOrigin + int2(dx, dy);

    float4 rawCol   = tColor.Load(int3(coord, 0));
    float  rawDepth = tDepth.Load(int3(coord, 0)).x;

    float4 col = max(0.0f, expMul * rawCol);

    // RGB -> YCoCg + Reinhard-like luma tonemap
    float cg     = mad(-0.25f, col.b, mad(col.g, 0.5f, mad(-0.25f, col.r, -0.0f)));
    float rPlusB = col.b + col.r;
    float co     = (col.r - col.b) * 0.5f;
    float y      = mad(0.25f, rPlusB, 0.5f * col.g);
    float invTm  = rcp(mad(y, tonemapK, 1.0f));

    gsDepth[idx] = rawDepth;
    gsY[idx]     = mul_legacy(y,  invTm);
    gsCo[idx]    = mul_legacy(co, invTm);
    gsCg[idx]    = mul_legacy(cg, invTm);
    gsA[idx]     = col.a;

    if (enableFlicker)
    {
        // Linear sRGB -> CIE XYZ (D65) -> CIE L*a*b* -> Helmholtz-Kohlrausch L_hk / 100
        float3 sc = col.rgb * tonemapK;
        float xXyz = mad(asfloat(0x3E38C49Cu), sc.b, mad(asfloat(0x3EB71437u), sc.g, asfloat(0x3ED32D7Cu) * sc.r));
        float yXyz = mad(asfloat(0x3D93D07Du), sc.b, mad(asfloat(0x3F371437u), sc.g, asfloat(0x3E59C6EDu) * sc.r));
        float zXyz = mad(asfloat(0x3F734721u), sc.b, mad(asfloat(0x3DF41AEFu), sc.g, asfloat(0x3C9E6221u) * sc.r));

        float xn = asfloat(0x3F86AE1Du) * xXyz;
        float zn = asfloat(0x3F6B1F0Au) * zXyz;

        const float labThresh = asfloat(0x3C1118C2u); // 0.008856
        const float labOffset = asfloat(0x3E0D3DCBu); // 16/116
        const float oneThird  = asfloat(0x3EAAAAABu);

        float fX = select(xn   > labThresh, exp2(log2(abs(xn))   * oneThird), mad(asfloat(0x41031822u), xXyz, labOffset));
        float fY = select(yXyz > labThresh, exp2(log2(abs(yXyz)) * oneThird), mad(asfloat(0x40F92F1Bu), yXyz, labOffset));
        float fZ = select(zn   > labThresh, exp2(log2(abs(zn))   * oneThird), mad(asfloat(0x40E4DC74u), zXyz, labOffset));

        float aStar = 500.0f * (fX - fY);
        float bStar = 200.0f * (fY - fZ);
        float cStar = sqrt(mad(bStar, bStar, aStar * aStar));

        float hueRad = exact_atan2(bStar, aStar);
        float hueDeg = select(
            hueRad >= 0.0f,
            asfloat(0x42652EE0u) * hueRad,
            mad(hueRad, asfloat(0x42652EE0u), 360.0f)
        );

        float hShift = hueDeg - 90.0f;
        float hTurns = hShift * asfloat(0x3AB60B60u);
        float hFrac  = mad(asfloat(0x3AB60B60u), hShift, -trunc(hTurns));
        float hkSin  = abs(sin((hFrac - round(hFrac)) * asfloat(0x40C90FDBu)));

        float kWeight = mad(hkSin, asfloat(0x3DED9168u), asfloat(0x3DAE147Bu));
        float lStar   = mad(fY, 116.0f, -16.0f);
        float lScale  = max(0.0f, mad(fY, asfloat(0xC039999Au), asfloat(0x4039999Au)));
        gsLight[idx]  = mad(lScale * cStar, kWeight, lStar) * asfloat(0x3C23D70Au);
    }
}

void AccumColorTap(
    uint ldsIdx,
    float w,
    inout float3 sumC,
    inout float3 sumSqC,
    inout float3 minC,
    inout float3 maxC,
    inout float4 filtC)
{
    float3 c = float3(gsY[ldsIdx], gsCo[ldsIdx], gsCg[ldsIdx]);
    float  a = gsA[ldsIdx];
    sumC   += c;
    sumSqC  = mad(c, c, sumSqC);
    minC    = min(minC, c);
    maxC    = max(maxC, c);
    filtC   = mad(w, float4(c, a), filtC);
}

void AccumDepthTap(
    uint ldsIdx,
    int cx,
    int cy,
    inout float bestD,
    inout int2 bestCoord)
{
    float d = gsDepth[ldsIdx];
    bool take = (d > bestD);
    bestD     = select(take, d, bestD);
    bestCoord = select(take, int2(cx, cy), bestCoord);
}

[WaveSize(32)]
[numthreads(8, 8, 1)]
void main(
    uint2 gid  : SV_GroupID,
    uint2 gtid : SV_GroupThreadID,
    uint  gidx : SV_GroupIndex)
{
    uint shifts  = ud[1].z;
    uint expBias = (shifts & 3u) << 2u;

    float frameParam    = tFrameParam.Load(int3(0, 0, 0)).x;
    float tonemapK      = mad(asfloat(cb128[11].y), frameParam, asfloat(cb128[11].z));
    float expMul        = asfloat(tExp.Load(expBias));
    bool  enableFlicker = (cb128[10].y != 0u);

    int2 tileOrigin = int2(gid) * 8 - 1;

    // 10x10 neighborhood preload into SoA LDS (64 + 36 = 100 taps, zero precheck).
    {
        uint idx = gidx;
        [loop]
        do
        {
            PreloadTileSample(idx, tileOrigin, expMul, tonemapK, enableFlicker);
            idx += 64u;
        } while (idx < 100u);
    }

    GroupMemoryBarrierWithGroupSync();

    // Pass 1: Streaming 3x3 color neighborhood statistics + weighted filter (exact tap order).
    // Running color stats first keeps live register pressure minimal before texture loads.
    float3 m1;
    float3 stddev;
    float3 clampedFilt;
    float  outAlpha;
    {
        uint r0 = gtid.y * 10u + gtid.x;
        uint r1 = r0 + 10u;
        uint r2 = r0 + 20u;

        float  w0  = asfloat(cb128[6].w);
        float4 w14 = asfloat(cb128[7]);

        float3 c0     = float3(gsY[r0], gsCo[r0], gsCg[r0]);
        float3 sumC   = c0;
        float3 sumSqC = c0 * c0;
        float3 minC   = min(FLT_MAX_F, c0);
        float3 maxC   = max(FLT_NMAX,  c0);
        float4 filtC  = w0 * float4(c0, gsA[r0]);

        AccumColorTap(r1,      w14.x, sumC, sumSqC, minC, maxC, filtC);
        AccumColorTap(r2,      w14.y, sumC, sumSqC, minC, maxC, filtC);
        AccumColorTap(r0 + 1u, w14.z, sumC, sumSqC, minC, maxC, filtC);
        AccumColorTap(r1 + 1u, w14.w, sumC, sumSqC, minC, maxC, filtC);

        float4 w58 = asfloat(cb128[8]);
        AccumColorTap(r2 + 1u, w58.x, sumC, sumSqC, minC, maxC, filtC);
        AccumColorTap(r0 + 2u, w58.y, sumC, sumSqC, minC, maxC, filtC);
        AccumColorTap(r1 + 2u, w58.z, sumC, sumSqC, minC, maxC, filtC);
        AccumColorTap(r2 + 2u, w58.w, sumC, sumSqC, minC, maxC, filtC);

        float wSum    = w0 + w14.x + w14.y + w14.z + w14.w + w58.x + w58.y + w58.z + w58.w;
        float invWSum = rcp(max(1.0f, wSum));

        m1          = sumC * INV_9;
        stddev      = sqrt(abs(mad(INV_9, sumSqC, -(m1 * m1))));
        clampedFilt = clamp(filtC.xyz * invWSum, minC, maxC);
        outAlpha    = filtC.w * invWSum;
    }

    // Pixel and input-grid coordinates.
    float2 inSize = asfloat(cb128[0].xy);
    float2 invIn  = asfloat(cb128[0].zw);
    float2 uv     = (float2(gid * 8u + gtid) + 0.5f) * asfloat(cb128[2].zw);
    float2 inputPos = inSize * uv;
    int2   inputPix = int2(floor(inputPos));

    // Pass 2: 3x3 depth dilation in exact column-major order matching the console shader.
    float dilatedDepth = FLT_NMAX;
    int2  dilatedCoord = int2(0, 0);
    float centerDepth;
    {
        uint r0 = gtid.y * 10u + gtid.x;
        uint r1 = r0 + 10u;
        uint r2 = r0 + 20u;

        int2 maxInPix = int2(inSize - 1.0f);
        int ix0 = clamp(inputPix.x - 1, 0, maxInPix.x);
        int ix1 = clamp(inputPix.x,     0, maxInPix.x);
        int ix2 = clamp(inputPix.x + 1, 0, maxInPix.x);
        int iy0 = clamp(inputPix.y - 1, 0, maxInPix.y);
        int iy1 = clamp(inputPix.y,     0, maxInPix.y);
        int iy2 = clamp(inputPix.y + 1, 0, maxInPix.y);

        AccumDepthTap(r0,      ix0, iy0, dilatedDepth, dilatedCoord);
        AccumDepthTap(r1,      ix0, iy1, dilatedDepth, dilatedCoord);
        AccumDepthTap(r2,      ix0, iy2, dilatedDepth, dilatedCoord);
        AccumDepthTap(r0 + 1u, ix1, iy0, dilatedDepth, dilatedCoord);
        centerDepth = gsDepth[r1 + 1u];
        {
            bool take = (centerDepth > dilatedDepth);
            dilatedDepth = select(take, centerDepth, dilatedDepth);
            dilatedCoord = select(take, int2(ix1, iy1), dilatedCoord);
        }
        AccumDepthTap(r2 + 1u, ix1, iy2, dilatedDepth, dilatedCoord);
        AccumDepthTap(r0 + 2u, ix2, iy0, dilatedDepth, dilatedCoord);
        AccumDepthTap(r1 + 2u, ix2, iy1, dilatedDepth, dilatedCoord);
        AccumDepthTap(r2 + 2u, ix2, iy2, dilatedDepth, dilatedCoord);
    }

    // Reactive mask, material flags, and dilated/center motion vectors (overlap texture fetches).
    float4 mask10   = tReactiveMask.SampleLevel(s0, uv, 0.0f);
    float2 mvDilRaw = tMotionVec.Load(int3(dilatedCoord, 0)).xy;
    float2 mvCtrRaw = tMotionVec.Load(int3(inputPix, 0)).xy;
    uint   matBits  = tMatFlags.Load(int3(int2(inputPos), 0)).y;
    float  reprojDenom = select((matBits & 23u) == 16u, asfloat(0x3DCCCCCDu), 5.0f);

    const float mvEps = asfloat(0x3C23D70Au); // 0.01
    float2 mvDil = select(any(abs(mvDilRaw) > mvEps), mvDilRaw, float2(0.0f, 0.0f));
    float2 mvCtr = select(any(abs(mvCtrRaw) > mvEps), mvCtrRaw, float2(0.0f, 0.0f));

    float2 mvDilUv      = mvDil * invIn;
    float  mvDilLen     = sqrt(mad(mvDilUv.x, mvDilUv.x, mvDilUv.y * mvDilUv.y));
    bool   reactiveFlag = (mask10.w > 0.0f);
    bool   useCenter    = reactiveFlag | (mvDilLen > abs(asfloat(cb128[10].x)));

    int2   mvSrcCoord  = select(useCenter, inputPix,    dilatedCoord);
    float  chosenDepth = select(useCenter, centerDepth, dilatedDepth);
    float2 mv          = select(useCenter, mvCtr,       mvDil);
    float2 prevUv      = mad(invIn, mv, uv);
    float2 confUv      = float2(mvSrcCoord) * invIn;

    // Collapse mv -> mvNormMag early so mv.xy (2 VGPRs) die before Catmull-Rom.
    float mvNormX   = invIn.x * (2560.0f * mv.x);
    float mvNormY   = invIn.y * (1440.0f * mv.y);
    float mvNormMag = max(asfloat(0x358637BDu), sqrt(mad(mvNormX, mvNormX, mvNormY * mvNormY)));

    float histConfRaw = tHistConf.SampleLevel(s0, confUv, 0.0f).x;

    // 5-tap Catmull-Rom bicubic history sample (t4).
    float4 histRGBA;
    {
        float2 histSize    = asfloat(cb128[2].xy);
        float2 invHistSize = rcp(histSize);
        float2 tc          = mad(histSize, prevUv, -0.5f);
        float2 tcFloor     = floor(tc);
        float2 tc1         = tcFloor + 0.5f;
        float2 f           = mad(histSize, prevUv, -tc1);
        float2 f2          = f * f;
        float2 f3          = f2 * f;

        float2 crW0  = mad(f, f, -0.5f * mad(f, f2, f));
        float2 crW1  = 1.0f + mad(1.5f, f3, -2.5f * f2);
        float2 crW3  = (0.5f * f) * mad(f, f, -f);
        float2 crW12 = mad(-0.5f * f, mad(f, f, -f), 1.0f) - crW0;
        float2 tc12  = mad(crW12 - crW1, rcp(crW12), tc1);

        float2 uv0  = (tcFloor - 0.5f) * invHistSize;
        float2 uv12 = tc12 * invHistSize;
        float2 uv3  = (tcFloor + 2.5f) * invHistSize;

        float wtTop   = crW12.x * crW0.y;
        float wtLeft  = crW12.y * crW0.x;
        float wtCtr   = crW12.y * crW12.x;
        float wtRight = crW12.y * crW3.x;
        float wtBot   = crW12.x * crW3.y;

        float wSum5    = ((wtTop + wtBot) + wtLeft) + wtCtr + wtRight;
        float invWSum5 = rcp(wSum5);

        float4 histSum = tHistory.SampleLevel(s0, float2(uv12.x, uv0.y),  0.0f) * wtTop;
        histSum = mad(tHistory.SampleLevel(s0, float2(uv0.x,  uv12.y), 0.0f), wtLeft,  histSum);
        histSum = mad(tHistory.SampleLevel(s0, float2(uv12.x, uv12.y), 0.0f), wtCtr,   histSum);
        histSum = mad(tHistory.SampleLevel(s0, float2(uv3.x,  uv12.y), 0.0f), wtRight, histSum);
        histSum = mad(tHistory.SampleLevel(s0, float2(uv12.x, uv3.y),  0.0f), wtBot,   histSum);

        histRGBA = max(0.0f, histSum * invWSum5);
    }

    float3 histYCoCg;
    {
        uint   prevExpBias  = (shifts >> 2u) & 12u;
        float  prevExpScale = asfloat(tPrevExp.Load(prevExpBias));

        float3 hScaled = prevExpScale * histRGBA.rgb;
        float  hCo     = prevExpScale * ((histRGBA.r - histRGBA.b) * 0.5f);
        float  hY      = mad(0.25f, prevExpScale * (histRGBA.b + histRGBA.r), 0.5f * hScaled.g);
        float  hCg     = mad(-0.25f, hScaled.b, mad(hScaled.g, 0.5f, mad(-0.25f, hScaled.r, -0.0f)));
        float  hInvTm  = rcp(mad(hY, tonemapK, 1.0f));
        histYCoCg = float3(
            mul_legacy(hY,  hInvTm),
            mul_legacy(hCo, hInvTm),
            mul_legacy(hCg, hInvTm)
        );
    }

    // Color-difference confidence modulation -> collapse directly to confFinal (saves 2 VGPRs across reprojection).
    float minBlend  = asfloat(cb128[9].x);
    float reactiveF = select(reactiveFlag, 1.0f, 0.0f);
    float confFinal;
    {
        float3 colDiff   = abs(histYCoCg - clampedFilt) * frameParam;
        float diffMag    = saturate(sqrt(mad(colDiff.z, colDiff.z, mad(colDiff.y, colDiff.y, colDiff.x * colDiff.x))) * 4.0f);
        float confFactor = mad(-0.5f * mask10.x, diffMag, 1.0f);
        float conf       = confFactor * histConfRaw;
        float confClamp  = min(minBlend, conf);
        confFinal        = mad(mad(-confFactor, histConfRaw, confClamp), reactiveF, conf);
    }

    // World-space reprojection (t129 + cb129) for disocclusion & camera velocity.
    float  nearWeight;
    float  reprojErr;
    float  camVelPxSat;
    float  camVelWeight;
    {
        uint   camBias = shifts & 12u;
        float4 cam0 = asfloat(tCam.Load4(camBias + 8u));
        float4 cam1 = asfloat(tCam.Load4(camBias + 24u));
        float3 cam2 = asfloat(tCam.Load3(camBias + 40u));

        float linearZ = mul_legacy(cam0.x, rcp((cam0.y + 1.0f) - chosenDepth));
        nearWeight    = saturate(mad(asfloat(0xBD888889u), linearZ, 1.0f));

        float ndcX = mad(uv.x,  2.0f, -1.0f);
        float ndcY = mad(uv.y, -2.0f,  1.0f);
        float3 viewRay = float3(
            mad(cam0.z, ndcX, mad(cam0.w, ndcY, cam1.x)),
            mad(cam1.y, ndcX, mad(cam1.z, ndcY, cam1.w)),
            mad(cam2.x, ndcX, mad(ndcY,   cam2.y, cam2.z))
        );

        float3 camRelPos = viewRay * linearZ;
        float3 clipB = asfloat(cb129[29].xyw) + mad(
            asfloat(cb129[28].xyw), camRelPos.z, mad(
            asfloat(cb129[27].xyw), camRelPos.y,
            asfloat(cb129[26].xyw) * camRelPos.x));
        float invWB = rcp(clipB.z);
        float2 uvB = float2(
            mad(mul_legacy(clipB.x, invWB),  0.5f, 0.5f),
            mad(mul_legacy(clipB.y, invWB), -0.5f, 0.5f)
        );
        float2 uvDiffB = prevUv - uvB;
        float dxB = invIn.x * (2560.0f * (inSize.x * uvDiffB.x));
        float dyB = invIn.y * (1440.0f * (inSize.y * uvDiffB.y));
        reprojErr = max(asfloat(0x358637BDu), sqrt(mad(dxB, dxB, dyB * dyB)));

        float3 camRelPlus = mad(viewRay, linearZ, asfloat(cb128[3].xyz));
        float3 clipA = asfloat(cb129[25].xyw) + mad(
            asfloat(cb129[24].xyw), camRelPlus.z, mad(
            asfloat(cb129[23].xyw), camRelPlus.y,
            asfloat(cb129[22].xyw) * camRelPlus.x));
        float invWA = rcp(clipA.z);
        float2 uvDiffA = float2(
            mad(-0.5f, mul_legacy(clipA.x, invWA), uv.x - 0.5f),
            mad( 0.5f, mul_legacy(clipA.y, invWA), uv.y - 0.5f)
        );
        float2 camVelPx = inSize * uvDiffA;
        camVelPxSat = saturate(sqrt(mad(camVelPx.x, camVelPx.x, camVelPx.y * camVelPx.y)) * reactiveF);
        float cvX = invIn.x * (2560.0f * camVelPx.x);
        float cvY = invIn.y * (1440.0f * camVelPx.y);
        float camVelMag = max(asfloat(0x358637BDu), sqrt(mad(cvX, cvX, cvY * cvY)));
        camVelWeight = saturate(asfloat(0x3D4CCCCDu) * camVelMag);
    }

    // Dynamic variance-clip gamma adaptation.
    float errWeight = max(saturate(reprojErr * rcp(reprojDenom)), camVelWeight);

    float baseGamma = select(((cb128[5].w >> 2u) & 1u) == 1u, 2.5f, 2.0f);
    float gamma     = select(reactiveFlag, 1.0f, baseGamma);
    float errTarget = select(reactiveFlag, 0.5f, 1.0f);
    gamma = mad(errWeight, errTarget - gamma, gamma);

    float4 g13    = tGatherMask.GatherRed(s0, uv);
    float  g13Max = max(max(g13.x, g13.y), max(g13.z, g13.w));
    float  g13Sat = saturate(10.0f * g13Max);
    gamma = mad(g13Sat, 0.5f - gamma, gamma);

    float gammaMin = min(asfloat(cb128[11].x), gamma);
    gamma = mad(gammaMin - gamma, mask10.z, gamma);

    gamma = mad(0.25f - gamma, camVelPxSat, gamma);

    float mvSat = saturate(asfloat(0x3C23D70Au) * mvNormMag);
    gamma = mad(mvSat * (0.25f - gamma), nearWeight, gamma);

    // Ray-clip history YCoCg toward neighborhood mean m1 against variance AABB.
    float3 clippedHist;
    {
        float3 halfExt = mad(asfloat(cb128[9].z) * stddev, gamma, asfloat(0x322BCC77u));
        float3 delta   = histYCoCg - m1;
        float3 invExt  = rcp(halfExt);
        float3 ratio = float3(
            mul_legacy(abs(delta.x), abs(invExt.x)),
            mul_legacy(abs(delta.y), abs(invExt.y)),
            mul_legacy(abs(delta.z), abs(invExt.z))
        );
        float maxUnit = max(max(ratio.x, ratio.y), ratio.z);
        clippedHist = select(maxUnit > 1.0f, mad(delta, rcp(maxUnit), m1), histYCoCg);
    }

    // Flicker / subpixel-aliasing detector (deferred gsLight LDS reads!).
    float ctrMvNormX = invIn.x * (2560.0f * mvCtr.x);
    float ctrMvNormY = invIn.y * (1440.0f * mvCtr.y);
    float ctrMvSat   = saturate(max(asfloat(0x358637BDu), sqrt(mad(ctrMvNormX, ctrMvNormX, ctrMvNormY * ctrMvNormY))));

    uint  cb6x         = cb128[6].x;
    float minBlendFlag = max(0.0f, float(cb6x));

    float flickerOut     = 0.0f;
    float flickerWeight  = 0.0f;
    float flickerTrigger = 0.0f;
    float blendFlag      = minBlendFlag;

    bool runFlicker = false;
    if (enableFlicker)
    {
        if (WaveActiveAnyTrue(!(ctrMvSat >= 1.0f)))
        {
            runFlicker = WaveActiveAnyTrue(!(centerDepth == 0.0f));
        }
    }

    if (runFlicker)
    {
        float2 ctrPrevUv   = mad(invIn, mvCtr, uv);
        float  prevFlicker = tFlickerHist.SampleLevel(s0, ctrPrevUv, 0.0f).x;

        // Reconstruct LDS base from 1-VGPR gidx so 9 address offsets are NOT held live across Catmull-Rom.
        uint fr0 = (gidx >> 3u) * 10u + (gidx & 7u);

        // Stream 3x3 gsLight in two tight loops to keep peak VGPRs <= 36 (avoid holding all 9 taps live).
        float minL   = FLT_MAX_F;
        float maxL   = FLT_NMAX;
        float sumL   = 0.0f;
        float sumSqL = 0.0f;
        [loop]
        for (uint ox = 0u; ox < 3u; ++ox)
        {
            uint colBase = fr0 + ox;
            float a = gsLight[colBase];
            float b = gsLight[colBase + 10u];
            float c = gsLight[colBase + 20u];
            minL   = min(minL, min(min(a, b), c));
            maxL   = max(maxL, max(max(a, b), c));
            sumL   = ((sumL + a) + b) + c;
            sumSqL = mad(c, c, mad(b, b, mad(a, a, sumSqL)));
        }

        float meanL     = sumL * INV_9;
        float stdL      = sqrt(abs(mad(INV_9, sumSqL, -(meanL * meanL))));
        float invRangeL = rcp(maxL - minL);
        float lCtr      = gsLight[fr0 + 11u];

        uint mask = 16u;
        [loop]
        for (uint ox2 = 0u; ox2 < 3u; ++ox2)
        {
            uint colBase = fr0 + ox2;
            uint bitBase = ox2 * 3u;
            mask |= select(mul_legacy(abs(gsLight[colBase]       - lCtr), invRangeL) > 0.75f, 0u, 1u << bitBase);
            mask |= select(mul_legacy(abs(gsLight[colBase + 10u] - lCtr), invRangeL) > 0.75f, 0u, 1u << (bitBase + 1u));
            mask |= select(mul_legacy(abs(gsLight[colBase + 20u] - lCtr), invRangeL) > 0.75f, 0u, 1u << (bitBase + 2u));
        }

        bool passPattern = (!reactiveFlag)
            & (mask != 16u)
            & ((mask & 54u)  != 54u)
            & ((mask & 27u)  != 27u)
            & ((mask & 216u) != 216u)
            & ((mask & 432u) != 432u)
            & ((mask & 495u) != 495u);

        float passF        = select(passPattern, 1.0f, 0.0f);
        float curFlicker   = saturate(saturate(3.0f * stdL) * passF);
        float histBlend    = clamp(confFinal, 0.0f, asfloat(0x3F733333u)); // 0.95
        float accumFlicker = mad(histBlend, prevFlicker - curFlicker, curFlicker);

        bool skyCamMoved = (centerDepth == 0.0f) & any(abs(asfloat(cb128[3])) > 0.0f);

        float suppressA = max(max(ctrMvSat, select(skyCamMoved, 1.0f, 0.0f)), select(mask10.x > 0.0f, 1.0f, 0.0f));
        float suppressB = max(max(asfloat(0x3DCCCCCDu) * passF, saturate(10.0f * mask10.z)), select(g13Sat > 0.0f, 1.0f, 0.0f));
        float suppress  = max(suppressB, suppressA);

        flickerWeight  = (1.0f - suppress) * (asfloat(0x3EAAAAABu) + histRGBA.a);
        flickerOut     = saturate(flickerWeight) * accumFlicker;
        flickerTrigger = select(flickerOut > asfloat(0x3DCCCCCDu), 1.0f, 0.0f);
        blendFlag      = max(minBlendFlag, flickerTrigger);
    }

    // Final temporal blend (in-bounds history only).
    float3 resolvedYCoCg = m1;
    if (all(prevUv >= 0.0f) & all(prevUv <= 1.0f))
    {
        float depthFade = saturate(mad(asfloat(0xC3F9FFFFu), chosenDepth, 1.0f));
        float velFade   = saturate(mad(-10.0f, mvNormMag, 1.0f));
        float errFade   = saturate(mad(reprojErr, -2.0f, 1.0f));

        float maxBlend   = asfloat(cb128[9].y);
        float curScale   = asfloat(cb128[9].w) * confFinal;
        float baseAlpha  = mad(velFade * depthFade, maxBlend - minBlend, minBlend);
        float finalAlpha = mad(mad(asfloat(0x3F7AE148u), curScale, -baseAlpha), flickerTrigger, baseAlpha);
        float clampAlpha = med3f(curScale, 0.0f, finalAlpha);

        float unclipMix = (blendFlag * confFinal) * errFade;

        float3 curBlend     = mad(curScale, clampedFilt - m1, m1);
        float3 histBlendCol = mad(unclipMix, histYCoCg - clippedHist, clippedHist);
        resolvedYCoCg       = mad(clampAlpha, histBlendCol - curBlend, curBlend);
    }

    // Inverse Reinhard tonemap + YCoCg -> RGB + inverse exposure.
    float invExpMul = asfloat(tExp.Load(expBias + 4u));
    float invDenom  = rcp(mad(-resolvedYCoCg.x, tonemapK, 1.0f));
    float yPlusCo   = resolvedYCoCg.y + resolvedYCoCg.x;
    float yMinusCo  = resolvedYCoCg.x - resolvedYCoCg.y;
    float gRaw      = resolvedYCoCg.z + resolvedYCoCg.x;
    float rRaw      = yPlusCo  - resolvedYCoCg.z;
    float bRaw      = yMinusCo - resolvedYCoCg.z;

    float3 rgb = invExpMul * float3(
        mul_legacy(rRaw, invDenom),
        mul_legacy(gRaw, invDenom),
        mul_legacy(bRaw, invDenom)
    );

    // Optional auxiliary masks (deduplicated tMaskFlag load).
    float4 outMask0 = 0.0f;
    float2 outMask1 = 0.0f;

    if (cb128[4].z != 0u)
    {
        uint   flagBit = (tMaskFlag.Load(int3(int2(inSize * uv), 0)).y >> 7u) & 1u;
        float2 maskUv  = select(flagBit == 1u, uv, prevUv);
        int2   maskPix = int2(inSize * maskUv);

        // Mask 0 (RGBA)
        uint m0Raw = tMask0Raw.Load(int3(maskPix, 0)).x;
        if (int(cb128[4].w) < 0)
        {
            outMask0 = saturate(float4(
                float(m0Raw & 15u),
                float((m0Raw >> 4u) & 15u),
                float((m0Raw >> 8u) & 15u),
                float((m0Raw >> 12u) & 15u)
            ) * asfloat(0x3D888889u));
        }
        else
        {
            outMask0 = saturate(float(m0Raw & 255u) * asfloat(0x3B808081u)).xxxx;
        }

        if (cb6x == 0u)
        {
            float4 c = tMask0Cur.SampleLevel(s1, uv, 0.0f);
            float4 u = tMask0Cur.SampleLevel(s1, float2(uv.x, uv.y - invIn.y), 0.0f);
            float4 l = tMask0Cur.SampleLevel(s1, float2(uv.x - invIn.x, uv.y), 0.0f);
            float4 r = tMask0Cur.SampleLevel(s1, float2(uv.x + invIn.x, uv.y), 0.0f);
            float4 d = tMask0Cur.SampleLevel(s1, float2(uv.x, uv.y + invIn.y), 0.0f);

            float4 mn = min(min(min(c, u), l), min(r, d));
            float4 mx = max(max(max(c, u), l), max(r, d));
            outMask0 = mad(asfloat(cb128[5].y), clamp(outMask0, mn, mx) - c, c);
        }

        // Mask 1 (RG)
        uint m1Raw = tMask1Raw.Load(int3(maskPix, 0)).x;
        if (int(cb128[5].x) < 0)
        {
            outMask1 = saturate(float2(
                float(m1Raw & 15u),
                float((m1Raw >> 4u) & 15u)
            ) * asfloat(0x3D888889u));
        }
        else
        {
            outMask1 = saturate(float(m1Raw & 255u) * asfloat(0x3B808081u)).xx;
        }

        if (cb6x == 0u)
        {
            float2 c = tMask1Cur.SampleLevel(s1, uv, 0.0f).xy;
            float2 u = tMask1Cur.SampleLevel(s1, float2(uv.x, uv.y - invIn.y), 0.0f).xy;
            float2 l = tMask1Cur.SampleLevel(s1, float2(uv.x - invIn.x, uv.y), 0.0f).xy;
            float2 r = tMask1Cur.SampleLevel(s1, float2(uv.x + invIn.x, uv.y), 0.0f).xy;
            float2 d = tMask1Cur.SampleLevel(s1, float2(uv.x, uv.y + invIn.y), 0.0f).xy;

            float2 mn = min(min(min(c, u), l), min(r, d));
            float2 mx = max(max(max(c, u), l), max(r, d));
            outMask1 = mad(asfloat(cb128[5].z), clamp(outMask1, mn, mx) - c, c);
        }
    }

    // Reconstruct output pixel coord from 1-VGPR gidx + uniform gid.
    uint2 outPix = gid * 8u + uint2(gidx & 7u, gidx >> 3u);

    // UAV outputs
    uHistoryOut[outPix] = float4(rgb, outAlpha);

    if (enableFlicker)
    {
        uFlickerOut[outPix] = flickerOut.xxxx;
    }

    if (cb128[6].z != 0u)
    {
        float3 c = clamp(rgb, 0.0f, 65408.0f);
        float maxC = max(max(asfloat(0x37800000u), c.r), max(c.g, c.b));
        uint  expBits  = (asuint(maxC) + 0x07804000u) & 0x7F800000u;
        float expBiasF = asfloat(expBits);
        uint  rBits = asuint(expBiasF + c.r) & 511u;
        uint  gBits = asuint(expBiasF + c.g) << 9u;
        uint  bBits = asuint(expBiasF + c.b) << 18u;
        uint  eBits = (expBits << 4u) + 0x10000000u;
        float packed = asfloat(eBits | bBits | gBits | rBits);
        uOutRgb9e5[outPix] = packed.xxxx;
    }
    else
    {
        uOutRgba[outPix] = float4(rgb, flickerWeight);
    }

    uMask0Out[outPix] = outMask0;
    uMask1Out[outPix] = float4(outMask1.x, outMask1.y, outMask1.x, outMask1.x);
}
