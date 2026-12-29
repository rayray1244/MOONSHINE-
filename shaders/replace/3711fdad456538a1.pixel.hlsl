// 3711fdad456538a1, pixel: PS_DeferredTextured_4dbafe93 (two-layer blended + decal overlay world G-buffer fill).
// Native Wave32-optimized, 100% bit-exact lossless promoted HLSL replacement.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 33 DW NV / 29 DW non-NV <= 35 DW):
//   - b0, space0: UserData (uint4 ud[4]; ud[0u + zeroRow].x = shift 0, ud[3u + zeroRow].z = matByteOff)
//     All b0 reads add opaque zeroRow = WaveReadLaneFirst(asuint(pos.w)) >> 31u (#2811 safe on NV & AMD).
//   - b128..b129, space1: 2 native root CBVs (.cbvs, 4 DW) with direct static constant-bank indexing.
//   - t128..t131, space1: 4 native root raw SRVs (.srvs, 8 DW; shift bits [7:0]).
//   - t0..t6,     space2: 7 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW;
//                         raw t0..t4 shifts in bits [31:22], zero overlap with [7:0]).
//   - SamplerDescriptorHeap[66, 67, 75] and ResourceDescriptorHeap[min(WaveReadLaneFirst(id & mask), TITLE_LIMIT)].
//
// Key lossless optimizations vs translated GFX10->DXIL (23.5 KB, 2,200 IR lines):
//   1. Eliminates a duplicate full-resolution Layer-2 albedo Texture2D.Sample on every pixel when
//      mat_cb[17].y == 0 (the translated DXIL sampled tex_l2_alb once for .a and again for .rgba at
//      identical UVs and sampler!).
//   2. Coalesces 11 scalar tex_ids loads into 3x Load4, 9 scalar palette_buf loads into 2x Load4 + Load,
//      2 scalar entity_buf loads into 1x Load2, and eliminates duplicate mat_inst_buf / mat_cb[10] /
//      mat_cb[23] loads.
//   3. Replaces all 25 manual QuadReadLaneAt swizzles (Layer-1/Layer-2 detail anti-tiling gradients +
//      specular AA normal derivatives) with native hardware ddx_coarse / ddy_coarse.
//   4. Defers tangent/bitangent/vertex-color input reads inside the Layer-1 / Layer-2 branches where
//      consumed (avoids holding 25 vertex input floats live across all texture fetches).
//   5. Hoists wave-uniform material descriptor handles & entity records via WaveReadLaneFirst for UR/SGPR
//      allocation and collapses redundant legacy-mul / branch chains.

#pragma dxc diagnostic ignored "-Winline-asm"

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer MatCb  : register(b128, space1) { uint4 mat_cb[31];  }; // (2, 0)
cbuffer ViewCb : register(b129, space1) { uint4 view_cb[13]; }; // (1, 5)

// Native promoted root raw SRVs (.srvs, space1; shift bits [7:0] in ud[0].x).
ByteAddressBuffer rain_buf  : register(t128, space1); // (0, 50)  552 B, shift [1:0]
ByteAddressBuffer frame_buf : register(t129, space1); // (0, 55) 1736 B, shift [3:2]
ByteAddressBuffer obj_buf   : register(t130, space1); // (1,  1)   24 B, shift [5:4]
ByteAddressBuffer cam_buf   : register(t131, space1); // (1,  3)   76 B, shift [7:6]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 7 contiguous entries = 1 root DW).
ByteAddressBuffer      tex_ids         : register(t0, space2); // (0,  86) raw, shift [31:30]
ByteAddressBuffer      palette_buf     : register(t1, space2); // (0,  51) raw, shift [29:28]
ByteAddressBuffer      mat_inst_buf    : register(t2, space2); // (0,  14) raw, shift [27:26]
ByteAddressBuffer      palette_idx_buf : register(t3, space2); // (0,  35) raw, shift [25:24]
ByteAddressBuffer      entity_buf      : register(t4, space2); // (0,  89) raw, shift [23:22]
Texture2DArray<float4> tex_noise       : register(t5, space2); // (0, 158)
Texture2D<float4>      tex_wet         : register(t6, space2); // (0,  98)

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

float overlay_delta(float a, float b)
{
    float twoA = a + a;
    float low  = mad(twoA, b, -a);
    float high = mad(-2.0f * (1.0f - a), 1.0f - b, mad(-twoA, b, 1.0f));
    return mad(high, select(0.5f > a, 0.0f, 1.0f), low);
}

float2 rotate_uv(float2 uv, uint rotBits)
{
    float2 outUV = uv;
    [branch]
    if (rotBits != 0u)
    {
        float deg   = asfloat(rotBits);
        float turns = deg * asfloat(0x3b360b60u);
        float r     = mad(asfloat(0x3b360b60u), deg, -trunc(turns));
        float ang   = (r - round(r)) * asfloat(0x40c90fdbu);
        float s, c;
        sincos(ang, s, c);
        outUV = float2(mad(c, uv.x, -(s * uv.y)),
                       mad(c, uv.y,   s * uv.x));
    }
    return outUV;
}

void eval_detail_layer(
    float2 uv, float tc9, float2 maskXY,
    uint4 cbTile, uint4 cbDet, uint3 cbLut,
    Texture2DArray<float4> tex_detail, SamplerState s66, SamplerState s75,
    out float2 outDn, out float outDetVal)
{
    const float2 detUV = rotate_uv(uv, cbDet.w);
    const float  tileU = asfloat(cbTile.z);
    const float  tileV = asfloat(cbTile.w);

    outDn     = float2(0.0f, 0.0f);
    outDetVal = 0.5f;

    [branch]
    if (!(tileU == 24.0f && tileV == 24.0f))
    {
        const float detMaskOvr  = asfloat(cbDet.x);
        const float detStrength = select(detMaskOvr < 0.0f, maskXY.x, detMaskOvr);

        float sliceRaw = asfloat(cbDet.y);
        [branch]
        if (sliceRaw < 0.0f)
        {
            const uint sel = uint(16.0f * maskXY.y) << 1u;
            const uint idx = ((cbLut.x >> sel) & 3u)
                           | (((cbLut.y >> sel) & 3u) << 2u)
                           | (((cbLut.z >> sel) & 3u) << 4u);
            sliceRaw = float(idx);
        }
        const float  slice = round(trunc(sliceRaw));
        const float2 duv   = float2((tileU * tc9) * detUV.x, (tileV * tc9) * detUV.y);

        float3 detSample;
        [branch]
        if (asfloat(cbDet.z) != 0.0f)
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

        const float detScale = asfloat(cbTile.y) * detStrength;
        outDn     = mad(detSample.xy, 2.0f, -1.0f) * detScale;
        outDetVal = mad(detSample.z - 0.5f, detStrength, 0.5f);
    }
}

float3 eval_ts_normal(float2 nrmRaw, float2 detDn, float nScale)
{
    const float2 nm   = mad(nrmRaw, 2.0f, -1.0f);
    const float  udnK = mad(-nm.x, detDn.x, mad(-nm.y, detDn.y, 2.0f));
    float2 nTS_xy = mad(nrmRaw - 0.5f, udnK, detDn);
    const float nTS_z = sqrt(max(asfloat(0x38d1b717u), mad(-nTS_xy.x, nTS_xy.x, mad(-nTS_xy.y, nTS_xy.y, 1.0f))));
    if (nScale != 1.0f)
    {
        nTS_xy *= nScale;
    }
    return float3(nTS_xy, nTS_z);
}

struct PSInput
{
    noperspective float4 pos         : SV_Position;    // reg 0:  xyzw (used: xy w)
    linear float4        col0        : COLOR0;         // reg 1:  xyzw (used: xyzw)
    linear float4        col1        : COLOR1;         // reg 2:  xyzw (used: xy)
    linear float4        col2        : COLOR2;         // reg 3:  xyzw (used: xyz)
    linear float4        uv01        : TEXCOORD0;      // reg 4:  xyzw (used: xyzw)
    linear float3        tc1_unused  : TEXCOORD1;      // reg 5:  xyz  (unused)
    linear float         tc9         : TEXCOORD9;      // reg 5:  w    (used: w)
    linear float3        view_vec    : TEXCOORD3;      // reg 6:  xyz  (used: xyz)
    linear float3        nrm_ws      : TEXCOORD4;      // reg 7:  xyz  (used: xyz)
    linear float3        tan0        : TEXCOORD5;      // reg 8:  xyz  (used: xyz)
    linear float3        bitan0      : TEXCOORD6;      // reg 9:  xyz  (used: xyz)
    linear float3        tan1        : TEXCOORD7;      // reg 10: xyz  (used: xyz)
    linear float3        bitan1      : TEXCOORD8;      // reg 11: xyz  (used: xyz)
    linear float4        prev        : TEXCOORD19;     // reg 12: xyzw (used: xy w)
    nointerpolation uint isFrontFace : SV_IsFrontFace; // reg 13: x    (unused)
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
    const uint sh130 = srv_bias(shifts, 2u);  // obj_buf
    const uint sh131 = srv_bias(shifts, 3u);  // cam_buf
    const uint sh_t0 = tsrv_bias(shifts, 0u); // tex_ids
    const uint sh_t1 = tsrv_bias(shifts, 1u); // palette_buf
    const uint sh_t2 = tsrv_bias(shifts, 2u); // mat_inst_buf
    const uint sh_t3 = tsrv_bias(shifts, 3u); // palette_idx_buf
    const uint sh_t4 = tsrv_bias(shifts, 4u); // entity_buf

    // Coalesce all 11 material texture IDs into 3x Load4 (wave-uniform).
    const uint  idsBase = min(mat, RAW_MAX_OFFSET - sh_t0 - 44u) + sh_t0;
    const uint4 ids0    = tex_ids.Load4(idsBase);        // +0 l1_alb, +4 unused, +8 l2_spec, +12 detail
    const uint4 ids4    = tex_ids.Load4(idsBase + 16u);  // +16 l2_alb, +20 l2_mask, +24 l1_nrm, +28 l1_mask
    const uint4 ids8    = tex_ids.Load4(idsBase + 32u);  // +32 ovl, +36 l1_spec, +40 l2_nrm, +44 blend_mask

    Texture2D<float4>      tex_l1_alb    = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids0.x & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_spec   = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids0.z & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2DArray<float4> tex_detail    = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids0.w & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_alb    = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.x & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_mask   = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.y & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l1_nrm    = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.z & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l1_mask   = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.w & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_ovl       = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.x & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l1_spec   = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.y & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_nrm    = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.z & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_blend_msk = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.w & TITLE_INDEX_MASK), TITLE_LIMIT)];

    SamplerState s66 = SamplerDescriptorHeap[66];
    SamplerState s67 = SamplerDescriptorHeap[67];
    SamplerState s75 = SamplerDescriptorHeap[75];

    // Wave-uniform entity & material instance records (eliminates duplicate mat_inst_buf load).
    const uint  entityId    = WaveReadLaneFirst(obj_buf.Load(20u + sh130));
    const uint  entBase     = min(entityId * 48u + 12u, RAW_MAX_OFFSET - sh_t4 - 4u) + sh_t4;
    const uint2 ent12       = entity_buf.Load2(entBase);
    const uint  matInstOff  = (ent12.x >> 16u) << 5u;
    const uint  matInstWord = mat_inst_buf.Load(matInstOff + sh_t2);
    const uint  instByte3u  = matInstWord >> 24u;
    const float instByte3   = float(instByte3u) * RCP_255;

    // Layer UVs & blend mask.
    const uint4 cb1 = mat_cb[1];
    const uint4 cb4 = mat_cb[4];
    const uint4 cb5 = mat_cb[5];
    const uint4 cb7 = mat_cb[7];
    const uint4 cb8 = mat_cb[8];
    const uint4 cb9 = mat_cb[9];

    const bool   l1UseUv0 = cb1.y == 0x3f800000u;
    const bool   l2UseUv0 = cb4.z == 0x3f800000u;
    const float2 uv1      = l1UseUv0 ? inp.uv01.xy : inp.uv01.zw;
    const float2 uv2Base  = l2UseUv0 ? inp.uv01.xy : inp.uv01.zw;
    const float2 uv2      = float2(asfloat(cb5.x) * uv2Base.x,
                                   mad(-asfloat(cb5.y), 1.0f - uv2Base.y, 1.0f));
    const float2 uvMask   = (cb7.y == 0x3f800000u) ? inp.uv01.xy : inp.uv01.zw;

    const float4 blendMskTex = tex_blend_msk.Sample(s67, uvMask);
    const float  chanZ = (cb9.y == 0x3f800000u && instByte3 < 1.0f) ? instByte3 : asfloat(cb8.z);
    float dotMask = mad(chanZ, blendMskTex.z,
                    mad(asfloat(cb8.w), blendMskTex.w,
                    mad(asfloat(cb8.x), blendMskTex.x, asfloat(cb8.y) * blendMskTex.y)));
    if (asfloat(cb7.z) != 0.0f)
    {
        dotMask = 1.0f - dotMask;
    }

    const float b0    = saturate(mad(dotMask, inp.col1.x, inp.col1.x));
    const float k9x   = asfloat(cb9.x);
    const float invK  = 1.0f / max(asfloat(0x3a83126fu), k9x * k9x);
    const float b1    = saturate(b0 / max(asfloat(0x3c23d70au), mad(1.0f - invK, b0, invK)));
    const float scaleB = ((instByte3 + asfloat(cb9.y)) < 1.0f)
        ? instByte3
        : min(asfloat(cb9.z), float(instByte3u) * asfloat(0x3c40c0c2u));
    float blendWeight = saturate(mad(b1, scaleB, asfloat(cb9.w)));

    // Single Layer-2 albedo sample (eliminates the duplicate tex_l2_alb.Sample in translated DXIL).
    const uint4  cb17 = mat_cb[17];
    const bool   skipL2AlphaMul = asfloat(cb17.y) != 0.0f;
    const float4 l2Alb = tex_l2_alb.Sample(s75, uv2);
    if (!skipL2AlphaMul)
    {
        blendWeight *= l2Alb.a;
    }

    // Layer 1.
    const uint4  cb3   = mat_cb[3];
    const uint4  cb16  = mat_cb[16];
    const float  cb16x = asfloat(cb16.x);
    const float4 l1Alb = tex_l1_alb.Sample(s75, uv1);

    const float3 viewN = inp.view_vec * rsqrt(max(dot(inp.view_vec, inp.view_vec), FLT_MIN_N));

    float  metal    = 0.0f;
    float  rough    = 0.0f;
    float3 col      = float3(0.0f, 0.0f, 0.0f);
    float  matW     = 0.0f;
    float3 N_ws     = float3(0.0f, 0.0f, 0.0f);
    uint   subId    = 0u;
    float  maskW    = 0.0f;
    float  specF0Sc = 0.0f;
    float  ao       = 0.0f;
    float  l1DetVal = 0.0f;

    [branch]
    if (l1Alb.a != 0.0f)
    {
        const float4 l1Mask   = tex_l1_mask.Sample(s67, uv1);
        const float2 l1NrmRaw = tex_l1_nrm.Sample(s75, uv1).xy;
        const float2 l1Spec   = tex_l1_spec.Sample(s67, uv1).xy;

        const float3 vCol = ((asfloat(cb3.y) - 1.0f) < asfloat(0x3dcccccdu)) ? inp.col0.rgb : inp.col2.rgb;
        const float  invW = 1.0f - l1Mask.w;
        const float  vcF  = asfloat(cb1.x) * mad(-cb16x, invW, 1.0f);
        col   = mad(vcF, mad(l1Alb.rgb, vCol, -l1Alb.rgb), l1Alb.rgb);
        matW  = saturate(saturate(invW - cb16x) + asfloat(cb3.x));
        subId = uint(asfloat(cb3.z));
        maskW = l1Mask.w;
        metal = l1Spec.x;

        float2 detDn1;
        eval_detail_layer(uv1, inp.tc9, l1Mask.xy, mat_cb[21], mat_cb[22], mat_cb[25].xyz,
                          tex_detail, s66, s75, detDn1, l1DetVal);

        const uint4  cb0    = mat_cb[0];
        const float3 nTS1   = eval_ts_normal(l1NrmRaw, detDn1, asfloat(cb0.w));
        const float3 T1     = l1UseUv0 ? inp.tan0   : inp.tan1;
        const float3 B1     = l1UseUv0 ? inp.bitan0 : inp.bitan1;
        const float3 N1_raw = mad(nTS1.z, inp.nrm_ws, mad(nTS1.x, T1, nTS1.y * B1));
        N_ws     = N1_raw * rsqrt(max(dot(N1_raw, N1_raw), FLT_MIN_N));
        specF0Sc = asfloat(cb0.z);

        const uint4 cb2  = mat_cb[2];
        const uint4 cb23 = mat_cb[23];
        const float r1_0 = saturate(mad(0.5f * saturate(mad(l1DetVal, 2.0f, -1.0f)), asfloat(cb23.z),
                                    mad(asfloat(cb23.y), saturate(mad(l1DetVal, -2.0f, 1.0f)), l1Spec.y)));
        const float f1   = saturate(1.0f - dot(N_ws, -viewN));
        const float f2   = f1 * f1;
        const float f4   = f2 * f2;
        rough = mad(f4 * f4, f2 * mad(r1_0, asfloat(cb2.w) + 1.0f, -r1_0), r1_0);

        const float cav1 = mad(asfloat(mat_cb[24].w), overlay_delta(l1Mask.z, l1DetVal),
                               l1Mask.z + asfloat(0xbefcfcfdu));
        ao = mad(asfloat(cb2.y), cav1, asfloat(cb2.z) + asfloat(0x3efcfcfdu));
    }

    // Layer 2 blend.
    const bool  l2CheckAlpha = (asfloat(cb17.z) != 0.0f) || !skipL2AlphaMul;
    const float l2Gate       = l2CheckAlpha ? l2Alb.a : l1Alb.a;

    [branch]
    if (l2Gate != 0.0f)
    {
        const float2 l2NrmRaw = tex_l2_nrm.Sample(s75, uv2).xy;
        const float4 l2Mask   = tex_l2_mask.Sample(s67, uv2);
        const float2 l2Spec   = tex_l2_spec.Sample(s67, uv2).xy;

        const uint4  cb6  = mat_cb[6];
        const float3 vCol = ((asfloat(cb6.w) - 1.0f) < asfloat(0x3dcccccdu)) ? inp.col0.rgb : inp.col2.rgb;
        const float  invW = 1.0f - l2Mask.w;
        const float  vcF  = asfloat(cb4.y) * mad(-cb16x, invW, 1.0f);
        const float3 l2ColDiff = vcF * mad(l2Alb.rgb, vCol, -l2Alb.rgb);
        const float  l2MatW    = saturate(saturate(invW - cb16x) + asfloat(cb6.z));
        const uint   l2SubId   = uint(asfloat(cb7.x));

        float2 detDn2;
        float  l2DetVal;
        eval_detail_layer(uv2, inp.tc9, l2Mask.xy, mat_cb[26], mat_cb[27], mat_cb[30].xyz,
                          tex_detail, s66, s75, detDn2, l2DetVal);

        const float3 nTS2   = eval_ts_normal(l2NrmRaw, detDn2, asfloat(cb4.x));
        const float3 T2     = l2UseUv0 ? inp.tan0   : inp.tan1;
        const float3 B2     = l2UseUv0 ? inp.bitan0 : inp.bitan1;
        const float3 N2_raw = mad(nTS2.z, inp.nrm_ws, mad(nTS2.x, T2, nTS2.y * B2));
        const float  invL2  = rsqrt(dot(N2_raw, N2_raw));
        const float3 N2_nrm = float3(legacy_mul(N2_raw.x, invL2),
                                     legacy_mul(N2_raw.y, invL2),
                                     legacy_mul(N2_raw.z, invL2));

        const float  hBlend = max(0.0f, blendWeight - inp.col1.y);
        const float3 N_mix  = mad(mad(N2_raw, invL2, -N_ws), hBlend, N_ws);
        N_ws = N_mix * rsqrt(max(dot(N_mix, N_mix), FLT_MIN_N));

        const uint4 cb28 = mat_cb[28];
        const float r2_0 = saturate(mad(0.5f * saturate(mad(l2DetVal, 2.0f, -1.0f)), asfloat(cb28.z),
                                    mad(asfloat(cb28.y), saturate(mad(l2DetVal, -2.0f, 1.0f)), l2Spec.y)));
        const float f1_2 = saturate(1.0f - dot(N2_nrm, -viewN));
        const float f2_2 = f1_2 * f1_2;
        const float f4_2 = f2_2 * f2_2;
        const float r2_diff = mad(f4_2 * f4_2, f2_2 * mad(r2_0, asfloat(cb6.y) + 1.0f, -r2_0), r2_0 - rough);
        rough = mad(r2_diff, blendWeight, rough);

        const float g1 = mad(saturate(l1DetVal), 2.0f, -1.0f) * asfloat(mat_cb[23].x);
        const float g2 = mad(saturate(l2DetVal), 2.0f, -1.0f) * asfloat(cb28.x);
        const float detAlbGain = mad(g2 - g1, blendWeight, g1 + 1.0f);
        col = mad((l2Alb.rgb - col) + l2ColDiff, blendWeight, col) * detAlbGain;

        const float cav2 = mad(asfloat(mat_cb[29].w), overlay_delta(l2Mask.z, l2DetVal),
                               l2Mask.z + asfloat(0xbefcfcfdu));
        const float ao2Diff = mad(asfloat(cb5.w), cav2, (asfloat(cb6.x) + asfloat(0x3efcfcfdu)) - ao);
        ao = mad(ao2Diff, blendWeight, ao);

        metal    = mad(l2Spec.x - metal, blendWeight, metal);
        matW     = mad(l2MatW - matW, blendWeight, matW);
        maskW    = mad(l2Mask.w - maskW, blendWeight, maskW);
        specF0Sc = mad(asfloat(cb3.w) - specF0Sc, blendWeight, specF0Sc);
        subId    = (blendWeight > 0.5f) ? l2SubId : subId;
    }

    // Overlay / decal layer with optional 3-stop palette ramp.
    const uint4  cb12  = mat_cb[12];
    const uint4  cb13  = mat_cb[13];
    const float2 uvOvl = float2(mad(asfloat(cb12.y), inp.uv01.z, asfloat(cb13.x)),
                                asfloat(cb13.y) + mad(-asfloat(cb12.z), 1.0f - inp.uv01.w, 1.0f));
    const float4 ovlTex = tex_ovl.Sample(s75, uvOvl);
    float3 ovlCol = ovlTex.rgb;

    [branch]
    if (asfloat(cb13.z) != 0.0f)
    {
        const uint palKey = ent12.y & 0xFFFFu;
        const int  palIdx = asint(palette_idx_buf.Load((palKey << 3u) + sh_t3));
        [branch]
        if (palIdx >= 0)
        {
            // Coalesce 9 scalar palette loads into 2x Load4 + 1x Load.
            const uint   pBase = min(uint(palIdx) * 36u, RAW_MAX_OFFSET - sh_t1 - 32u) + sh_t1;
            const float4 p0    = asfloat(palette_buf.Load4(pBase));
            const float4 p1    = asfloat(palette_buf.Load4(pBase + 16u));
            const float  p2    = asfloat(palette_buf.Load(pBase + 32u));
            const float3 c0    = p0.xyz;
            const float3 c1    = float3(p0.w, p1.xy);
            const float3 c2    = float3(p1.zw, p2);

            const float  luma  = mad(asfloat(0x3d93a92au), ovlTex.b,
                                 mad(asfloat(0x3e59999au), ovlTex.r, asfloat(0x3f372474u) * ovlTex.g));
            const float3 cb14  = asfloat(mat_cb[14].xyz);
            const float  t0    = saturate(max(0.0f, luma - cb14.x) / max(asfloat(0x38d1b717u), cb14.y - cb14.x));
            const float3 mid   = mad(c1 - c0, t0, c0);
            const float  t1    = saturate(max(0.0f, luma - cb14.y) / max(asfloat(0x38d1b717u), cb14.z - cb14.y));
            ovlCol = mad(c2 - mid, t1, mid);
        }
    }

    const uint4 cb10 = mat_cb[10];
    const float instByte2   = float((matInstWord >> 16u) & 255u) * RCP_255;
    const float ovlStrength = (instByte2 < 1.0f) ? instByte2 : asfloat(cb10.x);
    const float ovlMask     = ovlTex.a * inp.col0.w;
    const float ovlAlpha    = (asfloat(cb10.y) != 0.0f)
        ? saturate(asfloat(cb10.z) * ((ovlMask - 1.0f) + ovlStrength))
        : (ovlStrength * ovlMask);

    [branch]
    if (ovlAlpha != 0.0f)
    {
        const uint4 cb11 = mat_cb[11];
        const float colW = asfloat(cb11.x) * ovlAlpha;
        float3 ovlTarget = ovlCol;
        [branch]
        if (asfloat(cb10.w) != 0.0f)
        {
            const float  baseLuma = mad(asfloat(0x3d93a92au), col.b,
                                    mad(asfloat(0x3e59999au), col.r, asfloat(0x3f372474u) * col.g));
            const float3 desat    = mad(baseLuma - col, colW, col);
            ovlTarget = select(ovlCol < 0.5f,
                               ovlCol * (desat + desat),
                               mad(-2.0f * (1.0f - ovlCol), 1.0f - desat, 1.0f));
        }
        col   = mad(ovlTarget - col, colW, col);
        rough = saturate(mad(asfloat(cb11.y), ovlAlpha, rough));
        metal = saturate(mad(-asfloat(cb12.x), ovlAlpha, metal));
        matW *= mad(-asfloat(cb11.z), ovlAlpha, 1.0f);
        maskW *= (1.0f - ovlAlpha);
    }

    // Specular anti-aliasing from coarse normal derivatives (draw-uniform branch).
    const float specAAScale = asfloat(cb16.w);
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

    // Distance-based ambient occlusion / cavity encoding.
    const float4 fr304    = asfloat(frame_buf.Load4(304u + sh129)); // 304, 308, 312, 316
    const float2 fr320    = asfloat(frame_buf.Load2(320u + sh129)); // 320, 324
    const float  tDist    = saturate(legacy_mul(inp.pos.w - fr304.z, rcp_gcn(fr304.w - fr304.z)));
    const float  biasBase = 1.0f - sqrt(abs(fr320.x));
    const float  biasK    = select(fr320.x > 0.0f, 1.0f / biasBase, biasBase);
    const float  dBias    = (fr320.y - tDist) * biasK;
    const float  gainLo   = legacy_mul(fr320.y * tDist, 1.0f / (dBias + tDist));
    const float  gainHi   = mad((1.0f - fr320.y) * (tDist - 1.0f), 1.0f / ((asfloat(0x3f800008u) - tDist) - dBias), 1.0f);
    const float  gainCurve = saturate(select(fr320.y > tDist, gainLo, gainHi));

    const float aoVal      = ao + asfloat(0xbefcfcfdu);
    const float aoScaled   = mad(fr304.y - fr304.x, gainCurve, fr304.x) * aoVal;
    const float viewDotN   = dot(-inp.nrm_ws, viewN);
    const float aoDenom    = (asfloat(0x40384a12u) * max(asfloat(0x3e31ceafu), viewDotN)) * fr304.y;
    const float aoNorm     = legacy_mul(aoScaled, 1.0f / aoDenom);
    const float aoSignedSq = asfloat((asuint(aoNorm) & SIGN_BIT) | (asuint(sqrt(abs(aoNorm))) & 0x7fffffffu));
    const float aoEnc      = saturate(mad(aoSignedSq, 0.5f, 0.5f));

    // Wetness accumulation.
    const uint4  rain536    = rain_buf.Load4(536u + sh128); // +536 wetUvScale, +548 wetLo/Hi
    const float  wetUvScale = asfloat(rain536.x);
    const float  wetLo      = f16tof32(rain536.w);
    const float  wetHi      = f16tof32(rain536.w >> 16u);
    const float2 wetUV      = mad(wetUvScale, inp.view_vec.xy - asfloat(view_cb[12].xy), 0.5f);
    const float  wetSample  = tex_wet.SampleLevel(s66, wetUV, 0.0f).x;

    const float  rainMinZ   = asfloat(rain_buf.Load(232u + sh128));
    const float  wetFloor   = asfloat(rain_buf.Load(352u + sh128));
    const float  rainBias   = asfloat(0x3f010101u) - f16tof32(rain_buf.Load(504u + sh128) >> 16u);
    const uint4  obj0       = obj_buf.Load4(sh130); // +0 rainOcc, +12 objWet/mode
    const float  rainVis    = 1.0f - asfloat(obj0.x);
    const float  upMask     = saturate(asfloat(0x3fc4ec4fu) * (inp.nrm_ws.z - rainMinZ));
    const float  rainWet    = ((med3(wetSample, wetLo, wetHi) * rainVis) * upMask) * rainBias;

    const float objWet     = float(obj0.w & 255u) * RCP_255;
    const bool  objWetMode = ((obj0.w >> 11u) & 1u) != 0u;
    const float wetRaw     = max(rainWet, objWetMode ? 0.0f : (objWet * rainBias));
    const float dryFloor   = max(wetFloor, objWetMode ? objWet : 0.0f);
    const float wetClampedOut = clamp(mad(-saturate(mad(-10.0f, wetRaw, 1.0f)), dryFloor, wetRaw), -1.0f, 1.0f);

    // IGN dither (frameIdx + 19).
    const uint  frameIdx = frame_buf.Load(1520u + sh129);
    const float fseed    = float((frameIdx + 19u) & 63u);
    const float ny0      = mad(asfloat(0x40b2d2d8u), fseed, inp.pos.y);
    const float nx0      = mad(asfloat(0x40b2d2d8u), fseed, inp.pos.x);
    const float ign      = sat_frac(asfloat(0x4253ee82u)
        * sat_frac(mad(asfloat(0x3d897143u), nx0, asfloat(0x3bbf4590u) * ny0)));
    const float dither8  = mad(ign, asfloat(0x3c008081u), asfloat(0xbb808081u));

    // Quad-uniform material flag election.
    const uint matSubId = (maskW > 0.5f) ? subId : 0u;
    float qWeight = matW + QuadReadAcrossX(matW);
    qWeight += QuadReadAcrossY(qWeight);
    uint qId = matSubId + QuadReadAcrossX(matSubId);
    qId += QuadReadAcrossY(qId);
    const bool quadHasWeight = qWeight > 0.0f;

    uint  matFlags;
    float rt2w_val;
    if (qId != 0u)
    {
        const uint q4 = uint(15.0f * saturate(mad(asfloat(0x3e088889u), ign, matW + asfloat(0xbd888889u))));
        const uint packed = ((q4 << 4u) | matSubId) & 255u;
        matFlags = quadHasWeight ? 27u : 26u;
        rt2w_val = quadHasWeight ? (float(packed) * RCP_255) : (float(matSubId) * RCP_255);
    }
    else
    {
        matFlags = quadHasWeight ? 5u : 0u;
        rt2w_val = quadHasWeight ? matW : 0.0f;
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
    const float  dielF0 = saturate(mad(asfloat(0x3d23d70au), specF0Sc, asfloat(0x3d23d70au)));
    const float2 fr1728 = asfloat(frame_buf.Load2(1728u + sh129));
    const float  maxAlb = max(max(col.r, col.g), col.b);
    const float  f0T    = saturate(legacy_mul(maxAlb - fr1728.x, rcp_gcn(fr1728.y - fr1728.x)));
    const float  oneMinusMetal = saturate(1.0f - metal);
    const float3 f0Base = mad(-f0T, dielF0, col);
    const float  f0One  = mad(-f0T, dielF0, 1.0f);
    const float3 specF0 = sqrt(1.0f - sqrt(mad(metal, -f0Base, f0One)));

    // Screen-space motion vector.
    const float2 jit = asfloat(cam_buf.Load2(68u + sh131));
    precise float invPrevW = 1.0f / inp.prev.w;
    precise float pvx = is_zero_bits(inp.prev.x) ? 0.0f : inp.prev.x * invPrevW;
    precise float pvy = is_zero_bits(inp.prev.y) ? 0.0f : inp.prev.y * invPrevW;

    PSOutput o;
    o.rt0 = float4(col * oneMinusMetal, float(matFlags) * RCP_255);
    o.rt1 = float4(1.0f - roughFinal, nrmEnc);
    o.rt2 = float4(specF0, (matFlags != 0u) ? rt2w_val : 0.5f);
    o.rt3 = float4(saturate(aoEnc + dither8),
                   saturate(wetClampedOut + dither8),
                   float(entityId & 255u) * RCP_255,
                   float((entityId >> 8u) & 255u) * RCP_255);
    o.rt4 = float2((pvx - inp.pos.x) + jit.x * 0.5f,
                   (pvy - inp.pos.y) + jit.y * 0.5f);
    return o;
}
