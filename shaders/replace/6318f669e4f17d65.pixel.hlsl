// 6318f669e4f17d65, pixel: PS_CompositeNMB_97148495
// Full-screen final post-process composite: scene+overlay merge, 2D gradient color-grade,
// radial blur & tint, auto-exposure adaptation, local bilateral-grid tone mapping,
// blue-noise jittered bloom, 1D/3D multi-LUT grading + display ODT (or analytic filmic),
// 1D LUT vignette, OETF, dark-luma matrix desat, screen dirt overlay, and blue-noise dither.
//
// Interface (100% promoted, ZERO t252 / t253 / ResourceDescriptorHeap, 25 root dwords <= 36 DW PS limit):
// - b0, space0: UserData (12 dwords = uint4[3]):
//     ud[0u + row0].x = USER_PROMOTED_SRV_SHIFTS (shift 0; uses #2811 runtime-zero row offset):
//                       bits [1:0]=t128, [3:2]=t129, [5:4]=t130
// - b128..b130, space1: 3 native root CBVs (.cbvs, static constant indices -> Blackwell LDC folding)
// - t128..t130, space1: 3 native root raw SRVs (.srvs)
// - t0..t20, space2: 21 descriptor-table SRVs in ONE 1-DWORD promoted_bundle = 21 (.tsrvs)
// - s0..s2, space0: 3 immediate static samplers (s0=0x14000000 point, s1=0x14500000 linear, s2=0x18500000 trilinear)
//
// Lossless optimizations vs translated Wave64->Wave32 DXIL:
// - Native SM 6.6 pixel shader: eliminates ALL 13 WaveReadLaneFirst + 3 IsHelperLane Wave64 emulation ops.
// - Consolidates ALL 21 space2 SRVs into 1-DW promoted_bundle=21 (vs bundle=11 + 10 unbundled = 11 DW
//   in translated DXIL -> cuts PS root signature from 35 DW to 25 DW).
// - Eliminates dynamic USER_ZERO additions on all 59 root-CBV loads (b128..b130 static constant indices,
//   matching d4f7cbbbf181e452.pixel.hlsl and lower.rs:5970 -> enables Blackwell LDC operand folding)
//   while keeping #2811 runtime-zero protection on b0 space0.
// - Reuses Stage 5A2 blue-noise texel & frameBuf load in Stage 10 dither (-8.3M tex + -8.3M raw loads/frame at 4K).
// - Deduplicates radial-ellipse mask (Stages 2 & 4, computed once and reused when both active),
//   EV adaptation curve (2x -> 1 helper), and 3-channel 1D pre-LUT curve (3x -> 1 helper).

cbuffer UserData : register(b0, space0)
{
    uint4 ud[3];
};

cbuffer CbMain : register(b128, space1)
{
    uint4 cbMain[85];
};

cbuffer CbTone : register(b129, space1)
{
    uint4 cbTone[4];
};

cbuffer CbGrain : register(b130, space1)
{
    uint4 cbGrain[5];
};

ByteAddressBuffer lutInfoBuf : register(t128, space1); // slot 1 entry 3 (56 B)
ByteAddressBuffer frameBuf   : register(t129, space1); // slot 0 entry 6 (1524 B)
ByteAddressBuffer expBuf     : register(t130, space1); // slot 0 entry 4 (16 B)

Texture2DArray<float4> blueNoiseTex     : register(t0,  space2); // slot 0 entry 21
Texture2D<float4>      gradeLutTex      : register(t1,  space2); // slot 1 entry 4
Texture1D<float4>      curve1dLutTex    : register(t2,  space2); // slot 1 entry 22
Texture1D<float4>      adaptCurveTex    : register(t3,  space2); // slot 1 entry 14
Buffer<float4>         adaptBuf         : register(t4,  space2); // slot 1 entry 0
Buffer<float4>         filmicBuf        : register(t5,  space2); // slot 1 entry 1
Texture1D<float4>      vignetteTex      : register(t6,  space2); // slot 1 entry 5
Texture3D<float4>      lutMaskTex       : register(t7,  space2); // slot 1 entry 6
Texture2D<float4>      lowResSceneTex   : register(t8,  space2); // slot 1 entry 8
Texture2D<float4>      overlayTex       : register(t9,  space2); // slot 1 entry 10
Texture3D<float4>      lutPrimaryTex    : register(t10, space2); // slot 1 entry 18
Texture3D<float4>      lutDepthTex      : register(t11, space2); // slot 1 entry 24
Texture2D<float4>      baseLumTex       : register(t12, space2); // slot 1 entry 29
Texture3D<float4>      lutOdtTex        : register(t13, space2); // slot 1 entry 31
Texture2D<float4>      depthTex         : register(t14, space2); // slot 1 entry 32
Texture2D<float4>      screenOverlayTex : register(t15, space2); // slot 1 entry 33
Texture2D<float4>      lutBlendMaskTex  : register(t16, space2); // slot 1 entry 35
Texture2D<float4>      blurTex          : register(t17, space2); // slot 1 entry 36
Texture3D<float4>      bilateralGridTex : register(t18, space2); // slot 1 entry 37
Texture2D<float4>      sceneColorTex    : register(t19, space2); // slot 1 entry 38
Texture2D<float4>      bloomTex         : register(t20, space2); // slot 1 entry 39

SamplerState s0 : register(s0, space0); // 0x14000000 point clamp
SamplerState s1 : register(s1, space0); // 0x14500000 linear-xy point-mip clamp
SamplerState s2 : register(s2, space0); // 0x18500000 trilinear clamp

static const float LUMA_R   = 0.212500006f;  // 0x3e59999a
static const float LUMA_G   = 0.715399981f;  // 0x3f372474
static const float LUMA_B   = 0.0720999986f; // 0x3d93a92a

static const float REC709_R = 0.212599993f;  // 0x3e59b3d0
static const float REC709_G = 0.715200007f;  // 0x3f371759
static const float REC709_B = 0.0722000003f; // 0x3d93dd98

struct PSInput
{
    float4 pos : SV_Position;
    float4 tc0 : TEXCOORD0;
    float  tc1 : TEXCOORD1;
};

uint srv_bias(uint shiftWord, uint idx)
{
    return ((shiftWord >> (idx << 1u)) & 3u) << 2u;
}

// Matches GFX10 v_mul_legacy_f32(a, b) where b may be inf/NaN (from rcp/log2): 0 * inf/NaN -> 0.
float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float copysign_one_or_zero(float x)
{
    float s = asfloat((asuint(x) & 0x80000000u) | 0x3f800000u);
    return select(abs(x) > 0.0f, s, 0.0f);
}

float med3(float x, float a, float b)
{
    return max(min(x, a), min(max(x, a), b));
}

float eval_radial_mask(float2 uv, float weight)
{
    const float4 p37 = asfloat(cbMain[37]);
    const float4 p39 = asfloat(cbMain[39]);
    const float4 p40 = asfloat(cbMain[40]);

    const float2 d  = uv - p37.xy;
    const float  rx = p37.z * mad(p39.y, d.y, p39.x * d.x);
    const float  ry = p37.w * mad(p39.w, d.y, p39.z * d.x);
    const float  r  = max(0.0f, p40.w * mad(rx, rx, mad(ry, ry, -p40.x)));

    float f;
    if (1.0f > r)
    {
        f = 1.0f - exp2(-10.0f * r);
    }
    else
    {
        float tail = select(0.0f < (r - 1.0f), exp2(10.0f * (r - 2.0f)), 0.0f);
        f = 0.998049974f + tail; // 0x3f7f8034
    }
    return weight * f;
}

float eval_ev_target(
    float  lum,
    bool   useAltAdapt,
    float4 p63,
    float4 p66)
{
    float ev;
    if (useAltAdapt)
    {
        const float k = asfloat(cbMain[64].x);
        ev = log2(legacy_mul(k, rcp(max(9.99999997e-07f, lum))));
        float curveVal;
        if (cbMain[64].w != 0u)
        {
            curveVal = asfloat(cbMain[64].z);
        }
        else
        {
            const float u = legacy_mul(med3(ev, p63.x, p63.y) - p63.x, rcp(p63.y - p63.x));
            curveVal = med3(adaptCurveTex.SampleLevel(s1, u, 0.0f).x, p63.z, p63.w);
        }
        ev = mad(asfloat(cbMain[64].y), curveVal, ev);
    }
    else
    {
        const float3 p56 = asfloat(cbMain[56].yzw);
        const float  p57 = asfloat(cbMain[57].x);
        const float  lg  = 0.693147182f * log2(p56.z + lum); // 0x3f317218
        ev = mad(p56.x, lg, p56.y + mad(p57, lum, -10.0f));
    }

    ev = med3(ev, p66.x, p66.y);
    ev = mad(p66.w * abs(ev), copysign_one_or_zero(ev), ev) + p66.z;
    return med3(ev, p66.x, p66.y);
}

float eval_1d_curve(float x, float4 p83, float2 p80yz)
{
    if (p83.x > x)
    {
        return mad(asfloat(cbMain[84].x), x - p83.x, p83.z);
    }
    if (p83.y < x)
    {
        return mad(asfloat(cbMain[84].y), x - p83.y, p83.w);
    }
    return curve1dLutTex.SampleLevel(s1, mad(p80yz.x, x, p80yz.y), 0.0f).x;
}

float4 main(PSInput inp) : SV_Target0
{
    // #2811: runtime-zero row offset for b0 space0 UserData reads on NVIDIA (SV_Position.w > 0 -> bit 31 is 0).
    const uint row0      = asuint(inp.pos.w) >> 31u;
    const uint shiftWord = ud[0u + row0].x;
    const uint lutBias   = srv_bias(shiftWord, 0u);
    const uint frameBias = srv_bias(shiftWord, 1u);
    const uint expBias   = srv_bias(shiftWord, 2u);

    const float2 uv = inp.tc0.xy;

    const bool useLutTonemap = (cbMain[81].y != 0u);
    const bool use1dCurve    = useLutTonemap && (cbMain[80].x != 0u);
    const bool useAltAdapt   = (cbMain[65].x != 0u);

    // 0. Depth linearization.
    const float  rawDepth  = depthTex.SampleLevel(s0, uv, 0.0f).x;
    const float2 depthProj = asfloat(cbMain[0].zw);
    const float  linearZ   = legacy_mul(depthProj.x, rcp((depthProj.y + 1.0f) - rawDepth));

    // 1. Main scene + overlay merge and 2D gradient color-grade.
    const float3 sceneRgb    = sceneColorTex.Sample(s1, uv).xyz;
    const float4 overlayRgba = overlayTex.SampleLevel(s2, uv, 0.0f);
    float3 col = mad(1.0f - overlayRgba.w, sceneRgb, overlayRgba.xyz);

    {
        const float4 c41 = asfloat(cbMain[41]);
        const float4 c42 = asfloat(cbMain[42]);
        const float4 c43 = asfloat(cbMain[43]);
        const float4 c44 = asfloat(cbMain[44]);
        const float4 c45 = asfloat(cbMain[45]);
        const float4 c46 = asfloat(cbMain[46]);
        const float4 c47 = asfloat(cbMain[47]);
        const float4 c48 = asfloat(cbMain[48]);
        const float4 c49 = asfloat(cbMain[49]);
        const float  minC = asfloat(cbMain[50].x);

        const float3 gY = gradeLutTex.Load(int3(2, 0, 0)).xyz;
        const float3 gX = gradeLutTex.Load(int3(3, 0, 0)).xyz;

        const float ty0 = saturate(c41.w + saturate(c44.y * uv.y));
        const float ty1 = saturate(saturate(c44.x * saturate(uv.y - c42.w)) - c43.w);
        const float tx0 = saturate(c46.x + saturate(c48.z * uv.x));
        const float tx1 = saturate(saturate(c48.y * saturate(uv.x - c47.x)) - c48.x);

        const float3 cY0     = max(minC, mad(c44.z, gY.x, c41.xyz));
        const float3 cY1_raw = max(minC, mad(c44.w, gY.y, c42.xyz));
        const float3 cY2     = max(minC, mad(c45.x, gY.z, c43.xyz));
        const float3 cY1     = mad(c49.z, mad(cY2 + cY0, 0.5f, -cY1_raw), cY1_raw);

        const float3 yA    = mad(cY1 - cY0, ty0, cY0);
        const float3 yB    = mad(cY2 - cY1, ty1, cY1);
        const float3 tintY = mad(yB - yA, uv.y, yA);

        const float3 cX0     = max(minC, mad(c48.w, gX.x, c45.yzw));
        const float3 cX1_raw = max(minC, mad(c49.x, gX.y, c46.yzw));
        const float3 cX2     = max(minC, mad(c49.y, gX.z, c47.yzw));
        const float3 cX1     = mad(c49.w, mad(cX2 + cX0, 0.5f, -cX1_raw), cX1_raw);

        const float3 xA    = mad(cX1 - cX0, tx0, cX0);
        const float3 xB    = mad(cX2 - cX1, tx1, cX1);
        const float3 tintX = mad(xB - xA, uv.x, xA);

        col = (tintY * col) * tintX;
    }

    // 2. Radial blur blend (computes radialMask once and reuses in Stage 4 if both active).
    const bool doBlur      = (cbMain[5].x != 0u);
    const bool hasRadial   = (cbMain[38].w != 0u);
    float      radialMask  = 0.0f;
    bool       radialReady = false;

    if (doBlur)
    {
        if (hasRadial)
        {
            radialMask  = eval_radial_mask(uv, asfloat(cbMain[38].w));
            radialReady = true;
        }
        const float  blurW   = saturate(mad(saturate(radialMask), asfloat(cbMain[5].y), asfloat(cbMain[5].x)));
        const float3 blurRgb = blurTex.Sample(s1, uv).xyz;
        col = mad(blurRgb - col, blurW, col);
    }

    // 3. Pre-exposure, base luma, darkMask, and auto-exposure adaptation.
    const float expScale = asfloat(expBuf.Load(expBias));
    col = col * expScale;

    const float baseLuma = mad(LUMA_B, col.z, mad(LUMA_R, col.x, LUMA_G * col.y));
    const float darkMask = 0.0399999991f * rcp(baseLuma + 0.0399999991f); // 0x3d23d70a

    const float2 adaptW = useAltAdapt
        ? saturate(adaptBuf[0].xy)
        : saturate(asfloat(cbMain[62].zw));

    float exposureMult = inp.tc0.z;
    if ((asuint(adaptW.x) | asuint(adaptW.y)) != 0u)
    {
        const float3 lowRgb   = lowResSceneTex.Sample(s1, uv).xyz * expScale;
        const float  lowLuma  = mad(LUMA_B, lowRgb.z, mad(LUMA_R, lowRgb.x, LUMA_G * lowRgb.y));
        const float2 lumClamp = asfloat(cbMain[67].yz);
        const float  clLow    = med3(lowLuma, lumClamp.x, lumClamp.y);

        const float4 p63 = asfloat(cbMain[63]);
        const float4 p66 = asfloat(cbMain[66]);

        const float evLow = eval_ev_target(clLow,    useAltAdapt, p63, p66);
        float       evCur = mad(adaptW.x, evLow - inp.tc1, inp.tc1);
        const float evPix = eval_ev_target(baseLuma, useAltAdapt, p63, p66);
        evCur             = mad(adaptW.y, evPix - evCur, evCur);
        exposureMult      = exp2(evCur);
    }

    // 4. Radial color tint.
    float3 tintedCol = col;
    if (hasRadial)
    {
        if (!radialReady)
        {
            radialMask = eval_radial_mask(uv, asfloat(cbMain[38].w));
        }
        const float3 tintMul = asfloat(cbMain[38].xyz);
        tintedCol = mad(mad(tintMul, col, -col), radialMask, col);
    }

    // 5. Tone mapping: Path A (3D LUTs + bloom + LTM + ODT) vs Path B (analytic filmic).
    float3 outRgb;
    float  cachedBn0   = 0.0f;
    bool   hasCachedBn = false;
    if (useLutTonemap)
    {
        // 5A1. Local tone mapping via 3D bilateral grid.
        float ltmGain = 1.0f;
        if (cbMain[60].x != 0u)
        {
            const float2 minMax  = gradeLutTex.Load(int3(4, 0, 0)).yz;
            const float3 p60yzw  = asfloat(cbMain[60].yzw);
            const float  p61x    = asfloat(cbMain[61].x);

            const float logExp   = log2(inp.tc0.z);
            const float logLum   = log2(baseLuma + 9.99999994e-09f); // 0x322bcc77
            const float logMin   = log2(minMax.x + 9.99999994e-09f);
            const float logMax   = log2(minMax.y + 9.99999994e-09f);
            const float logRange = max(9.99999994e-09f, logMax - logMin);
            const float zGrid    = mad(0.96875f * (logLum - logMin), rcp(logRange), 0.015625f);

            const float2 gridS   = bilateralGridTex.Sample(s1, float3(uv, zGrid)).xy;
            const float  baseS   = baseLumTex.Sample(s1, uv).x;
            const float  filtLum = select(0.00100000005f > gridS.y, baseS, legacy_mul(gridS.x, rcp(gridS.y)));

            const float  logBase = mad(p61x, baseS - filtLum, filtLum + logExp);
            const float  logTot  = logExp + logLum;
            const float  delta   = logBase + 2.47393107f; // 0x401e54e3
            const float  slope   = select(0.0f < delta, p60yzw.y, p60yzw.x);
            const float  detail  = mad(p60yzw.z, logTot - logBase, -2.47393107f - logTot);
            ltmGain = exp2(mad(slope, delta, detail));
        }

        // 5A2. Blue-noise jittered bloom composite & exposure (reuse bnX in Stage 10 dither -> -8.3M tex loads/frame at 4K).
        const uint   frame32  = frameBuf.Load(frameBias + 0x5f0u) & 31u;
        const uint2  bnCoord  = uint2(int2(inp.pos.xy)) & 63u;
        const float2 bloomP   = asfloat(cbMain[4].xy);
        const float2 grainSz  = asfloat(cbGrain[4].xy);
        const float2 jitScale = grainSz * bloomP.y;

        const float  bnX      = mad(blueNoiseTex.Load(int4(bnCoord.x, bnCoord.y, frame32, 0)).x, 2.0f, -1.0f);
        const float  bnY      = mad(blueNoiseTex.Load(int4(bnCoord.y, bnCoord.x, frame32, 0)).x, 2.0f, -1.0f);
        cachedBn0             = bnX;
        hasCachedBn           = true;
        const float2 bloomUv  = mad(jitScale, float2(bnX, bnY), uv);
        const float3 bloomRgb = bloomTex.Sample(s2, bloomUv).xyz * expScale;

        float3 hdr = max(0.0f, mad(bloomP.x, bloomRgb, tintedCol * ltmGain) * inp.tc0.z);

        // 5A3. Optional power gamma adjustment.
        if (cbMain[82].y != 0u)
        {
            const float pPow   = asfloat(cbMain[81].w);
            const float pPivot = asfloat(cbMain[82].x);
            const float invPiv = rcp(pPivot);
            hdr = float3(
                exp2(legacy_mul(pPow, log2(legacy_mul(hdr.x, invPiv)))),
                exp2(legacy_mul(pPow, log2(legacy_mul(hdr.y, invPiv)))),
                exp2(legacy_mul(pPow, log2(legacy_mul(hdr.z, invPiv))))) * pPivot;
        }

        // 5A4. Optional 1D pre-LUT tone curve.
        if (use1dCurve)
        {
            const float4 p83   = asfloat(cbMain[83]);
            const float2 p80yz = asfloat(cbMain[80].yz);
            hdr = float3(
                eval_1d_curve(hdr.x, p83, p80yz),
                eval_1d_curve(hdr.y, p83, p80yz),
                eval_1d_curve(hdr.z, p83, p80yz));
        }

        // 5A5. Primary 3D color-grading LUT.
        const float3 logUvw = mad(0.0692640767f, log2(hdr + 0.00310505205f), 0.592205286f);
        float3 graded = lutPrimaryTex.SampleLevel(s1, logUvw, 0.0f).xyz;

        // Optional depth- and mask-blended secondary/tertiary 3D LUTs.
        if (asint(lutInfoBuf.Load(lutBias)) >= 1)
        {
            const float4 dRamp = asfloat(lutInfoBuf.Load4(lutBias + 0x10u));
            const float4 mRamp = asfloat(lutInfoBuf.Load4(lutBias + 0x20u));
            const float2 mTail = asfloat(lutInfoBuf.Load2(lutBias + 0x30u));

            const float3 uvw2  = mad(0.969696999f, graded, 0.0151515156f); // 32/33, 0.5/33
            const float3 lut2  = lutDepthTex.SampleLevel(s1, uvw2, 0.0f).xyz;
            const float3 maskS = lutBlendMaskTex.Sample(s1, uv).xyz;

            const float dLo = saturate((linearZ - dRamp.x) * dRamp.y);
            const float dHi = saturate(mad(-dRamp.w, linearZ - dRamp.z, 1.0f));
            const float w2  = saturate(select(dRamp.z > linearZ, dLo, dHi) + mRamp.x);
            graded = mad(lut2 - graded, w2, graded);

            const float3 uvw3  = mad(0.969696999f, graded, 0.0151515156f);
            const float3 lut3  = lutMaskTex.SampleLevel(s1, uvw3, 0.0f).xyz;
            const float  mLo   = saturate((linearZ - mRamp.y) * mRamp.z);
            const float  mHi   = saturate(mad(-mTail.x, linearZ - mRamp.w, 1.0f));
            const float  w3    = saturate(select(mRamp.w > linearZ, mLo, mHi) + mTail.y);
            const float  maskL = mad(REC709_B, maskS.z, mad(REC709_R, maskS.x, REC709_G * maskS.y));
            graded = mad((lut3 - graded) * w3, maskL, graded);
        }

        // Display ODT 3D LUT.
        const float  odtSize  = asfloat(cbMain[82].z);
        const float  invSize  = rcp(odtSize);
        const float  odtScale = legacy_mul(odtSize - 1.0f, invSize);
        const float  odtOff   = 0.5f * invSize;

        const float3 linOdt = mad(0.180000007f, exp2((graded + (-0.418377310f)) * 14.0f), 1.00000001e-07f);
        const float3 uvwOdt = mad(odtScale, mad(0.0714285746f, log2(linOdt), 0.595086694f), odtOff);
        outRgb              = lutOdtTex.SampleLevel(s1, uvwOdt, 0.0f).xyz;
    }
    else
    {
        // Path B: Analytic filmic curve.
        const float3 f0 = filmicBuf[0].xyz;
        const float4 f1 = filmicBuf[1];
        const float3 c  = max(0.0f, tintedCol * exposureMult);

        const float3 num = mad(mad(c, f0.x, f1.x), c, f1.y);
        const float3 den = mad(mad(c, f0.x, f0.y), c, f1.z);
        outRgb = saturate(mad(num, rcp(den), -f1.w) * f0.z);
    }

    // 6. 1D LUT Vignette.
    if (cbMain[34].w != 0u)
    {
        const float4 p33 = asfloat(cbMain[33]);
        const float4 p34 = asfloat(cbMain[34]);
        const float4 p35 = asfloat(cbMain[35]);
        const float4 p36 = asfloat(cbMain[36]);

        const float2 d  = uv - p33.xy;
        const float  rx = p33.z * mad(p35.y, d.y, p35.x * d.x);
        const float  ry = p33.w * mad(p35.w, d.y, p35.z * d.x);
        const float  r  = saturate(mad(rx, rx, mad(ry, ry, -p36.x)) * p36.w);
        const float  vw = p34.w * vignetteTex.Sample(s1, r).w;

        if (p36.z > 1.0f)
        {
            const float3 comp   = float3(
                legacy_mul(outRgb.x, rcp(p36.z + outRgb.x)),
                legacy_mul(outRgb.y, rcp(p36.z + outRgb.y)),
                legacy_mul(outRgb.z, rcp(p36.z + outRgb.z)));
            const float3 vigCol = float3(med3(p34.x, 0.0f, 0.5f), med3(p34.y, 0.0f, 0.5f), med3(p34.z, 0.0f, 0.5f));
            const float3 bl     = mad(vigCol - comp, vw, comp);
            outRgb = float3(
                legacy_mul(p36.z * bl.x, rcp(max(9.99999997e-07f, 1.0f - bl.x))),
                legacy_mul(p36.z * bl.y, rcp(max(9.99999997e-07f, 1.0f - bl.y))),
                legacy_mul(p36.z * bl.z, rcp(max(9.99999997e-07f, 1.0f - bl.z))));
        }
        else
        {
            outRgb = mad(p34.xyz - outRgb, vw, outRgb);
        }
    }

    // 7. sRGB / OETF encode (analytic filmic path only).
    if (!useLutTonemap)
    {
        const float  linSlope = asfloat(cbTone[2].w);
        const float3 p3       = asfloat(cbTone[3].xyz);
        const float3 powVal   = float3(
            mad(exp2(legacy_mul(p3.x, log2(outRgb.x))), p3.y, -p3.z),
            mad(exp2(legacy_mul(p3.x, log2(outRgb.y))), p3.y, -p3.z),
            mad(exp2(legacy_mul(p3.x, log2(outRgb.z))), p3.y, -p3.z));
        const float3 linVal   = outRgb * linSlope;
        outRgb = select(0.00313080009f > outRgb, linVal, powVal);
    }

    // 8. Dark-luma color-matrix desaturation.
    {
        const float4 p69 = asfloat(cbMain[69]);
        const float2 p70 = asfloat(cbMain[70].xy);

        const float cx = mad(0.160699993f, outRgb.z, mad(0.324400008f, outRgb.y, 0.514900029f * outRgb.x));
        const float cy = mad(0.0641999990f, outRgb.z, mad(0.670400023f, outRgb.y, 0.265399992f * outRgb.x));
        const float cz = mad(0.850399971f, outRgb.z, mad(0.124799997f, outRgb.y, 0.0248000007f * outRgb.x));

        const float mcx = max(0.00999999978f, cx);
        const float mcy = max(0.0f, cy);
        const float mcz = max(0.0f, cz);
        const float r   = mad(mad(mcz + mcy, rcp(mcx), 1.0f), 1.33000004f, -1.67999995f);
        const float k   = p69.w * (r * mcy);
        const float w   = saturate(mad(darkMask, p70.x, p70.y));
        outRgb = mad(mad(k, p69.xyz, -outRgb), w, outRgb);
    }

    // 9. Screen dirt / damage overlay texture.
    if (cbMain[72].w != 0u)
    {
        const float4 p72 = asfloat(cbMain[72]);
        const float4 p73 = asfloat(cbMain[73]);
        const float  uDen = mad(p73.y - p73.x, uv.x, p73.x);
        const float  vDen = mad(p73.z - p73.w, uv.y, p73.w);
        const float2 ovUv = float2(
            mad(legacy_mul(p72.z * (uv.x - 0.5f), rcp(vDen)), 1.0f, 0.5f - p72.x),
            mad(legacy_mul(p72.z * (uv.y - 0.5f), rcp(uDen)), 1.0f, 0.5f - p72.y));
        const float3 ovRgb = screenOverlayTex.Sample(s1, ovUv).xyz;
        outRgb = mad(ovRgb - outRgb, p72.w, outRgb);
    }

    // 10. Blue-noise dither, Rec.709 luma alpha, and final SDR clamp.
    const float outLuma = mad(LUMA_B, outRgb.z, mad(LUMA_R, outRgb.x, LUMA_G * outRgb.y));
    float d;
    if (hasCachedBn)
    {
        d = cachedBn0;
    }
    else
    {
        const uint  frame32 = frameBuf.Load(frameBias + 0x5f0u) & 31u;
        const uint2 bnCoord = uint2(inp.pos.xy) & 63u;
        d = mad(blueNoiseTex.Load(int4(bnCoord.x, bnCoord.y, frame32, 0)).x, 2.0f, -1.0f);
    }

    const bool hdrOutput = (cbTone[0].w != 0u);
    if (hdrOutput)
    {
        d = (1.0f - sqrt(1.0f - abs(d))) * copysign_one_or_zero(d);
    }

    const float3 ditherAmp = asfloat(cbMain[24].xyz);
    outRgb = mad(ditherAmp, d, outRgb);

    float4 result = float4(outRgb, outLuma);
    if (!hdrOutput)
    {
        result = saturate(result);
    }
    return result;
}
