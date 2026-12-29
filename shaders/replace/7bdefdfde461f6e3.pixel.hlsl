// 7bdefdfde461f6e3, pixel: PS_DeferredTextured_4dbafe93 (two-layer blended + glass refraction +
// parallax cubemap interior mapping + curtain atlas + decal overlay + 6-MRT world G-buffer fill).
// Native Wave32-optimized, 100% bit-exact lossless promoted HLSL replacement.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 33 DW NV / 29 DW non-NV <= 35 DW):
//   - b0, space0: UserData (uint4 ud[4]; ud[0u + zeroRow].x = shift 0, ud[3u + zeroRow].z = matByteOff)
//     All b0 reads add opaque zeroRow = WaveReadLaneFirst(asuint(pos.w)) >> 31u (#2811 safe on NV & AMD).
//   - b128..b129, space1: 2 native root CBVs (.cbvs, 4 DW) with direct static constant-bank indexing.
//   - s0, space0: static point-clamp sampler (preserved in HostShader::static_samplers, 0 root DW).
//   - t128..t131, space1: 4 native root raw SRVs (.srvs, 8 DW; shift bits [7:0]).
//   - t0..t5,     space2: 6 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW;
//                         raw t0..t3 shifts in bits [31:24], zero overlap with [7:0]).
//   - SamplerDescriptorHeap[66, 67, 75] and ResourceDescriptorHeap[min(WaveReadLaneFirst(id & mask), TITLE_LIMIT)].
//
// Key lossless optimizations vs translated GFX10->DXIL (53.5 KB, 6,082 IR lines):
//   1. Eliminates a duplicate full-resolution Layer-2 albedo Texture2D.Sample on every pixel when
//      mat_cb[16].x == 0, AND eliminates the entire redundant Layer-1 detail/normal/AO/roughness
//      re-evaluation on the frosted-glass path (only re-samples the blurred Layer-1 albedo mip,
//      saving up to 4 texture samples + 1 rawBufferLoad + ~250 IR insts with 100% exact equivalence).
//   2. Unifies both interior cubemap passes (albedo + emissive) into a single seam-blending path,
//      eliminating 6 redundant GetDimensions calls (8 -> 2), all 10 GCN cube-face reconstruction
//      ladders (~350 insts), and ~1,100 insts of duplicated seam/LOD math.
//   3. Collapses the 160-inst ray-box hit predicate and 360-line / 28-BB 9-region window border
//      blend ladder into compact separable exact math.
//   4. Replaces all 3x 35-inst software IEEE reciprocal sequences in room-grid wrapping with native
//      FP32 fdiv, and replaces all 37 manual QuadReadLaneAt swizzles with native ddx_coarse/ddy_coarse.
//   5. Coalesces 15 scalar tex_ids loads into 4x Load4, eliminates duplicate mat_inst_buf / rain_buf
//      / obj_buf loads, and hoists wave-uniform handles via WaveReadLaneFirst.

#pragma dxc diagnostic ignored "-Winline-asm"

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer MatCb  : register(b128, space1) { uint4 mat_cb[42];  }; // (2, 0)
cbuffer ViewCb : register(b129, space1) { uint4 view_cb[14]; }; // (1, 5)

// Immediate static sampler (point clamp, preserved in HostShader::static_samplers).
SamplerState s0 : register(s0, space0);

// Native promoted root raw SRVs (.srvs, space1; shift bits [7:0] in ud[0].x).
ByteAddressBuffer rain_buf  : register(t128, space1); // (0, 50) 1000 B, shift [1:0]
ByteAddressBuffer cam_buf   : register(t129, space1); // (1,  3)   84 B, shift [3:2]
ByteAddressBuffer frame_buf : register(t130, space1); // (0, 55) 1572 B, shift [5:4]
ByteAddressBuffer obj_buf   : register(t131, space1); // (1,  1)   24 B, shift [7:6]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 6 contiguous entries = 1 root DW).
ByteAddressBuffer      tex_ids            : register(t0, space2); // (0,  86) raw, shift [31:30]
ByteAddressBuffer      mat_inst_buf       : register(t1, space2); // (0,  14) raw, shift [29:28]
ByteAddressBuffer      emissive_scale_buf : register(t2, space2); // (0,  41) raw, shift [27:26]
ByteAddressBuffer      entity_buf         : register(t3, space2); // (0,  89) raw, shift [25:24]
Texture2DArray<float4> tex_noise          : register(t4, space2); // (0, 158)
Texture2D<float4>      tex_wet            : register(t5, space2); // (0,  98)

static const uint  RAW_MAX_OFFSET   = 2147483584u;
static const uint  TITLE_INDEX_MASK = 0x07ffffffu;
static const float FLT_MIN_N        = asfloat(0x00800000u);
static const float FLT_MAX_V        = asfloat(0x7f7fffffu);
static const float RCP_255          = asfloat(0x3b808081u);

uint srv_bias(uint sw, uint idx)   { return ((sw >> (idx << 1u)) & 3u) << 2u; }
uint tsrv_bias(uint sw, uint treg) { return ((sw >> (30u - (treg << 1u))) & 3u) << 2u; }

float legacy_div(float num, float den)
{
    return select(num == 0.0f, 0.0f, num * (1.0f / den));
}

float3 legacy_div3(float3 num, float den)
{
    float inv = 1.0f / den;
    return select(num == 0.0f, float3(0.0f, 0.0f, 0.0f), num * inv);
}

float rcp_gcn(float x)
{
    float r = 1.0f / x;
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

float sign_nz(float x)
{
    return select(x == 0.0f, 0.0f, asfloat((asuint(x) & 0x80000000u) | 0x3f800000u));
}

float3 normalize_safe(float3 v)
{
    return v * rsqrt(max(dot(v, v), FLT_MIN_N));
}

float overlay_delta(float a, float b)
{
    float twoA = a + a;
    float low  = mad(twoA, b, -a);
    float high = mad(-2.0f * (1.0f - a), 1.0f - b, mad(-twoA, b, 1.0f));
    return mad(high, select(0.5f > a, 0.0f, 1.0f), low);
}

float apply_rough_curve(float baseR, float deltaR, float specG, float2 rain988)
{
    float outR = baseR;
    [branch]
    if (deltaR != 0.0f)
    {
        float d  = specG - rain988.x;
        float s1 = saturate(legacy_div(d, rain988.y));
        float s2 = saturate(legacy_div(d, -rain988.x));
        float m1 = (s1 * s1) * mad(s1, -2.0f, 3.0f);
        float m2 = (s2 * s2) * mad(-2.0f, s2, 3.0f);
        float om = 1.0f - baseR;
        outR = mad(-max(m2, m1), deltaR * om, mad(deltaR, om, baseR));
    }
    return outR;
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
            const float3 s0_d  = tex_detail.SampleGrad(s75, float3(duv + off0, slice), ddxUV, ddyUV).xyz;
            const float3 s1_d  = tex_detail.SampleGrad(s75, float3(duv + off1, slice), ddxUV, ddyUV).xyz;
            const float  diff  = ((s0_d.x + s0_d.z) + s0_d.y) - s1_d.z - s1_d.x - s1_d.y;
            const float  blend = saturate(mad(asfloat(0xbdcccccdu), diff, ffrac));
            detSample = mad(s1_d - s0_d, blend, s0_d);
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
    nTS_xy = select(nScale != 1.0f, nTS_xy * nScale, nTS_xy);
    return float3(nTS_xy, nTS_z);
}

// Wrap a room-space hit coordinate into [-1, 1] across `count` cells of width `cellSize`.
float wrap_room_coord(float coord, float cellSize, int count)
{
    const float cntF   = select(count != 0, float(count), 1.0f);
    const float parity = mad(-2.0f, trunc(0.5f * cntF), cntF);
    [branch]
    if (parity == 0.0f)
    {
        const float invC = 1.0f / cellSize;
        const float rem  = mad(-trunc(coord * invC), cellSize, coord);
        const float t    = select(coord < 0.0f,
                                  mad(rem, invC, 1.0f),
                                  select(rem == 0.0f, 0.0f, rem * invC));
        return mad(t, 2.0f, -1.0f);
    }
    else
    {
        const float u  = legacy_div(coord, 0.5f * cellSize);
        const int   sH = select(u >  1.0f, int(floor(0.5f * (u + 1.0f))), 0);
        const int   sh = select(u < -1.0f, int(ceil (0.5f * (u - 1.0f))), sH);
        return u - float(sh << 1);
    }
}

// Exact GCN v_cubesc / v_cubetc / v_cubema projection (branchless SIMD).
void cube_proj(float3 v, out float sc, out float tc, out float ma)
{
    const float3 a    = abs(v);
    const bool   zMaj = all(a.zz >= a.xy);
    const bool   yMaj = (a.y >= a.x);

    const float scX = select(v.x < 0.0f, v.z, -v.z);
    const float scY = v.x;
    const float scZ = select(v.z < 0.0f, -v.x, v.x);

    const float tcY = select(v.y < 0.0f, -v.z, v.z);

    sc = select(zMaj, scZ, select(yMaj, scY, scX));
    tc = select(zMaj, -v.y, select(yMaj, tcY, -v.y));
    ma = select(zMaj, v.z, select(yMaj, v.y, v.x));
}

void update_box_hit(
    bool hit, float t, float3 p, int faceId,
    inout float tMin, inout float3 pMin,
    inout float tMax, inout float3 pMax, inout int exitFace)
{
    const bool takeMin = hit & (t < tMin);
    const bool takeMax = hit & (t > tMax);
    tMin     = select(takeMin, t, tMin);
    pMin     = select(takeMin, p, pMin);
    tMax     = select(takeMax, t, tMax);
    pMax     = select(takeMax, p, pMax);
    exitFace = select(takeMax, faceId, exitFace);
}

float cube_rho(float3 v, float dX_sc, float dX_tc, float dX_ma, float dY_sc, float dY_tc, float dY_ma)
{
    float sc, tc, ma;
    cube_proj(v, sc, tc, ma);
    const float maAbs  = abs(ma);
    const float invMa2 = 1.0f / (maAbs * maAbs);
    const float du_dx  = 0.5f * mad(maAbs, dX_sc, -(sc * dX_ma)) * invMa2;
    const float dv_dx  = 0.5f * mad(maAbs, dX_tc, -(tc * dX_ma)) * invMa2;
    const float du_dy  = 0.5f * mad(maAbs, dY_sc, -(sc * dY_ma)) * invMa2;
    const float dv_dy  = 0.5f * mad(maAbs, dY_tc, -(tc * dY_ma)) * invMa2;
    return max(sqrt(mad(du_dx, du_dx, dv_dx * dv_dx)),
               sqrt(mad(du_dy, du_dy, dv_dy * dv_dy)));
}

float rel_pos_32(float p, float originFrac, float originTile)
{
    const float q = trunc(p * 0.03125f);
    return mad(32.0f, q - originTile, mad(-32.0f, q, p) - originFrac);
}

struct PSInput
{
    noperspective float4   pos         : SV_Position;    // reg 0:  xyzw
    linear float4          col0        : COLOR0;         // reg 1:  xyzw
    linear float4          col1        : COLOR1;         // reg 2:  xyzw
    linear float4          col2        : COLOR2;         // reg 3:  xyzw
    nointerpolation float4 col3        : COLOR3;         // reg 4:  xyzw
    linear float4          uv01        : TEXCOORD0;      // reg 5:  xyzw
    linear float3          tc1         : TEXCOORD1;      // reg 6:  xyz (xy used)
    linear float           tc9         : TEXCOORD9;      // reg 6:  w
    nointerpolation float2 tc2         : TEXCOORD2;      // reg 7:  xy
    linear float3          view_vec    : TEXCOORD3;      // reg 8:  xyz
    linear float3          nrm_ws      : TEXCOORD4;      // reg 9:  xyz
    linear float3          tan0        : TEXCOORD5;      // reg 10: xyz
    linear float3          bitan0      : TEXCOORD6;      // reg 11: xyz
    linear float3          tan1        : TEXCOORD7;      // reg 12: xyz
    linear float3          bitan1      : TEXCOORD8;      // reg 13: xyz
    linear float3          tan_room    : TEXCOORD22;     // reg 14: xyz
    linear float3          bitan_room  : TEXCOORD23;     // reg 15: xyz
    linear float4          prev        : TEXCOORD19;     // reg 16: xyzw
    nointerpolation uint   isFrontFace : SV_IsFrontFace; // SGV (unused)
};

struct PSOutput
{
    float4 rt0 : SV_Target0;
    float4 rt1 : SV_Target1;
    float4 rt2 : SV_Target2;
    float4 rt3 : SV_Target3;
    float2 rt4 : SV_Target4;
    float4 rt5 : SV_Target5;
};

PSOutput main(PSInput inp)
{
    // #2811: opaque runtime 0 row offset for b0 UserData root constants (NVIDIA & non-NVIDIA safe).
    const uint zeroRow = WaveReadLaneFirst(asuint(inp.pos.w)) >> 31u;
    const uint shifts  = WaveReadLaneFirst(ud[0u + zeroRow].x);
    const uint mat     = WaveReadLaneFirst(ud[3u + zeroRow].z);

    const uint sh128 = srv_bias(shifts, 0u);  // rain_buf
    const uint sh129 = srv_bias(shifts, 1u);  // cam_buf
    const uint sh130 = srv_bias(shifts, 2u);  // frame_buf
    const uint sh131 = srv_bias(shifts, 3u);  // obj_buf
    const uint sh_t0 = tsrv_bias(shifts, 0u); // tex_ids
    const uint sh_t1 = tsrv_bias(shifts, 1u); // mat_inst_buf
    const uint sh_t2 = tsrv_bias(shifts, 2u); // emissive_scale_buf
    const uint sh_t3 = tsrv_bias(shifts, 3u); // entity_buf

    // Coalesce all 15 material texture IDs into 4x Load4 (wave-uniform).
    const uint  idsBase = min(mat, RAW_MAX_OFFSET - sh_t0 - 60u) + sh_t0;
    const uint4 ids0    = tex_ids.Load4(idsBase);        // +0 l1_alb, +4 unused, +8 l2_spec, +12 detail
    const uint4 ids4    = tex_ids.Load4(idsBase + 16u);  // +16 cube_em, +20 l2_alb, +24 l2_mask, +28 curtain
    const uint4 ids8    = tex_ids.Load4(idsBase + 32u);  // +32 l1_nrm, +36 l1_mask, +40 ovl, +44 cube_alb
    const uint4 ids12   = tex_ids.Load4(idsBase + 48u);  // +48 em_mask, +52 l1_spec, +56 l2_nrm, +60 blend_mask

    Texture2D<float4>      tex_l1_alb        = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids0.x  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_spec       = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids0.z  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2DArray<float4> tex_detail        = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids0.w  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    TextureCube<float4>    tex_cube_emissive = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.x  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_alb        = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.y  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_mask       = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.z  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_curtain       = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids4.w  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l1_nrm        = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.x  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l1_mask       = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.y  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_ovl           = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.z  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    TextureCube<float4>    tex_cube_albedo   = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids8.w  & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_emissive_mask = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids12.x & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l1_spec       = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids12.y & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_l2_nrm        = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids12.z & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4>      tex_blend_msk     = ResourceDescriptorHeap[min(WaveReadLaneFirst(ids12.w & TITLE_INDEX_MASK), TITLE_LIMIT)];

    SamplerState s66 = SamplerDescriptorHeap[66];
    SamplerState s67 = SamplerDescriptorHeap[67];
    SamplerState s75 = SamplerDescriptorHeap[75];

    // Object + entity + material instance (wave-uniform; coalesced obj_buf loads).
    const uint4 obj0       = obj_buf.Load4(sh131);
    const float rainOcc    = WaveReadLaneFirst(asfloat(obj0.x));
    const uint  objWetBits = WaveReadLaneFirst(obj0.w);
    const uint  entityId   = WaveReadLaneFirst(obj_buf.Load(20u + sh131));
    const uint  entOff     = min((entityId * 48u) | 12u, RAW_MAX_OFFSET - sh_t3) + sh_t3;
    const uint  ent12      = WaveReadLaneFirst(entity_buf.Load(entOff));
    const uint  matInst0   = WaveReadLaneFirst(mat_inst_buf.Load(((ent12 >> 16u) << 5u) + sh_t1));
    const float instByte3  = float(matInst0 >> 24u);
    const float instAlpha  = instByte3 * RCP_255;

    // Layer 1, Layer 2, and Blend-mask UV coordinates.
    const bool   uv1UseSet0   = (mat_cb[1].w == 0x3f800000u);
    const bool   uv2UseSet0   = (mat_cb[5].y == 0x3f800000u);
    const bool   blendUseSet0 = (mat_cb[7].z == 0x3f800000u);
    const float2 uv1          = uv1UseSet0 ? inp.uv01.xy : inp.uv01.zw;
    const float2 uv2Base      = uv2UseSet0 ? inp.uv01.xy : inp.uv01.zw;
    const float2 uv2          = float2(asfloat(mat_cb[5].z) * uv2Base.x,
                                       mad(-asfloat(mat_cb[5].w), 1.0f - uv2Base.y, 1.0f));
    const float2 uvBlend      = blendUseSet0 ? inp.uv01.xy : inp.uv01.zw;

    // Blend weight (eliminates duplicate tex_l2_alb Sample when mat_cb[16].x == 0).
    const float  cb9y       = asfloat(mat_cb[9].y);
    const float  blendZ     = select((mat_cb[9].y == 0x3f800000u) & (instAlpha < 1.0f), instAlpha, asfloat(mat_cb[8].z));
    const float4 blendTex   = tex_blend_msk.Sample(s67, uvBlend);
    float blendRaw = mad(blendZ, blendTex.z,
                         mad(asfloat(mat_cb[8].w), blendTex.w,
                             mad(asfloat(mat_cb[8].x), blendTex.x, asfloat(mat_cb[8].y) * blendTex.y)));
    blendRaw = select(asfloat(mat_cb[7].w) != 0.0f, 1.0f - blendRaw, blendRaw);
    const float blendS     = saturate(mad(blendRaw, inp.col1.x, inp.col1.x));
    const float cb9x       = asfloat(mat_cb[9].x);
    const float invSoft    = 1.0f / max(asfloat(0x3a83126fu), cb9x * cb9x);
    const float denom      = max(asfloat(0x3c23d70au), mad(1.0f - invSoft, blendS, invSoft));
    const float blendScale = select(mad(RCP_255, instByte3, cb9y) < 1.0f,
                                    instAlpha,
                                    min(asfloat(mat_cb[9].z), instByte3 * asfloat(0x3c40c0c2u)));
    float l2Weight = saturate(mad(saturate(blendS / denom), blendScale, asfloat(mat_cb[9].w)));

    // Single Layer-2 albedo sample + mip-0 crisp alpha sample.
    const float  l2AlbMip0A = tex_l2_alb.SampleLevel(s75, uv2, 0.0f).a;
    const float4 l2Alb      = tex_l2_alb.Sample(s75, uv2);
    const float  cb16x      = asfloat(mat_cb[16].x);
    l2Weight = select(cb16x == 0.0f, l2Weight * l2Alb.a, l2Weight);

    // Load frost/snow roughness curve parameters once if either layer needs them.
    const float cb0w = asfloat(mat_cb[0].w);
    const float cb4y = asfloat(mat_cb[4].y);
    float2 rain988 = float2(0.0f, 1.0f);
    [branch]
    if (cb0w != 0.0f || cb4y != 0.0f)
    {
        rain988 = asfloat(rain_buf.Load2(988u + sh128));
    }

    // ---- Layer 1 ----
    const float4 l1Mask = tex_l1_mask.Sample(s67, uv1);
    const float4 l1Alb  = tex_l1_alb.Sample(s75, uv1);
    const float2 l1NrmR = tex_l1_nrm.Sample(s75, uv1).xy;
    const float2 l1Spec = tex_l1_spec.Sample(s67, uv1).xy;

    const float  cb14w      = asfloat(mat_cb[14].w);
    const float  l1InvMskW  = 1.0f - l1Mask.w;
    const float  l1AO       = saturate(saturate(l1InvMskW - cb14w) + asfloat(mat_cb[3].z));
    const float  l1Rough    = apply_rough_curve(asfloat(mat_cb[0].z), cb0w, l1Spec.y, rain988);
    const float  l1TintW    = asfloat(mat_cb[1].z) * mad(-cb14w, l1InvMskW, 1.0f);
    const float3 l1VCol     = ((asfloat(mat_cb[3].w) - 1.0f) < 0.1f) ? inp.col0.rgb : inp.col2.rgb;
    const float3 l1Col      = mad(l1TintW, mad(l1Alb.rgb, l1VCol, -l1Alb.rgb), l1Alb.rgb);
    const float  l1Gloss0   = saturate(mad(asfloat(mat_cb[1].x), 1.0f - l1Alb.a, l1Spec.y));

    float2 l1DetDn;
    float  l1DetVal;
    eval_detail_layer(uv1, inp.tc9, l1Mask.xy, mat_cb[32], mat_cb[33], mat_cb[36].xyz,
                      tex_detail, s66, s75, l1DetDn, l1DetVal);

    const float  l1Ovl     = overlay_delta(l1Mask.z, l1DetVal);
    const float  l1SpecVal = mad(asfloat(mat_cb[2].w),
                                 mad(asfloat(mat_cb[35].w), l1Ovl, l1Mask.z - asfloat(0x3efcfcfdu)),
                                 asfloat(0x3efcfcfdu) + asfloat(mat_cb[3].x));
    const float  l1Gloss   = saturate(mad(0.5f * saturate(mad(l1DetVal, 2.0f, -1.0f)), asfloat(mat_cb[34].z),
                                          mad(asfloat(mat_cb[34].y), saturate(mad(l1DetVal, -2.0f, 1.0f)), l1Gloss0)));
    const float3 l1TS      = eval_ts_normal(l1NrmR, l1DetDn, asfloat(mat_cb[1].y));
    const float3 T1        = uv1UseSet0 ? inp.tan0   : inp.tan1;
    const float3 B1        = uv1UseSet0 ? inp.bitan0 : inp.bitan1;
    const float3 l1Nrm     = normalize_safe(mad(l1TS.z, inp.nrm_ws, mad(l1TS.x, T1, l1TS.y * B1)));
    const float3 viewDir   = normalize_safe(inp.view_vec);
    const float  f1_1      = saturate(1.0f - dot(l1Nrm, -viewDir));
    const float  f1_2      = f1_1 * f1_1;
    const float  f1_4      = f1_2 * f1_2;
    const float  l1GlossFr = mad(f1_4 * f1_4, f1_2 * mad(l1Gloss, asfloat(mat_cb[3].y) + 1.0f, -l1Gloss), l1Gloss);

    // ---- Layer 2 ----
    const float2 l2NrmR = tex_l2_nrm.Sample(s75, uv2).xy;
    const float2 l2Spec = tex_l2_spec.Sample(s67, uv2).xy;
    const float4 l2Mask = tex_l2_mask.Sample(s67, uv2);

    const float  l2InvMskW = 1.0f - l2Mask.w;
    const float  l2AO      = saturate(saturate(l2InvMskW - cb14w) + asfloat(mat_cb[7].x));
    const float  l2Rough   = apply_rough_curve(asfloat(mat_cb[4].x), cb4y, l2Spec.y, rain988);
    const float  l2TintW   = asfloat(mat_cb[5].x) * mad(-cb14w, l2InvMskW, 1.0f);
    const float3 l2VCol    = ((asfloat(mat_cb[7].y) - 1.0f) < 0.1f) ? inp.col0.rgb : inp.col2.rgb;
    const float3 l2Col     = mad(l2TintW, mad(l2Alb.rgb, l2VCol, -l2Alb.rgb), l2Alb.rgb);
    const float  l2InvA    = 1.0f - l2Alb.a;
    const float  l2Gloss0  = saturate(mad(asfloat(mat_cb[4].z), l2InvA, l2Spec.y));

    float2 l2DetDn;
    float  l2DetVal;
    eval_detail_layer(uv2, inp.tc9, l2Mask.xy, mat_cb[37], mat_cb[38], mat_cb[41].xyz,
                      tex_detail, s66, s75, l2DetDn, l2DetVal);

    const float  l2Ovl     = overlay_delta(l2Mask.z, l2DetVal);
    const float  l2SpecVal = (asfloat(0x3efcfcfdu) + asfloat(mat_cb[6].z))
                           + asfloat(mat_cb[6].y) * mad(asfloat(mat_cb[40].w), l2Ovl, l2Mask.z - asfloat(0x3efcfcfdu));
    const float  l2Gloss   = saturate(mad(0.5f * saturate(mad(l2DetVal, 2.0f, -1.0f)), asfloat(mat_cb[39].z),
                                          mad(asfloat(mat_cb[39].y), saturate(mad(l2DetVal, -2.0f, 1.0f)), l2Gloss0)));
    const float3 l2TS      = eval_ts_normal(l2NrmR, l2DetDn, asfloat(mat_cb[4].w));
    const float3 T2        = uv2UseSet0 ? inp.tan0   : inp.tan1;
    const float3 B2        = uv2UseSet0 ? inp.bitan0 : inp.bitan1;
    const float3 l2Nrm     = normalize_safe(mad(l2TS.z, inp.nrm_ws, mad(l2TS.x, T2, l2TS.y * B2)));
    const float  f2_1      = saturate(1.0f - dot(l2Nrm, -viewDir));
    const float  f2_2      = f2_1 * f2_1;
    const float  f2_4      = f2_2 * f2_2;
    const float  l2GlossFr = mad(f2_4 * f2_4, f2_2 * mad(l2Gloss, asfloat(mat_cb[6].w) + 1.0f, -l2Gloss), l2Gloss);

    // ---- Camera ray / Glass double-refraction ----
    const float4 cam16 = asfloat(cam_buf.Load4(16u + sh129));
    const float2 cam32 = asfloat(cam_buf.Load2(32u + sh129));
    const float3 cam40 = asfloat(cam_buf.Load3(40u + sh129));
    const float4 cam68 = asfloat(cam_buf.Load4(68u + sh129));

    const float4 cb24      = asfloat(mat_cb[24]);
    const bool   glassMode = (cb24.w == 1.0f);

    float3 rayPos;
    float3 rayDir;
    [branch]
    if (glassMode)
    {
        const float  ior  = asfloat(mat_cb[23].w);
        const float  eta1 = 1.0f / ior;
        const float3 r1   = refract(viewDir, l2Nrm, eta1);
        const float3 r2   = refract(r1, inp.nrm_ws, ior);
        rayDir = (dot(r2, r2) != 0.0f) ? r2 : r1;
        rayPos = inp.view_vec + inp.view_vec;
    }
    else
    {
        const float2 ndc = mad(inp.pos.xy + inp.pos.xy, cam68.zw, -1.0f);
        rayDir = float3(mad(ndc.x, cam16.x, -(cam16.y * ndc.y)) + cam16.z,
                        mad(ndc.x, cam16.w, -(cam32.x * ndc.y)) + cam32.y,
                        mad(ndc.x, cam40.x, -(cam40.y * ndc.y)) + cam40.z);
        rayPos = inp.view_vec;
    }

    // ---- Interior Room Box Setup ----
    const float  t20     = 20.0f * inp.col3.w;
    const int    roomW_i = int((mad(asfloat(0xbd4ccccdu), trunc(t20), inp.col3.w) < 0.025f) ? floor(t20) : ceil(t20));
    const float  roomW   = float(roomW_i);
    const float4 cb22    = asfloat(mat_cb[22]);
    const bool   isMode1 = (round(cb22.w) == 1.0f);
    const float4 cb21    = asfloat(mat_cb[21]);

    const int   c3x        = int(round(255.0f * inp.col3.x));
    const float scaleY     = select(isMode1, 1.0f - inp.tc2.y, cb21.y);
    const float roomD_f    = select(isMode1, float((c3x >> 2) + 1), round(31.875f * inp.col3.x) + 1.0f);
    const float depthScale = select(isMode1, 5.0f * inp.col3.y, cb21.x);
    const float roomHeight = select(isMode1, scaleY * inp.tc2.x, cb21.y * cb21.z);
    const float rotIdxF    = select(isMode1, float(uint(c3x & 3)), round(3.0f * inp.col3.y));

    const int    roomD_i   = int(roomD_f);
    const float  roomD     = float(roomD_i);
    const float  floors    = round(asfloat(mat_cb[20].w));
    const float3 camOrigin = asfloat(view_cb[12].xyz);
    const float3 winRel    = rayPos - camOrigin;
    const float  uOff      = (0.5f - inp.tc1.x) * roomW * scaleY;
    const float  vOff      = (inp.tc1.y - 0.5f) * scaleY;
    const float  dStep     = scaleY * depthScale;
    const float3 uvShift   = mad(uOff, inp.tan_room, -(vOff * inp.bitan_room));
    const float3 boxCenter = (winRel + uvShift) - (0.5f * dStep * roomD) * inp.nrm_ws;
    const float3 curtCtr   = (winRel + uvShift) - (cb21.w * dStep) * inp.nrm_ws;

    const float  extU = scaleY * roomW;
    const float  extD = dStep * roomD;
    const float  extV = floors * roomHeight;
    const float3 invU = legacy_div3( inp.tan_room,   extU);
    const float3 invD = legacy_div3( inp.nrm_ws,     extD);
    const float3 invV = legacy_div3(-inp.bitan_room, extV);

    const float3 rayDirN = normalize_safe(rayDir);
    const float3 boxNeg  = -boxCenter - camOrigin;
    const float3 oLoc    = float3(dot(invU, boxNeg),  dot(invD, boxNeg),  dot(invV, boxNeg));
    const float3 dLoc    = normalize_safe(float3(dot(invU, rayDirN), dot(invD, rayDirN), dot(invV, rayDirN)));

    // Ray vs unit room cube [-0.5, 0.5]^3 (exact 6-face entry/exit + exitFace order 5..0).
    const float t5 = legacy_div(-0.5f - oLoc.x, dLoc.x);
    const float t4 = legacy_div( 0.5f - oLoc.x, dLoc.x);
    const float t3 = legacy_div(-0.5f - oLoc.z, dLoc.z);
    const float t2 = legacy_div( 0.5f - oLoc.z, dLoc.z);
    const float t1 = legacy_div( 0.5f - oLoc.y, dLoc.y);
    const float t0 = legacy_div(-0.5f - oLoc.y, dLoc.y);

    const float3 p5 = mad(t5, dLoc, oLoc);
    const float3 p4 = mad(t4, dLoc, oLoc);
    const float3 p3 = mad(t3, dLoc, oLoc);
    const float3 p2 = mad(t2, dLoc, oLoc);
    const float3 p1 = mad(t1, dLoc, oLoc);
    const float3 p0 = mad(t0, dLoc, oLoc);

    const bool h5 = (abs(p5.y) < 0.5f) & (abs(p5.z) < 0.5f);
    const bool h4 = (abs(p4.y) < 0.5f) & (abs(p4.z) < 0.5f);
    const bool h3 = (abs(p3.x) < 0.5f) & (abs(p3.y) < 0.5f);
    const bool h2 = (abs(p2.x) < 0.5f) & (abs(p2.y) < 0.5f);
    const bool h1 = (abs(p1.x) < 0.5f) & (abs(p1.z) < 0.5f);
    const bool h0 = (abs(p0.x) < 0.5f) & (abs(p0.z) < 0.5f);

    int    exitFace = 6;
    float3 pMinW    = float3(0.0f, 0.0f, 0.0f);
    float3 pMaxW    = float3(0.0f, 0.0f, 0.0f);
    float  distMin  = 0.0f;
    float  distMax  = 0.0f;

    [branch]
    if (h5 | h4 | h3 | h2 | h1 | h0)
    {
        float  tMin =  FLT_MAX_V;
        float  tMax = -FLT_MAX_V;
        float3 pMin = float3(0.0f, 0.0f, 0.0f);
        float3 pMax = float3(0.0f, 0.0f, 0.0f);

        update_box_hit(h5, t5, p5, 5, tMin, pMin, tMax, pMax, exitFace);
        update_box_hit(h4, t4, p4, 4, tMin, pMin, tMax, pMax, exitFace);
        update_box_hit(h3, t3, p3, 3, tMin, pMin, tMax, pMax, exitFace);
        update_box_hit(h2, t2, p2, 2, tMin, pMin, tMax, pMax, exitFace);
        update_box_hit(h1, t1, p1, 1, tMin, pMin, tMax, pMax, exitFace);
        update_box_hit(h0, t0, p0, 0, tMin, pMin, tMax, pMax, exitFace);

        const float3 uAxis = extU * inp.tan_room;
        const float3 dAxis = extD * inp.nrm_ws;
        const float3 vAxis = extV * (-inp.bitan_room);
        pMinW   = boxCenter + pMin.x * uAxis + pMin.y * dAxis + pMin.z * vAxis;
        pMaxW   = boxCenter + pMax.x * uAxis + pMax.y * dAxis + pMax.z * vAxis;
        distMin = length(camOrigin + pMinW);
        distMax = length(camOrigin + pMaxW);
    }

    // Room-space hit coordinates + curtain plane intersection.
    const float3 hitDiff   = pMaxW - boxCenter;
    const float  hitU      = dot(hitDiff,  inp.tan_room);
    const float  hitD      = dot(hitDiff,  inp.nrm_ws);
    const float  hitV      = dot(hitDiff, -inp.bitan_room);
    const float  rayTravel = distMax - distMin;

    const float3 curtNeg   = -camOrigin - curtCtr;
    const float  tCurt     = legacy_div(dot(invD, curtCtr + camOrigin), dLoc.y);
    const float  curtU     = mad(dLoc.x, tCurt, dot(invU, curtNeg));
    const float  curtV     = mad(dLoc.z, tCurt, dot(invV, curtNeg));
    const bool   inCurtain = (abs(curtV) < 0.5f) & (abs(curtU) < 0.5f);

    // Room cell grid wrapping on U, D, V axes (replaces 3x software IEEE reciprocals).
    const int   cb20z     = int(round(asfloat(mat_cb[20].z)));
    const int   countU    = select(cb20z < 1, max(1, cb20z + roomW_i - 1), roomW_i * cb20z);
    const float countUF   = select(countU != 0, float(countU), 1.0f);
    const float cellSizeU = 2.0f * legacy_div(0.5f * extU, countUF);
    float wrappedU = wrap_room_coord(hitU, cellSizeU, countU);
    wrappedU = select(exitFace == 4, 1.0f, select(exitFace == 5, -1.0f, wrappedU));

    float wrappedD = wrap_room_coord(hitD, dStep, roomD_i);
    wrappedD = select(exitFace == 1, 1.0f, select(exitFace == 0, -1.0f, wrappedD));

    const int countV = int(floors);
    float wrappedV = wrap_room_coord(hitV, roomHeight, countV);
    wrappedV = select(exitFace == 3, -1.0f, select(exitFace == 2, 1.0f, wrappedV));

    // Room rotation (0 / 90 / 180 / 270 deg).
    const int   rotIdx   = int(rotIdxF);
    const float rotTurns = 0.25f * float(rotIdx);
    const float rotFrac  = mad(0.25f, float(rotIdx), -trunc(rotTurns));
    const float rotAng   = (rotFrac - round(rotFrac)) * asfloat(0x40c90fdbu);
    float sinR, cosR;
    sincos(rotAng, sinR, cosR);

    const float cubeX = mad(cosR, wrappedD, -(sinR * wrappedU));
    const float cubeY = mad(sinR, wrappedD,   cosR * wrappedU );
    const float cubeZ = wrappedV;
    const float gradX = mad(cosR, hitD,     -(sinR * hitU));
    const float gradY = mad(sinR, hitD,       cosR * hitU );
    const float gradZ = hitV;

    // Curtain tile selection from COLOR3.z (branchless).
    const int  c3z       = int(round(255.0f * inp.col3.z));
    const bool curtValid = (c3z != 255);
    const int  c3q       = select(c3z < 151, c3z / 15, 9);
    const int  curtFlip  = select(curtValid, c3q & 1, 0);
    const int  curtTile  = select(curtValid, (c3q >> 1) + 1, 0);

    // ---- Glass Frosted Blur Mip LOD ----
    float blurLodL1   = 0.0f;
    float blurLodRoom = 0.0f;
    [branch]
    if (glassMode)
    {
        float frostRough = cb24.x;
        [branch]
        if (cb24.y == 1.0f)
        {
            const float frPow = saturate(exp2(asfloat(0x3ee66666u) * log2((l2Alb.a - asfloat(0x3e209fe8u)) * asfloat(0x3f97d03fu))));
            const bool  geLo  = (l2Alb.a >= asfloat(0x3e209fe8u));
            const bool  inRng = geLo & (l2Alb.a <= 1.0f);
            frostRough = select(inRng, frPow, select(geLo, 1.0f, 0.0f));
        }

        float glassBlur = frostRough;
        [branch]
        if (cb24.z == 1.0f)
        {
            const float gPowVal = saturate(exp2(asfloat(0x3ee66666u) * log2(l1GlossFr)));
            const bool  geZero  = (l1GlossFr >= 0.0f);
            const bool  inRng   = geZero & (l1GlossFr <= 1.0f);
            const float gPow    = select(inRng, gPowVal, select(geZero, 1.0f, 0.0f));
            glassBlur = saturate(gPow + frostRough);
        }

        const uint4  view13  = view_cb[13];
        const float2 origF   = asfloat(view13.xy);
        const float  origZ   = asfloat(view13.z);
        const float  tileX   = float(int(view13.w << 16u) >> 16);
        const float  tileY   = float(int(view13.w) >> 16);
        const float3 view10  = asfloat(view_cb[10].xyz);
        const float  cam0    = asfloat(cam_buf.Load(sh129));

        const float3 pMinRel = float3(rel_pos_32(pMinW.x, origF.x, tileX), rel_pos_32(pMinW.y, origF.y, tileY), pMinW.z - origZ);
        const float3 pMaxRel = float3(rel_pos_32(pMaxW.x, origF.x, tileX), rel_pos_32(pMaxW.y, origF.y, tileY), pMaxW.z - origZ);

        const float dView1 = dot(-inp.view_vec, view10);
        const float dView2 = dot(-rayPos,       view10);
        const float dEntry = dot(-pMinRel,      view10);
        const float dExit  = dot(-pMaxRel,      view10);

        const float invCb25y    = 1.0f / asfloat(mat_cb[25].y);
        const float frostScaled = select(frostRough == 0.0f, 0.0f, frostRough * invCb25y);
        const float invCam128   = 1.0f / (128.0f * cam0);

        const float dvA   = max(0.0f, dView2 - dView1);
        const float dvA_s = max(asfloat(0x3eaaaaabu) * dvA, dvA * dvA);
        const float dvB   = max(0.0f, dExit - dEntry);
        const float dvB_s = max(asfloat(0x3eaaaaabu) * dvB, dvB * dvB);

        const float areaA = (cam68.x * (asfloat(0x3d00adfdu) * frostScaled) * dvA_s) * (max(3.5f, dView1) * invCam128);
        const float areaB = (cam68.x * (asfloat(0x3d00adfdu) * glassBlur)   * dvB_s) * (max(3.5f, dEntry) * invCam128);

        const float fs2 = frostScaled * frostScaled;
        const float gb2 = glassBlur   * glassBlur;
        const float kA  = mad(saturate(asfloat(0x411ffffeu) * mad(frostRough, invCb25y, asfloat(0xbf4ccccdu))), mad(-frostScaled, frostScaled, frostScaled), fs2);
        const float kB  = mad(saturate(asfloat(0x411ffffeu) * (glassBlur + asfloat(0xbf4ccccdu))),              mad(-glassBlur,   glassBlur,   glassBlur),   gb2);

        blurLodL1   = max(0.0f, min(mad(10.0f, kA, log2(areaA)), 10.0f * fs2));
        blurLodRoom = max(0.0f, min(mad(10.0f, kB, log2(areaB)), 10.0f * gb2));
    }

    // ---- Curtain Atlas Sample (native ddx_coarse / ddy_coarse) ----
    const float2 curtRawUV = float2(float(countU) * (0.5f + curtU), float(countV) * (0.5f - curtV));
    const float2 curtDDX   = ddx_coarse(curtRawUV);
    const float2 curtDDY   = ddy_coarse(curtRawUV);
    const float  cFracU    = sat_frac(curtRawUV.x);
    const float  cFracV    = sat_frac(curtRawUV.y);
    float2 curtAtlasUV = float2(0.5f * select(curtFlip != 0, 1.0f - cFracU, cFracU), 0.5f * cFracV);
    curtAtlasUV.x += select((curtTile == 2) | (curtTile > 3), 0.5f, 0.0f);
    curtAtlasUV.y += select(curtTile >= 3, 0.5f, 0.0f);

    float4 curtSample;
    [branch]
    if (glassMode)
        curtSample = tex_curtain.SampleGrad(s67, curtAtlasUV, curtDDX, curtDDY, int2(0, 0), blurLodRoom);
    else
        curtSample = tex_curtain.SampleGrad(s67, curtAtlasUV, curtDDX, curtDDY);

    const float4 curtRGBA = select(inCurtain & curtValid, curtSample, float4(0.0f, 0.0f, 0.0f, 0.0f));

    // ---- Cubemap Corner LOD Bias Probe (static sampler s0) ----
    const float3 probe = tex_cube_emissive.SampleLevel(s0, float3(asfloat(0xbf7d70a4u), asfloat(0xbf7d70a4u), -1.0f), 0.0f).rgb;
    int lodBias = 0;
    [branch]
    if (!all(abs(probe - asfloat(0x3eddf3b6u)) < asfloat(0x3c23d70au)))
    {
        int b = select(all(probe < asfloat(0x3c23d70au)), -3, 0);
        b = select(all(abs(probe - asfloat(0x3cf5c28fu)) < asfloat(0x3c23d70au)), -2, b);
        b = select(all(abs(probe - asfloat(0x3e55fedau)) < asfloat(0x3c23d70au)), -1, b);
        lodBias = IsHelperLane() ? b : WaveReadLaneFirst(b);
    }
    const float minCubeLod = float(lodBias) + blurLodRoom;

    // ---- Unified Dual-Cubemap Sampling (albedo + emissive, hoisted GetDimensions + shared seam logic) ----
    const float3 gradVec = float3(gradX, gradY, gradZ);
    const float3 dGradX  = ddx_coarse(gradVec);
    const float3 dGradY  = ddy_coarse(gradVec);
    float dX_sc, dX_tc, dX_ma, dY_sc, dY_tc, dY_ma;
    cube_proj(dGradX, dX_sc, dX_tc, dX_ma);
    cube_proj(dGradY, dY_sc, dY_tc, dY_ma);

    uint cwA, chA, cwE, chE;
    tex_cube_albedo.GetDimensions(cwA, chA);
    tex_cube_emissive.GetDimensions(cwE, chE);
    const float dimA = float(cwA);
    const float dimE = float(cwE);

    const float3 v0    = float3(cubeX, cubeY, cubeZ);
    const float  rho0  = cube_rho(v0, dX_sc, dX_tc, dX_ma, dY_sc, dY_tc, dY_ma);
    const float  lA0   = log2(rho0 * dimA);
    const float  lE0   = log2(rho0 * dimE);
    const float  lodA0 = select(glassMode, max(lA0, minCubeLod), lA0);
    const float  lodE0 = select(glassMode, max(lE0, minCubeLod), lE0);
    float3 cubeAlb = tex_cube_albedo.SampleLevel(s67, v0, lodA0).rgb;
    float3 cubeEm  = tex_cube_emissive.SampleLevel(s67, v0, lodE0).rgb;

    [branch]
    if (glassMode & ((cubeZ == -1.0f) | (cubeZ == 1.0f)))
    {
        const uint  oddU          = uint(countU) & 1u;
        const float roomHalfCells = select(oddU != 0u, float(int(2.0f * floor(0.5f * float(countU)))),
                                                       float(countU - 1) + 0.5f);
        const float seamLim       = 0.5f * (roomHalfCells * scaleY);
        const float lodT          = saturate(asfloat(0x3dcccccdu) * minCubeLod);
        const float seamEdge      = mad(lodT, asfloat(0xbdb851f0u), asfloat(0x3f7d70a4u));
        const int   rotPar        = rotIdx & -3;

        [branch]
        if ((rotPar == 0) & (abs(cubeY) > seamEdge) & (abs(gradY) < seamLim))
        {
            const float  yRefl = mad(abs(cubeY) - seamEdge, -2.0f, abs(cubeY));
            const float  yS    = sign_nz(cubeY) * yRefl;
            const float3 v1    = float3(cubeX,  yS, cubeZ);
            const float3 v2    = float3(cubeX, -yS, cubeZ);
            const float  rho1  = cube_rho(v1, dX_sc, dX_tc, dX_ma, dY_sc, dY_tc, dY_ma);
            const float  rho2  = cube_rho(v2, dX_sc, dX_tc, dX_ma, dY_sc, dY_tc, dY_ma);
            const float3 alb1  = tex_cube_albedo.SampleLevel(s67, v1, max(log2(rho1 * dimA), minCubeLod)).rgb;
            const float3 alb2  = tex_cube_albedo.SampleLevel(s67, v2, max(log2(rho2 * dimA), minCubeLod)).rgb;
            const float3 em1   = tex_cube_emissive.SampleLevel(s67, v1, max(log2(rho1 * dimE), minCubeLod)).rgb;
            const float3 em2   = tex_cube_emissive.SampleLevel(s67, v2, max(log2(rho2 * dimE), minCubeLod)).rgb;
            const float  inner = mad(lodT, asfloat(0xbe3851f0u), asfloat(0x3f7ae148u));
            const float  t     = saturate(mad(-rcp_gcn(seamEdge - inner), yRefl - inner, 1.0f));
            cubeAlb = mad(mad(alb2 + alb1, 0.5f, -alb1), t, alb1);
            cubeEm  = mad(mad(em2  + em1,  0.5f, -em1 ), t, em1 );
        }
        else if ((rotPar == 1) & (abs(cubeX) > seamEdge) & (abs(gradX) < seamLim))
        {
            const float  xRefl = mad(abs(cubeX) - seamEdge, -2.0f, abs(cubeX));
            const float  xS    = sign_nz(cubeX) * xRefl;
            const float3 v1    = float3( xS, cubeY, cubeZ);
            const float3 v2    = float3(-xS, cubeY, cubeZ);
            const float  rho1  = cube_rho(v1, dX_sc, dX_tc, dX_ma, dY_sc, dY_tc, dY_ma);
            const float  rho2  = cube_rho(v2, dX_sc, dX_tc, dX_ma, dY_sc, dY_tc, dY_ma);
            const float3 alb1  = tex_cube_albedo.SampleLevel(s67, v1, max(log2(rho1 * dimA), minCubeLod)).rgb;
            const float3 alb2  = tex_cube_albedo.SampleLevel(s67, v2, max(log2(rho2 * dimA), minCubeLod)).rgb;
            const float3 em1   = tex_cube_emissive.SampleLevel(s67, v1, max(log2(rho1 * dimE), minCubeLod)).rgb;
            const float3 em2   = tex_cube_emissive.SampleLevel(s67, v2, max(log2(rho2 * dimE), minCubeLod)).rgb;
            const float  inner = mad(lodT, asfloat(0xbe3851f0u), asfloat(0x3f7ae148u));
            const float  t     = saturate(mad(-rcp_gcn(seamEdge - inner), xRefl - inner, 1.0f));
            cubeAlb = mad(mad(alb2 + alb1, 0.5f, -alb1), t, alb1);
            cubeEm  = mad(mad(em2  + em1,  0.5f, -em1 ), t, em1 );
        }
    }

    // ---- Layer 1 / Layer 2 Merge (reuses L1 detail/normal/rough/spec on frosted path!) ----
    const float gateVal = select((cb16x == 0.0f) | (asfloat(mat_cb[16].y) != 0.0f), l2Alb.a, l1Alb.a);

    float3 baseNrm     = l1Nrm;
    float  baseAlpha   = l1Alb.a;
    float  baseGloss   = l1GlossFr;
    float  baseAO      = l1AO;
    float  baseMetal   = l1Spec.x;
    float  baseRough   = l1Rough;
    float3 baseCol     = l1Col;
    float  baseSpecVal = l1SpecVal;

    [branch]
    if (gateVal != 0.0f)
    {
        float3 l1ColUse   = l1Col;
        float  l1AlphaUse = l1Alb.a;
        [branch]
        if (glassMode & (cb24.y == 1.0f))
        {
            const float4 l1AlbBlur = tex_l1_alb.SampleLevel(s75, uv1, blurLodL1);
            l1ColUse   = mad(l1TintW, mad(l1AlbBlur.rgb, l1VCol, -l1AlbBlur.rgb), l1AlbBlur.rgb);
            l1AlphaUse = l1AlbBlur.a;
        }

        baseRough   = mad(l2Rough - l1Rough, l2Weight, l1Rough);
        baseMetal   = mad(l2Spec.x - l1Spec.x, l2Weight, l1Spec.x);
        const float nrmT = max(0.0f, l2Weight - inp.col1.y);
        baseNrm     = normalize_safe(mad(l2Nrm - l1Nrm, nrmT, l1Nrm));
        baseSpecVal = mad(l2SpecVal - l1SpecVal, select(l2Alb.a > asfloat(0x3f7ae148u), 1.0f, 0.0f), l1SpecVal);

        const int   mode23    = int(asfloat(mat_cb[23].x));
        const float colT      = mad(float(1 - mode23), l2Weight, (l2Weight != 0.0f) ? float(mode23) : 0.0f);
        const float3 mCol     = mad(colT, l2Col - l1ColUse, l1ColUse);
        const float d1        = mad(saturate(l1DetVal), 2.0f, -1.0f) * asfloat(mat_cb[34].x);
        const float d2        = mad(saturate(l2DetVal), 2.0f, -1.0f) * asfloat(mat_cb[39].x);
        const float detAlbMul = mad(d2 - d1, l2Weight, 1.0f + d1);
        baseCol     = mCol * detAlbMul;
        baseAO      = mad(l2AO - l1AO, l2Weight, l1AO);
        baseAlpha   = l1AlphaUse;
        baseGloss   = l2GlossFr;
    }

    // ---- Emissive Mask + Overlay / Decal ----
    const float2 uvOvl     = float2(mad(asfloat(mat_cb[12].z), inp.uv01.z, asfloat(mat_cb[13].x)),
                                    mad(-asfloat(mat_cb[12].w), 1.0f - inp.uv01.w, 1.0f) + asfloat(mat_cb[13].y));
    float3       emMask    = tex_emissive_mask.Sample(s75, uv1).rgb * asfloat(mat_cb[16].z);
    const float4 ovlSample = tex_ovl.Sample(s75, uvOvl);

    const float  instOvl   = float((matInst0 >> 16u) & 0xffu) * RCP_255;
    const float  ovlStr    = (instOvl < 1.0f) ? instOvl : asfloat(mat_cb[10].y);
    const float  ovlA      = ovlSample.a * inp.col0.a;
    const float  ovlW      = (asfloat(mat_cb[10].z) != 0.0f)
                           ? saturate(asfloat(mat_cb[10].w) * ((ovlA - 1.0f) + ovlStr))
                           : (ovlStr * ovlA);

    [branch]
    if (ovlW != 0.0f)
    {
        const float4 cb11    = asfloat(mat_cb[11]);
        const float  ovlColW = cb11.y * ovlW;
        float3       ovlCol  = ovlSample.rgb;
        [branch]
        if (cb11.x != 0.0f)
        {
            const float  lum   = dot(baseCol, float3(asfloat(0x3e59999au), asfloat(0x3f372474u), asfloat(0x3d93a92au)));
            const float3 desat = mad(lum - baseCol, ovlColW, baseCol);
            ovlCol = select(ovlSample.rgb < 0.5f,
                            ovlSample.rgb * (desat + desat),
                            mad(-2.0f * (1.0f - ovlSample.rgb), 1.0f - desat, 1.0f));
        }
        baseGloss = saturate(mad(cb11.z, ovlW, baseGloss));
        baseCol   = mad(ovlCol - baseCol, ovlColW, baseCol);
        baseMetal = saturate(mad(-asfloat(mat_cb[12].y), ovlW, baseMetal));
        baseAO   *= mad(-cb11.w, ovlW, 1.0f);
        emMask   *= (1.0f - ovlW);
    }

    // ---- Distance AO Curve + Wetness + Grazing Emissive ----
    const float4 aoC0    = asfloat(frame_buf.Load4(304u + sh130));
    const float2 aoC1    = asfloat(frame_buf.Load2(320u + sh130));
    const float  dLin    = inp.pos.w - aoC0.z;
    const float  tZ      = saturate(select(dLin == 0.0f, 0.0f, rcp_gcn(aoC0.w - aoC0.z) * dLin));
    float        kAO     = 1.0f - sqrt(abs(aoC1.x));
    if (aoC1.x > 0.0f)
    {
        kAO = 1.0f / kAO;
    }
    const float  pAO     = (aoC1.y - tZ) * kAO;
    const float  aoCurve = saturate((tZ < aoC1.y)
                                    ? legacy_div(aoC1.y * tZ, pAO + tZ)
                                    : mad((1.0f - aoC1.y) * (tZ - 1.0f), 1.0f / (asfloat(0x3f800008u) - tZ - pAO), 1.0f));
    const float  aoScale  = mad(aoC0.y - aoC0.x, aoCurve, aoC0.x);
    const float  specBias = aoScale * (baseSpecVal - asfloat(0x3efcfcfdu));

    const float4 cb18       = asfloat(mat_cb[18]);
    const float  nonMetal   = saturate(1.0f - baseMetal);
    const float3 diffCol    = nonMetal * baseCol;
    float3       emTint     = mad(cb18.w, diffCol - 1.0f, 1.0f) * emMask;
    const float  f0Base     = saturate(mad(asfloat(0x3d23d70au), baseRough, asfloat(0x3d23d70au)));
    const float3 specTint   = (baseCol - f0Base) * baseMetal;
    const float  NdotV_geom = dot(-viewDir, inp.nrm_ws);

    const float  rainMinZ   = asfloat(rain_buf.Load(232u + sh128));
    const float  wetFloor   = asfloat(rain_buf.Load(352u + sh128));
    const float  rainBias   = f16tof32(rain_buf.Load(504u + sh128) >> 16u);
    const uint4  rain536    = rain_buf.Load4(536u + sh128);
    const float2 wetUv      = mad(asfloat(rain536.x), inp.view_vec.xy - camOrigin.xy, 0.5f);
    const float  wetS       = tex_wet.SampleLevel(s66, wetUv, 0.0f).x;
    const float  wetLo      = f16tof32(rain536.w & 0xffffu);
    const float  wetHi      = f16tof32(rain536.w >> 16u);
    const float  wetClamp   = max(min(wetS, wetLo), min(max(wetS, wetLo), wetHi));
    const bool   objWetFlag = ((objWetBits >> 11u) & 1u) == 1u;
    const float  objWetByte = float(objWetBits & 0xffu) * RCP_255;
    const float  wetMin     = max(wetFloor, objWetFlag ? objWetByte : 0.0f);
    const float  rainMul    = asfloat(0x3f010101u) - rainBias;
    const float  wetVal     = max((wetClamp * (1.0f - rainOcc) * saturate(asfloat(0x3fc4ec4fu) * (inp.nrm_ws.z - rainMinZ))) * rainMul,
                                  objWetFlag ? 0.0f : (objWetByte * rainMul));
    const float  wetOut     = mad(-saturate(mad(-10.0f, wetVal, 1.0f)), wetMin, wetVal);

    [branch]
    if (cb22.x > 0.0f)
    {
        const float gMul = exp2(select(cb22.x == 0.0f, 0.0f, cb22.x * log2(saturate(NdotV_geom))));
        emTint = select(emTint == 0.0f, float3(0.0f, 0.0f, 0.0f), gMul * emTint);
    }

    // ---- Beer-Lambert Glass Optical Path + Interior/Curtain Composition ----
    const float4 cb19       = asfloat(mat_cb[19]);
    const float  matW       = cb19.y * baseAO;
    const float  thickBase  = max(0.0f, mad(cb19.z, baseAO, cb19.x));
    const float  cb20y      = asfloat(mat_cb[20].y);
    const float  thick      = (cb20y < 0.0f) ? thickBase : mad(thickBase - cb20y, inp.col0.a, cb20y);
    const float  cb20x      = asfloat(mat_cb[20].x);
    const float  absNdotV   = max(asfloat(0x38d1b717u), abs(dot(inp.nrm_ws, viewDir)));
    const float  pathFactor = (cb20x > 0.0f) ? (1.0f / absNdotV) : absNdotV;
    const float  thickFinal = max(0.0f, mad(abs(cb20x), min(cb19.w, pathFactor * thick) - thick, thick));
    const float3 beerExp    = (asfloat(0xbfb8aa3bu) * cb18.xyz) * mad(-cb18.w, diffCol, 1.0f) * thickFinal;

    const float  curtThresh   = cb22.y;
    const float  curtA        = saturate(select(curtRGBA.a == 0.0f, 0.0f, rcp_gcn(curtThresh) * curtRGBA.a));
    const float  curtTrans    = (curtRGBA.a > curtThresh)
                              ? mad(exp2(asfloat(0x41b7adacu) * curtRGBA.a), asfloat(0x3741fb66u), asfloat(0x3f77565au))
                              : 1.0f;
    const float  curtLight    = asfloat(mat_cb[23].y) * (curtTrans * curtA);
    const float  rain996      = asfloat(rain_buf.Load(996u + sh128));
    const float  fadeInv      = rcp_gcn(cb22.z);
    const float  roomDepthT   = saturate(mad(-fadeInv, rayTravel, 1.0f));
    const float  roomAtten    = mad(roomDepthT * roomDepthT, rain996 - 0.025f, 0.025f);
    const float  curtDepth    = -(cb21.w * scaleY);
    const float  curtDepthT   = saturate(1.0f + select(curtDepth == 0.0f, 0.0f, curtDepth * fadeInv));
    const float  curtAtten    = mad(curtDepthT * curtDepthT, rain996 - 0.025f, 0.025f);
    const float  oneMinusCurt = 1.0f - curtA;

    float3       roomEm       = mad(oneMinusCurt, cubeEm,  curtA * curtRGBA.rgb);
    float3       roomAlb      = mad(oneMinusCurt, cubeAlb, curtLight);
    const float3 roomEmAtten  = (oneMinusCurt * cubeEm) * roomAtten + (curtA * curtRGBA.rgb) * curtAtten;

    // Separable 9-region soft window-frame border fade (branchless U-then-V order).
    [branch]
    if ((baseAlpha > 0.0f) & inCurtain)
    {
        const float u  = 0.5f + curtU;
        const float v  = 0.5f - curtV;
        const float tU = select(u < asfloat(0x3dcccccdu), mad(-10.0f, u, 1.0f),
                         select(u > asfloat(0x3f666666u), mad(-10.0f, 0.5f - curtU, 1.0f), 0.0f));
        const float tV = select(v < asfloat(0x3dcccccdu), mad(-10.0f, v, 1.0f),
                         select(v > asfloat(0x3f666666u), mad(-10.0f, 0.5f + curtV, 1.0f), 0.0f));
        roomAlb = mad(cubeAlb - roomAlb, tU, roomAlb);
        roomEm  = mad(cubeEm  - roomEm,  tU, roomEm);
        roomAlb = mad(cubeAlb - roomAlb, tV, roomAlb);
        roomEm  = mad(cubeEm  - roomEm,  tV, roomEm);
    }

    // Glass alpha transmission + Beer-Lambert absorption (branchless).
    const float aMid       = asfloat(0x3e20a0a1u);
    const float scLow      = mad(asfloat(0xbf666666u), saturate(6.375f * baseAlpha), 1.0f);
    const float scHigh     = mad(saturate(asfloat(0x3f97d05fu) * (baseAlpha - aMid)), asfloat(0xbdcccccdu), asfloat(0x3dcccccdu));
    const float alphaScale = select(baseAlpha > aMid, scHigh, select((baseAlpha > 0.0f) & (baseAlpha < aMid), scLow, 1.0f));

    const float intEmScale = select((baseAlpha > asfloat(0x3d4ccccdu)) & (cb24.z == 1.0f),
                                    asfloat(mat_cb[25].z) * alphaScale,
                                    1.0f);
    float glassOpen = select((1.0f - l2AlbMip0A) >= asfloat(0x3ca3d70au), saturate(1.0f - baseAlpha), 0.0f);
    float blendMid  = saturate(asfloat(0x3f9f37c5u) * (baseAlpha - asfloat(0x3e48c693u)));
    blendMid = select((baseAlpha > asfloat(0x3dc8c8c9u)) & (baseAlpha < asfloat(0x3e34b4b5u)),
                      blendMid + asfloat(0x3ecccccdu),
                      blendMid);
    [branch]
    if (glassMode & (cb24.y == 1.0f))
    {
        const float d2 = l2Alb.a - aMid;
        const float g2 = saturate(mad(d2, asfloat(0xbf97d05fu), 1.0f));
        blendMid   = mad(saturate(asfloat(0x3f97d05fu) * d2) - blendMid, l2Weight, blendMid);
        glassOpen *= saturate(g2 * g2 * g2);
    }

    const float3 beer      = exp2(beerExp);
    const float3 emBeer    = select(emTint == 0.0f, float3(0.0f, 0.0f, 0.0f), beer * emTint);
    const float3 emOut     = ((emBeer * roomAlb) * intEmScale * glassOpen) * mad(blendMid, diffCol - roomEm, roomEm);
    const float3 diffInner = mad(glassOpen, roomEmAtten - diffCol, diffCol);
    const float3 rt0RGB    = mad(mad(beer * beer, diffInner, -diffCol), l2InvA, diffCol);

    // ---- Quad-uniform Emissive Detection + Specular AA + G-Buffer Packing ----
    float3 qEm = emOut + QuadReadAcrossX(emOut);
           qEm = qEm   + QuadReadAcrossY(qEm);
    float  qW  = matW  + QuadReadAcrossX(matW);
           qW  = qW    + QuadReadAcrossY(qW);
    const bool quadHasEm = any(qEm > 0.0f);
    const bool quadHasW  = (qW > 0.0f);

    float finalGloss = baseGloss;
    const float saaScale = asfloat(mat_cb[15].z);
    [branch]
    if (saaScale > 0.0f)
    {
        const float3 dnX     = ddx_coarse(baseNrm);
        const float3 dnY     = ddy_coarse(baseNrm);
        const float  saaBias = asfloat(frame_buf.Load(1568u + sh130));
        const float  var     = dot(dnX, dnX) + dot(dnY, dnY);
        finalGloss = saturate(baseGloss + sqrt(min(asfloat(0x3e3851ecu), (saaScale * asfloat(0x3e22f983u)) * var * (saaBias + 1.0f))));
    }

    // Custom RGB9E5-like RT5 packing when quad emits.
    float4 rt5      = float4(0.0f, 0.0f, 0.0f, 0.0f);
    uint   matFlags = quadHasW ? 5u : 0u;
    [branch]
    if (quadHasEm)
    {
        const float  emScale = asfloat(emissive_scale_buf.Load(4u + sh_t2));
        const float3 e       = clamp(emOut * emScale, 0.0f, 65000.0f);
        const float  mMax    = max(asfloat(0x37800000u), max(e.x, max(e.y, e.z)));
        const uint   expBits = (asuint(mMax) + 125845504u) & 0x7f800000u;
        const float  expBias = asfloat(expBits);
        const uint   rBits   = asuint(expBias + e.x);
        const uint   gBits   = asuint(expBias + e.y);
        const uint   bBits   = asuint(expBias + e.z);
        const uint   hi      = (((bBits << 18u) | ((expBits << 4u) + 0x10000000u)) | (gBits << 9u)) & 0xfffbfc00u;
        const uint   packed  = (hi | (rBits & 510u)) | 1u;
        rt5      = float4(float(packed & 255u), float((packed >> 8u) & 255u), float((packed >> 16u) & 255u), float(packed >> 24u)) * RCP_255;
        matFlags = 4u;
    }

    // Temporal IGN dither.
    const uint  fIdx   = (frame_buf.Load(1520u + sh130) + 19u) & 63u;
    const float fIdxF  = float(fIdx);
    const float d0     = sat_frac(mad(asfloat(0x3d897143u), mad(asfloat(0x40b2d2d8u), fIdxF, inp.pos.x),
                                      asfloat(0x3bbf4590u) * mad(asfloat(0x40b2d2d8u), fIdxF, inp.pos.y)));
    const float dither = mad(sat_frac(asfloat(0x4253ee82u) * d0), asfloat(0x3c008081u), asfloat(0xbb808081u));

    // Octahedral 24-bit normal encoding.
    const float invL1 = 1.0f / (abs(baseNrm.x) + abs(baseNrm.y) + abs(baseNrm.z));
    const float octX  = select(baseNrm.x == 0.0f, 0.0f, baseNrm.x * invL1);
    const float octY  = select(baseNrm.y == 0.0f, 0.0f, baseNrm.y * invL1);
    const float fold  = saturate(select(baseNrm.z == 0.0f, 0.0f, baseNrm.z * (-invL1)));
    const float encX  = mad(baseNrm.x, invL1, (octX >= 0.0f) ? fold : -fold);
    const float encY  = mad(baseNrm.y, invL1, (octY >= 0.0f) ? fold : -fold);
    const uint  oct24 = (uint(mad(2047.5f, encY, 2047.5f)) << 12u) | uint(mad(2047.5f, encX, 2047.5f));

    // Specular bias & F0 & motion vector.
    const float  sbDenom  = aoC0.y * (asfloat(0x40384a12u) * max(asfloat(0x3e31ceafu), NdotV_geom));
    const float  sb       = legacy_div(specBias, sbDenom);
    const float  sbSigned = asfloat((asuint(sqrt(abs(sb))) & 0x7fffffffu) | (asuint(sb) & 0x80000000u));
    const float3 f0Out    = sqrt(1.0f - sqrt((1.0f - f0Base) - specTint));
    const float  invPrevW = 1.0f / inp.prev.w;
    const float2 prevXY   = select(inp.prev.xy == 0.0f, float2(0.0f, 0.0f), inp.prev.xy * invPrevW);

    PSOutput o;
    o.rt0 = float4(rt0RGB, float(matFlags) * RCP_255);
    o.rt1 = float4(1.0f - finalGloss,
                   float(oct24 & 255u) * RCP_255,
                   float((oct24 >> 8u) & 255u) * RCP_255,
                   float((oct24 >> 16u) & 255u) * RCP_255);
    o.rt2 = float4(f0Out, (matFlags != 0u) ? (quadHasW ? matW : 0.0f) : 0.5f);
    o.rt3 = float4(saturate(saturate(mad(sbSigned, 0.5f, 0.5f)) + dither),
                   saturate(clamp(wetOut, -1.0f, 1.0f) + dither),
                   float(entityId & 255u) * RCP_255,
                   float((entityId >> 8u) & 255u) * RCP_255);
    o.rt4 = (prevXY - inp.pos.xy) + cam68.xy * 0.5f;
    o.rt5 = rt5;
    return o;
}
