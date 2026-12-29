// 43e24028d4a1faef, pixel: PS_DeferredTextured_c5fd36bb (single-layer world G-buffer fill).
// Native Wave32-optimized, 100% bit-exact lossless promoted HLSL replacement.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 33 DW NV / 29 DW non-NV <= 35 DW):
//   - b0, space0: UserData (uint4 ud[4]; ud[0u + zeroRow].x = shift 0, ud[3u + zeroRow].z = matByteOff)
//     All b0 reads add opaque zeroRow = WaveReadLaneFirst(asuint(pos.w)) >> 31u (#2811 safe on NV & AMD).
//   - b128..b129, space1: 2 native root CBVs (.cbvs, 4 DW) with direct static constant-bank indexing.
//   - t128..t131, space1: 4 native root raw SRVs (.srvs, 8 DW; shift bits [7:0]).
//   - t0..t4,     space2: 5 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW;
//                         raw t0 shift in bits [31:30]).
//   - s0..s1,     space0: 2 immediate static samplers (0 DW; s0 comparison, s1 linear).
//   - SamplerDescriptorHeap[66, 67, 75, 82] and ResourceDescriptorHeap[min(WaveReadLaneFirst(id & mask), TITLE_LIMIT)].
//
// Key lossless optimizations vs translated GFX10->DXIL (16.5 KB, 1,447 IR lines):
//   1. Coalesces 5 scalar tex_ids loads into 1x Load4 + 1x Load2 (with wave-uniform hoisting),
//      coalesces cam_buf overlapping loads into 3x Load4 + 1x Load, and eliminates duplicate rain_buf[504] load.
//   2. Replaces 17 manual QuadReadLaneAt swizzles (anti-tiling gradients + specular AA normal derivatives)
//      with native hardware ddx_coarse / ddy_coarse.
//   3. Collapses 3 branched sRGB-to-linear blocks on draw-uniform mat_cb[10].xyz into branchless scalar math
//      and simplifies the detail normal UDN unpack/repack identity.
//   4. Hoists wave-uniform material descriptor handles via WaveReadLaneFirst for SGPR/UR allocation.

#pragma dxc diagnostic ignored "-Winline-asm"

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer MatCb  : register(b128, space1) { uint4 mat_cb[16];  }; // (2, 0)
cbuffer ViewCb : register(b129, space1) { uint4 view_cb[13]; }; // (1, 5)

// Native promoted root raw SRVs (.srvs, space1; shift bits [7:0] in ud[0].x).
ByteAddressBuffer rain_buf  : register(t128, space1); // (0, 50)  552 B, shift [1:0]
ByteAddressBuffer frame_buf : register(t129, space1); // (0, 55) 1736 B, shift [3:2]
ByteAddressBuffer cam_buf   : register(t130, space1); // (1,  3)   84 B, shift [5:4]
ByteAddressBuffer obj_buf   : register(t131, space1); // (1,  1)   24 B, shift [7:6]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 5 contiguous entries = 1 root DW).
ByteAddressBuffer      tex_ids        : register(t0, space2); // (0,  86) raw, shift [31:30]
Texture2D<float4>      tex_wet        : register(t1, space2); // (0,  98)
Texture2DArray<float4> tex_noise      : register(t2, space2); // (0, 158)
Texture2D<float4>      tex_rain_depth : register(t3, space2); // (0, 162)
Texture2D<float4>      tex_rain_cmp   : register(t4, space2); // (0, 163)

// Immediate static samplers (space0, 0 root DW).
SamplerComparisonState s_rain_cmp : register(s0, space0);
SamplerState           s_rain_lin : register(s1, space0);

static const uint  RAW_MAX_OFFSET   = 2147483584u;
static const uint  TITLE_INDEX_MASK = 0x07ffffffu;
static const uint  SIGN_BIT         = 0x80000000u;
static const float FLT_MIN_N        = asfloat(0x00800000u);
static const float RCP_255          = asfloat(0x3b808081u);

uint srv_bias(uint sw, uint idx)   { return ((sw >> (idx << 1u)) & 3u) << 2u; }
uint tsrv_bias(uint sw, uint treg) { return ((sw >> (30u - (treg << 1u))) & 3u) << 2u; }

bool is_zero_bits(float x)
{
    return (asuint(x) << 1u) == 0u;
}

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

// GCN v_rcp_f32 forces -Inf -> +Inf on reciprocal of -0.0.
float rcp_gcn(float x)
{
    precise float r = 1.0f / x;
    return select(isinf(r), asfloat(asuint(r) & 0x7fffffffu), r);
}

float sat_frac(float x)
{
    float r = frac(x);
    return select(r >= 1.0f, asfloat(0x3f7fffffu), r);
}

float gcn_sin_turns(float turns)
{
    float r = turns - trunc(turns);
    return sin((r - round(r)) * asfloat(0x40c90fdbu));
}

float med3(float a, float b, float c)
{
    return max(min(a, b), min(max(a, b), c));
}

float srgb_to_linear(float c)
{
    float linHi = exp2(asfloat(0x4019999au) * log2(asfloat(0x3f72a76fu) * max(c + asfloat(0x3d6147aeu), FLT_MIN_N)));
    return select(c > asfloat(0x3d25aee6u), linHi, asfloat(0x3d9e8391u) * c);
}

// Exact overlay delta of cavity/detail value around base `a` (`maskTex.z`) with detail `b` (`detVal`).
float overlay_delta(float a, float b)
{
    float twoA = a + a;
    float low  = mad(twoA, b, -a);
    float high = mad(-2.0f * (1.0f - a), 1.0f - b, mad(-twoA, b, 1.0f));
    return mad(high, select(0.5f > a, 0.0f, 1.0f), low);
}

struct PSInput
{
    noperspective float4 pos    : SV_Position; // reg 0: xyzw (used: xy w)
    linear float4        col1   : COLOR1;      // reg 1: xyzw (used: xyz)
    linear float2        uv     : TEXCOORD0;   // reg 2: xy   (used: xy)
    linear float         tc9    : TEXCOORD9;   // reg 2: z    (used: z)
    linear float3        nrm_ws : TEXCOORD1;   // reg 3: xyz  (used: xyz)
    linear float4        tan_ws : TEXCOORD4;   // reg 4: xyzw (used: xyzw)
    linear float3        pos_ws : TEXCOORD3;   // reg 5: xyz  (used: xyz)
    linear float4        prev   : TEXCOORD10;  // reg 6: xyzw (used: xy w)
};

struct PSOutput
{
    float4 rt0 : SV_Target0;
    float4 rt1 : SV_Target1;
    float4 rt2 : SV_Target2;
    float4 rt3 : SV_Target3;
    float2 rt4 : SV_Target4;
};

PSOutput main(PSInput inp)
{
    // #2811: opaque runtime 0 row offset for b0 UserData root constants (NVIDIA & non-NVIDIA safe).
    const uint zeroRow = WaveReadLaneFirst(asuint(inp.pos.w)) >> 31u;
    const uint shifts  = WaveReadLaneFirst(ud[0u + zeroRow].x);
    const uint mat     = WaveReadLaneFirst(ud[3u + zeroRow].z);

    const uint sh128 = srv_bias(shifts, 0u);  // rain_buf
    const uint sh129 = srv_bias(shifts, 1u);  // frame_buf
    const uint sh130 = srv_bias(shifts, 2u);  // cam_buf
    const uint sh131 = srv_bias(shifts, 3u);  // obj_buf
    const uint sh_t0 = tsrv_bias(shifts, 0u); // tex_ids

    // Load material texture IDs (coalesced Load4 + Load2, branchless, wave-uniform).
    const uint idsBase = min(mat, RAW_MAX_OFFSET - sh_t0 - 20u) + sh_t0;
    const uint4 ids0 = tex_ids.Load4(idsBase);
    const uint2 ids4 = tex_ids.Load2(idsBase + 16u);
    const uint id_alb    = ids0.x;
    const uint id_mask   = ids0.y;
    const uint id_detail = ids0.w;
    const uint id_spec   = ids4.x;
    const uint id_nrm    = ids4.y;

    Texture2D<float4>      tex_alb    = ResourceDescriptorHeap[min(WaveReadLaneFirst(id_alb    & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_mask   = ResourceDescriptorHeap[min(WaveReadLaneFirst(id_mask   & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2DArray<float4> tex_detail = ResourceDescriptorHeap[min(WaveReadLaneFirst(id_detail & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_spec   = ResourceDescriptorHeap[min(WaveReadLaneFirst(id_spec   & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_nrm    = ResourceDescriptorHeap[min(WaveReadLaneFirst(id_nrm    & TITLE_INDEX_MASK), TITLE_LIMIT)];

    SamplerState s66 = SamplerDescriptorHeap[66];
    SamplerState s67 = SamplerDescriptorHeap[67];
    SamplerState s75 = SamplerDescriptorHeap[75];
    SamplerState s82 = SamplerDescriptorHeap[82];

    // Camera basis + world-relative position.
    const float4 c16 = asfloat(cam_buf.Load4(16u + sh130));
    const float4 c32 = asfloat(cam_buf.Load4(32u + sh130));
    const float  c48 = asfloat(cam_buf.Load(48u + sh130));
    const float4 c68 = asfloat(cam_buf.Load4(68u + sh130));

    const float ndcX = mad(inp.pos.x + inp.pos.x, c68.z, -1.0f);
    const float ndcY = mad(-(inp.pos.y + inp.pos.y), c68.w, 1.0f);
    const float3 rayDir = float3(
        mad(c16.x, ndcX, mad(ndcY, c16.y, c16.z)),
        mad(c16.w, ndcX, mad(ndcY, c32.x, c32.y)),
        mad(c32.z, ndcX, mad(ndcY, c32.w, c48)));

    const float3 camOrigin = asfloat(view_cb[12].xyz);
    const float3 relPos = inp.pos_ws - camOrigin;

    // Rain / roof occlusion (uniform branch).
    const uint2 rain532    = rain_buf.Load2(532u + sh128);
    const uint  rainFlags  = rain532.x;
    const float wetUvScale = asfloat(rain532.y);
    const uint  rain504    = rain_buf.Load(504u + sh128);

    float rainVis;
    [branch]
    if ((rainFlags & 1u) == 0u)
    {
        const float3 rScale = asfloat(rain_buf.Load3(148u + sh128));
        const float3 rBias  = asfloat(rain_buf.Load3(160u + sh128));
        const float3 rc = mad(rScale, relPos, rBias);
        rainVis = tex_rain_cmp.SampleCmpLevelZero(s_rain_cmp, rc.xy, saturate(rc.z));
    }
    else
    {
        const float4 s172 = asfloat(rain_buf.Load4(172u + sh128));
        const float2 s188 = asfloat(rain_buf.Load2(188u + sh128));
        const uint2  s468 = rain_buf.Load2(468u + sh128);
        const float3 rc   = mad(s172.xyz, relPos, float3(s172.w, s188));
        const float  dMap = tex_rain_depth.Sample(s_rain_lin, rc.xy).x;

        const float p0 = f16tof32(s468.y);
        const float p1 = f16tof32(s468.y >> 16u);
        const float q0 = f16tof32(s468.x);
        const float q1 = f16tof32(s468.x >> 16u);
        const float r0 = f16tof32(rain504);

        const float d = saturate(legacy_mul((saturate(rc.z) - dMap) - p1, rcp_gcn(p0 - p1)));
        const float e = exp2((asfloat(0xbfb8aa3bu) * d) * q1);
        rainVis = saturate(legacy_mul(e - r0, rcp_gcn(q0 - r0)));
    }

    // Base material texture samples.
    const float4 maskTex = tex_mask.Sample(s67, inp.uv);
    const float2 specTex = tex_spec.Sample(s67, inp.uv).xy;
    const float3 albTex  = tex_alb.Sample(s82, inp.uv).xyz;

    // Optional UV rotation for detail texture (draw-uniform).
    const uint4 cb12 = mat_cb[12];
    const uint rotBits = cb12.w;
    float2 detUV = inp.uv;
    [branch]
    if (rotBits != 0u)
    {
        const float deg = asfloat(rotBits);
        const float turns = deg * asfloat(0x3b360b60u);
        const float r = mad(asfloat(0x3b360b60u), deg, -trunc(turns));
        const float ang = (r - round(r)) * asfloat(0x40c90fdbu);
        float s, c;
        sincos(ang, s, c);
        detUV = float2(mad(c, inp.uv.x, -(s * inp.uv.y)),
                       mad(c, inp.uv.y,   s * inp.uv.x));
    }

    // Detail map & optional anti-tiling (draw-uniform).
    const uint4 cb11 = mat_cb[11];
    const float tileU = asfloat(cb11.z);
    const float tileV = asfloat(cb11.w);
    float2 detDn = float2(0.0f, 0.0f);
    float  detVal = 0.5f;

    [branch]
    if (!(tileU == 24.0f && tileV == 24.0f))
    {
        const float detMaskOvr = asfloat(cb12.x);
        const float detStrength = select(detMaskOvr < 0.0f, maskTex.x, detMaskOvr);

        float sliceRaw = asfloat(cb12.y);
        [branch]
        if (sliceRaw < 0.0f)
        {
            const uint  sel  = uint(16.0f * maskTex.y) << 1u;
            const uint3 cb15 = mat_cb[15].xyz;
            const uint  idx  = ((cb15.x >> sel) & 3u)
                             | (((cb15.y >> sel) & 3u) << 2u)
                             | (((cb15.z >> sel) & 3u) << 4u);
            sliceRaw = float(idx);
        }
        const float slice = round(trunc(sliceRaw));
        const float2 duv = float2((tileU * inp.tc9) * detUV.x, (tileV * inp.tc9) * detUV.y);

        float3 detSample;
        [branch]
        if (asfloat(cb12.z) != 0.0f)
        {
            const float2 ddxUV = ddx_coarse(duv);
            const float2 ddyUV = ddy_coarse(duv);
            const float  nVal  = tex_noise.SampleLevel(s66, float3(duv * asfloat(0x3ca3d70au), 0.0f), 0.0f).x;
            const float  f8    = 8.0f * nVal;
            const float  ffrac = sat_frac(f8);
            const float  fl    = floor(f8);
            const float  off0  = gcn_sin_turns(asfloat(0x3ef47644u) * fl);
            const float  off1  = gcn_sin_turns(asfloat(0x3ef47644u) * (fl + 1.0f));
            const float3 s0    = tex_detail.SampleGrad(s75, float3(duv + off0, slice), ddxUV, ddyUV).xyz;
            const float3 s1    = tex_detail.SampleGrad(s75, float3(duv + off1, slice), ddxUV, ddyUV).xyz;
            const float  diff  = ((s0.x + s0.z) + s0.y) - s1.z - s1.x - s1.y;
            const float  blend = saturate(mad(asfloat(0xbdcccccdu), diff, ffrac));
            detSample = mad(s1 - s0, blend, s0);
        }
        else
        {
            detSample = tex_detail.Sample(s75, float3(duv, slice)).xyz;
        }

        const float detNrmScale = asfloat(cb11.y);
        detDn  = (mad(detSample.xy, 2.0f, -1.0f) * detNrmScale) * detStrength;
        detVal = mad(detSample.z - 0.5f, detStrength, 0.5f);
    }

    // Normal map + UDN detail normal blend + tangent frame transform.
    const float2 nrmTex = tex_nrm.Sample(s75, inp.uv).xy;
    const float2 nm = mad(nrmTex, 2.0f, -1.0f);
    const float  udnK = 0.5f * mad(-nm.x, detDn.x, mad(-nm.y, detDn.y, 2.0f));
    float2 nTS_xy = mad(udnK, nm, detDn);
    const float nTS_z = sqrt(max(asfloat(0x38d1b717u), mad(-nTS_xy.x, nTS_xy.x, mad(-nTS_xy.y, nTS_xy.y, 1.0f))));

    const float nScale = asfloat(mat_cb[6].w);
    if (nScale != 1.0f)
    {
        nTS_xy *= nScale;
    }

    const float3 T_in = inp.tan_ws.xyz;
    const float3 N_in = inp.nrm_ws;
    const float3 B_raw = float3(
        mad(N_in.z, T_in.y, -(N_in.y * T_in.z)),
        mad(N_in.x, T_in.z, -(N_in.z * T_in.x)),
        mad(N_in.y, T_in.x, -(N_in.x * T_in.y))) * inp.tan_ws.w;

    const float3 T_norm = T_in  * rsqrt(max(dot(T_in,  T_in),  FLT_MIN_N));
    const float3 B_norm = B_raw * rsqrt(max(dot(B_raw, B_raw), FLT_MIN_N));
    const float3 N_norm = N_in  * rsqrt(max(dot(N_in,  N_in),  FLT_MIN_N));

    const float3 N_raw = mad(T_norm, nTS_xy.x, mad(B_norm, nTS_xy.y, N_norm * nTS_z));
    const float3 N_ws  = N_raw * rsqrt(max(dot(N_raw, N_raw), FLT_MIN_N));

    // Material tint, vertex color blend, detail albedo & roughness.
    const uint4 cb2  = mat_cb[2];
    const uint4 cb9  = mat_cb[9];
    const uint4 cb13 = mat_cb[13];

    const float invMaskW = 1.0f - maskTex.w;
    const float cb9z     = asfloat(cb9.z);
    const float cb9w     = asfloat(cb9.w);
    const float matWeight = saturate(asfloat(cb2.z) + saturate(invMaskW - cb9z));
    const float prodA = cb9z * invMaskW;
    const float madA  = mad(-invMaskW, cb9z, 1.0f);

    const float tS = saturate(madA + madA);
    const float vcolWeight = mad(cb9w, mad(tS * tS, mad(tS, -2.0f, 3.0f), -madA), madA);
    const float tC = saturate((0.5f - prodA) * 2.0f);
    const float tintWeight = cb9w * ((tC * tC) * mad(tC, -2.0f, 3.0f));

    const float3 tintSRGB = asfloat(mat_cb[10].xyz);
    const float3 tintLin  = float3(srgb_to_linear(tintSRGB.x), srgb_to_linear(tintSRGB.y), srgb_to_linear(tintSRGB.z));
    const float3 vcolMod  = mad(vcolWeight, inp.col1.xyz - 1.0f, 1.0f);
    const float3 finalTint = mad(tintLin - vcolMod, tintWeight, vcolMod);

    const float detAlbGain = mad(mad(saturate(detVal), 2.0f, -1.0f), asfloat(cb13.x), 1.0f);
    const float3 albedo = (detAlbGain * albTex) * finalTint;

    const float rough0 = mad(asfloat(cb13.y), saturate(mad(detVal, -2.0f, 1.0f)), specTex.y);
    const float roughBase = saturate(mad(0.5f * saturate(mad(detVal, 2.0f, -1.0f)), asfloat(cb13.z), rough0));

    // View vector, Fresnel grazing roughness boost, and wetness.
    const float3 viewPos = rayDir * inp.pos.w;
    const float  invViewD = rsqrt(dot(viewPos, viewPos));
    const float3 V = float3(legacy_mul(viewPos.x, -invViewD),
                            legacy_mul(viewPos.y, -invViewD),
                            legacy_mul(viewPos.z, -invViewD));

    const float f1  = saturate(1.0f - dot(N_ws, V));
    const float f2  = f1 * f1;
    const float f4  = f2 * f2;
    const float f10 = (f4 * f4) * f2;
    const uint4 cb1 = mat_cb[1];
    const float rough = mad(f10, mad(asfloat(cb1.w) + 1.0f, roughBase, -roughBase), roughBase);

    // Specular anti-aliasing from coarse normal derivatives (draw-uniform branch).
    const float specAAScale = asfloat(mat_cb[8].y);
    float roughFinal = rough;
    [branch]
    if (specAAScale > 0.0f)
    {
        const float3 dNdx = ddx_coarse(N_ws);
        const float3 dNdy = ddy_coarse(N_ws);
        const float  normVar = dot(dNdy, dNdy) + dot(dNdx, dNdx);
        const float  aaBias  = asfloat(frame_buf.Load(1568u + sh129));
        const float  specAA  = sqrt(min(asfloat(0x3e3851ecu),
            ((specAAScale * asfloat(0x3e22f983u)) * normVar) * (aaBias + 1.0f)));
        roughFinal = saturate(specAA + rough);
    }

    // Wetness accumulation.
    const float2 wetUV     = mad(wetUvScale, viewPos.xy - camOrigin.xy, 0.5f);
    const float  wetSample = tex_wet.SampleLevel(s66, wetUV, 0.0f).x;
    const float  rainMinZ  = asfloat(rain_buf.Load(232u + sh128));
    const uint   rain548   = rain_buf.Load(548u + sh128);
    const float  wetLo     = f16tof32(rain548);
    const float  wetHi     = f16tof32(rain548 >> 16u);
    const float  rainBias  = asfloat(0x3f010101u) - f16tof32(rain504 >> 16u);
    const float  upMask    = saturate(asfloat(0x3fc4ec4fu) * (inp.nrm_ws.z - rainMinZ));
    const float  rainWet   = ((med3(wetSample, wetLo, wetHi) * rainVis) * upMask) * rainBias;

    const uint4 obj0 = obj_buf.Load4(sh131);
    const float objWet = float(obj0.w & 255u) * RCP_255;
    const bool  objWetMode = ((obj0.w >> 11u) & 1u) != 0u;
    const float wetRaw = max((asfloat(obj0.x) <= 0.0f) ? rainWet : 0.0f,
                             objWetMode ? 0.0f : (objWet * rainBias));
    const float dryFloor = max(asfloat(cb1.y), objWetMode ? objWet : 0.0f);
    const float wetClampedOut = clamp(mad(-saturate(mad(-10.0f, wetRaw, 1.0f)), dryFloor, wetRaw), -1.0f, 1.0f);

    // Distance-based ambient occlusion / cavity encoding.
    const float2 fr304 = asfloat(frame_buf.Load2(304u + sh129));
    const float4 fr312 = asfloat(frame_buf.Load4(312u + sh129));
    const float  tDist = saturate(legacy_mul(inp.pos.w - fr312.x, rcp_gcn(fr312.y - fr312.x)));
    const float  biasBase = 1.0f - sqrt(abs(fr312.z));
    const float  biasK = select(fr312.z > 0.0f, 1.0f / biasBase, biasBase);
    const float  dBias = (fr312.w - tDist) * biasK;
    const float  gainLo = legacy_mul(fr312.w * tDist, 1.0f / (dBias + tDist));
    const float  gainHi = mad((1.0f - fr312.w) * (tDist - 1.0f), 1.0f / ((asfloat(0x3f800008u) - tDist) - dBias), 1.0f);
    const float  gainCurve = saturate(select(fr312.w > tDist, gainLo, gainHi));

    const float cavityTerm = mad(asfloat(mat_cb[14].w), overlay_delta(maskTex.z, detVal),
                                 maskTex.z + asfloat(0xbefcfcfdu));
    const float aoVal      = mad(asfloat(mat_cb[0].w), cavityTerm, asfloat(cb1.x));
    const float aoScaled   = mad(fr304.y - fr304.x, gainCurve, fr304.x) * aoVal;
    const float viewDotN   = dot(inp.nrm_ws, V);
    const float aoDenom    = (asfloat(0x40384a12u) * max(asfloat(0x3e31ceafu), viewDotN)) * fr304.y;
    const float aoNorm     = legacy_mul(aoScaled, 1.0f / aoDenom);
    const float aoSignedSq = asfloat((asuint(aoNorm) & SIGN_BIT) | (asuint(sqrt(abs(aoNorm))) & 0x7fffffffu));
    const float aoEnc      = saturate(mad(aoSignedSq, 0.5f, 0.5f));

    // IGN dither (frameIdx + 19).
    const uint  frameIdx = frame_buf.Load(1520u + sh129);
    const float fseed    = float((frameIdx + 19u) & 63u);
    const float ny0      = mad(asfloat(0x40b2d2d8u), fseed, inp.pos.y);
    const float nx0      = mad(asfloat(0x40b2d2d8u), fseed, inp.pos.x);
    const float ign      = sat_frac(asfloat(0x4253ee82u)
        * sat_frac(mad(asfloat(0x3d897143u), nx0, asfloat(0x3bbf4590u) * ny0)));
    const float dither8  = mad(ign, asfloat(0x3c008081u), asfloat(0xbb808081u));

    // Quad-uniform material flag election.
    const uint matSubId = (maskTex.w > 0.5f) ? uint(asfloat(cb2.x)) : 0u;
    float qWeight = matWeight + QuadReadAcrossX(matWeight);
    qWeight += QuadReadAcrossY(qWeight);
    uint qId = matSubId + QuadReadAcrossX(matSubId);
    qId += QuadReadAcrossY(qId);
    const bool quadHasWeight = qWeight > 0.0f;

    uint  matFlags;
    float rt2w_val;
    if (qId != 0u)
    {
        const uint q4 = uint(15.0f * saturate(mad(asfloat(0x3e088889u), ign, matWeight + asfloat(0xbd888889u))));
        const uint packed = ((q4 << 4u) | matSubId) & 255u;
        matFlags = quadHasWeight ? 27u : 26u;
        rt2w_val = quadHasWeight ? (float(packed) * RCP_255) : (float(matSubId) * RCP_255);
    }
    else
    {
        matFlags = quadHasWeight ? 5u : 0u;
        rt2w_val = quadHasWeight ? matWeight : 0.0f;
    }

    // 24-bit octahedral normal encoding.
    const float invL1 = 1.0f / ((abs(N_ws.y) + abs(N_ws.x)) + abs(N_ws.z));
    const float enx   = legacy_mul(N_ws.x, invL1);
    const float eny   = legacy_mul(N_ws.y, invL1);
    const uint  eb    = asuint(saturate(legacy_mul(N_ws.z, -invL1)));
    const float ox    = mad(N_ws.x, invL1, asfloat((enx >= 0.0f) ? eb : (eb ^ SIGN_BIT)));
    const float oy    = mad(N_ws.y, invL1, asfloat((eny >= 0.0f) ? eb : (eb ^ SIGN_BIT)));
    const uint  qx    = uint(mad(2047.5f, ox, 2047.5f));
    const uint  qy    = uint(mad(2047.5f, oy, 2047.5f));
    const uint  p24   = (qy << 12u) | qx;
    const float3 nrmEnc = float3(float(qx & 255u), float((p24 >> 8u) & 255u), float((p24 >> 16u) & 255u)) * RCP_255;

    // Metallic / dielectric F0 encoding.
    const float  dielF0 = saturate(mad(asfloat(cb2.y), asfloat(0x3d23d70au), asfloat(0x3d23d70au)));
    const float2 fr1728 = asfloat(frame_buf.Load2(1728u + sh129));
    const float  maxAlb = max(max(albedo.r, albedo.g), albedo.b);
    const float  f0T    = saturate(legacy_mul(maxAlb - fr1728.x, rcp_gcn(fr1728.y - fr1728.x)));
    const float  metal  = specTex.x;
    const float  oneMinusMetal = saturate(1.0f - metal);
    const float3 f0Base = mad(-f0T, dielF0, albedo);
    const float  f0One  = mad(-f0T, dielF0, 1.0f);
    const float3 specF0 = sqrt(1.0f - sqrt(mad(metal, -f0Base, f0One)));

    // Entity ID & screen-space motion vector.
    const uint entityId = obj_buf.Load(20u + sh131);
    precise float invPrevW = 1.0f / inp.prev.w;
    precise float pvx = is_zero_bits(inp.prev.x) ? 0.0f : inp.prev.x * invPrevW;
    precise float pvy = is_zero_bits(inp.prev.y) ? 0.0f : inp.prev.y * invPrevW;

    PSOutput o;
    o.rt0 = float4(albedo * oneMinusMetal, float(matFlags) * RCP_255);
    o.rt1 = float4(1.0f - roughFinal, nrmEnc);
    o.rt2 = float4(specF0, (matFlags != 0u) ? rt2w_val : 0.5f);
    o.rt3 = float4(saturate(aoEnc + dither8),
                   saturate(wetClampedOut + dither8),
                   float(entityId & 255u) * RCP_255,
                   float((entityId >> 8u) & 255u) * RCP_255);
    o.rt4 = float2((pvx - inp.pos.x) + c68.x * 0.5f,
                   (pvy - inp.pos.y) + c68.y * 0.5f);
    return o;
}
