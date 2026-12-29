// ab5455fc6abb804f — CS_ShadowRenderTiledCascadesAlpha_9945271c_Wrapped
// Native [WaveSize(32)] [numthreads(256, 1, 1)] 100% lossless promoted SM 6.6 replacement.
//
// Replaces the translator's 202 KB Wave64-on-Wave32 2x-lane-emulated compute shader
// (NumThreads=(128,1,1), 24,180 IR insts, 244 wave ops, 2 barriers, 2x VGPR pressure,
// duplicated Path A + Path B, 4x unrolled PCSS & contact-shadow loops) with a single
// unified, structured, native Wave32 promoted shader (~34 root DWORDs; ZERO t252/t253/t245):
// - b0, space0: UserData (8 dwords = uint4[2]); ud[1].z (dword 6) = USER_PROMOTED_SRV_SHIFTS,
//   ud[1].w (dword 7) = USER_GROUP_BASE (Other(260))
// - b128..b135, space1: 8 native root CBVs (.cbvs)
// - t128..t131, space1: 4 native root raw SRVs (.srvs, shift 6, bits [1:0]..[7:6])
// - t0..t28, space2: 29 descriptor-table SRVs in 1-DWORD promoted_bundle (.tsrvs; t0..t4 raw,
//   bits [31:30]..[23:22])
// - u0..u2, space2: 3 descriptor-table UAVs in 1-DWORD promoted_uav_bundle (.tuavs; u0 R32_UINT
//   tile list with atomic InterlockedOr bit-14 mark, u1 shadow RGB, u2 shadow mask)
// - s0..s4, space0: 5 immediate static samplers (s3 comparison)
// - ResourceDescriptorHeap: hoisted contact-shadow depth handle clamped to TITLE_LIMIT
//
// Exact 64-lane console wave parity:
// - Both console Wave64 exchanges (alpha-shadow transmittance presence test before PCSS and
//   contact-shadow Mode-1 tail probe after step 3) are preserved bit-exact across 4 console
//   Wave64s x 2 paths (Path A / Path B) via 64 bytes of LDS (wave_flags[16]) with top-level
//   convergent Wave32-reduced InterlockedOr + GroupMemoryBarrierWithGroupSync().

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2]; // ud[1].z = USER_PROMOTED_SRV_SHIFTS, ud[1].w = USER_GROUP_BASE
};

cbuffer Cb128 : register(b128, space1) { uint4 cb128[35];  }; // (1,  9) 0x120
cbuffer Cb129 : register(b129, space1) { uint4 cb129[36];  }; // (1,  7) 0x0e0
cbuffer Cb130 : register(b130, space1) { uint4 cb130[26];  }; // (1,  8) 0x100
cbuffer Cb131 : register(b131, space1) { uint4 cb131[117]; }; // (0, 67) 0x860
cbuffer Cb132 : register(b132, space1) { uint4 cb132[6];   }; // (0, 66) 0x840
cbuffer Cb133 : register(b133, space1) { uint4 cb133[34];  }; // (0, 68) 0x880
cbuffer Cb134 : register(b134, space1) { uint4 cb134[2];   }; // (0, 69) 0x8a0
cbuffer Cb135 : register(b135, space1) { uint4 cb135[1];   }; // (1,  6) 0x0c0

ByteAddressBuffer t128 : register(t128, space1); // (1,  4) 0x080 shift [1:0]
ByteAddressBuffer t129 : register(t129, space1); // (0, 10) 0x140 shift [3:2]
ByteAddressBuffer t130 : register(t130, space1); // (1,  0) 0x000 shift [5:4]
ByteAddressBuffer t131 : register(t131, space1); // (0,  9) 0x120 shift [7:6]

ByteAddressBuffer       t0  : register(t0,  space2); // (0,  3) 0x060 raw, stride 32, shift [31:30]
ByteAddressBuffer       t1  : register(t1,  space2); // (0, 15) 0x1e0 raw, stride 32, shift [29:28]
ByteAddressBuffer       t2  : register(t2,  space2); // (0, 17) 0x220 raw, stride  4, shift [27:26]
ByteAddressBuffer       t3  : register(t3,  space2); // (0, 19) 0x260 raw, stride 48, shift [25:24]
ByteAddressBuffer       t4  : register(t4,  space2); // (1,  1) 0x020 raw, stride  8, shift [23:22]
Texture2D<float4>       t5  : register(t5,  space2); // (0, 27) 0x360 CSM depth
Texture2D<float4>       t6  : register(t6,  space2); // (0, 33) 0x420 colored shadow depth
Texture2D<float4>       t7  : register(t7,  space2); // (0, 31) 0x3e0 colored shadow transmittance RGB
Texture2D<uint4>        t8  : register(t8,  space2); // (0, 55) 0x6e0 half-res AO/shadow mask
Texture2D<float4>       t9  : register(t9,  space2); // (0, 53) 0x6a0 half-res depth
Texture2D<float4>       t10 : register(t10, space2); // (0, 42) 0x540 full-res depth
Texture2D<float4>       t11 : register(t11, space2); // (0, 26) 0x340 atmosphere lo B
Texture2D<float4>       t12 : register(t12, space2); // (0, 28) 0x380 atmosphere lo A
Texture2D<float4>       t13 : register(t13, space2); // (0, 37) 0x4a0 alternate depth
Texture2D<float4>       t14 : register(t14, space2); // (0, 38) 0x4c0 atmosphere hi A
Texture2D<float4>       t15 : register(t15, space2); // (0, 39) 0x4e0 cloud macro shadow
Texture2D<float4>       t16 : register(t16, space2); // (0, 41) 0x520 coarse shadow min/max
Texture2DArray<float4>  t17 : register(t17, space2); // (0, 47) 0x5e0 blue noise 2D array
Texture2D<float4>       t18 : register(t18, space2); // (0, 57) 0x720 atmosphere hi B
Texture2D<float4>       t19 : register(t19, space2); // (0, 59) 0x760 penumbra mask
Buffer<uint>            t20 : register(t20, space2); // (0,  5) 0x0a0 overlay bitmask
Texture2D<float4>       t21 : register(t21, space2); // (0, 22) 0x2c0 decal/hair detail normal
Texture2D<uint4>        t22 : register(t22, space2); // (0, 25) 0x320 stencil
Texture2D<float4>       t23 : register(t23, space2); // (0, 30) 0x3c0 G-buffer mat_id
Texture2D<float4>       t24 : register(t24, space2); // (0, 34) 0x440 G-buffer subsurface/uv
Texture2D<float4>       t25 : register(t25, space2); // (0, 36) 0x480 G-buffer overlay normal
Texture2D<float4>       t26 : register(t26, space2); // (0, 43) 0x560 G-buffer entity/rough_bias
Texture2D<float4>       t27 : register(t27, space2); // (0, 52) 0x680 G-buffer normal/roughness
Texture2D<float4>       t28 : register(t28, space2); // (0, 58) 0x740 G-buffer decal/frame_idx

RWBuffer<uint>          u0  : register(u0,  space2); // (0, 60) 0x780 tile list (R32_UINT)
RWTexture2D<float4>     u1  : register(u1,  space2); // (0, 62) 0x7c0 shadow RGB output
RWTexture2D<float4>     u2  : register(u2,  space2); // (0, 63) 0x7e0 shadow mask output

SamplerState           s0 : register(s0, space0);
SamplerState           s1 : register(s1, space0);
SamplerState           s2 : register(s2, space0);
SamplerComparisonState s3 : register(s3, space0);
SamplerState           s4 : register(s4, space0);

static const uint MAX_BYTE  = 2147483584u;
static const uint MAX_INDEX = 134217727u;

static const uint STRIDE_T0 = 32u;
static const uint STRIDE_T1 = 32u;
static const uint STRIDE_T2 = 4u;
static const uint STRIDE_T3 = 48u;

// Console Wave64 exchange flags (64 bytes):
// [0..3]  alpha-shadow presence Path A, [4..7]   alpha-shadow presence Path B
// [8..11] contact-shadow probe  Path A, [12..15] contact-shadow probe  Path B
groupshared uint wave_flags[16];

// ---------------------------------------------------------------------------------------------------
// Lookup tables.

static const uint MAT_FLAGS[32] = {
    0x0u,     0x1u,     0x4u,     0x2u,     0x40u,    0x10u,    0x80u,    0x8u,
    0x1000u,  0x200u,   0x4000u,  0x8000u,  0x18000u, 0x5u,     0x8001u,  0x18001u,
    0x3u,     0x1001u,  0xcu,     0x2cu,    0xau,     0x422u,   0x622u,   0x240u,
    0x8040u,  0x8200u,  0x21000u, 0x21010u, 0x40000u, 0x2020u,  0x0u,     0x0u,
};

// 12-tap PCSS blocker search spiral: (cos, sin, radius, blocker_weight).
static const float4 PCSS_TAPS[12] = {
    float4(-0.965925813f,  0.258819073f, 0.0441941731f,  0.955805838f),
    float4( 0.707106888f, -0.707106650f, 0.0950907245f,  0.904909253f),
    float4(-0.258819163f,  0.965925813f, 0.1575180000f,  0.842481971f),
    float4(-0.258819431f, -0.965925694f, 0.2296396640f,  0.770360351f),
    float4( 0.707106769f,  0.707106829f, 0.3102931380f,  0.689706862f),
    float4(-0.965925694f, -0.258819491f, 0.3986558910f,  0.601344109f),
    float4( 0.965926290f, -0.258817255f, 0.4941058750f,  0.505894125f),
    float4(-0.707107067f,  0.707106531f, 0.5961512920f,  0.403848708f),
    float4( 0.258819818f, -0.965925634f, 0.7043905850f,  0.295609415f),
    float4( 0.258816000f,  0.965926647f, 0.8184875850f,  0.181512415f),
    float4(-0.707105637f, -0.707107961f, 0.9381555910f,  0.061844409f),
    float4( 0.965925753f,  0.258819222f, 1.0631464700f, -0.063146472f),
};

// 12-tap PCSS penumbra annulus bounds: (-ring_lo, ring_hi).
static const float2 PCSS_RINGS[12] = {
    float2(-0.00097656250f, 0.00195312488f),
    float2(-0.00195312488f, 0.00904224627f),
    float2(-0.00904224627f, 0.02481191980f),
    float2(-0.02481191980f, 0.05273437500f),
    float2(-0.05273437500f, 0.09628183390f),
    float2(-0.09628183390f, 0.15892651700f),
    float2(-0.15892651700f, 0.24414061000f),
    float2(-0.24414061000f, 0.35539636000f),
    float2(-0.35539636000f, 0.49616611000f),
    float2(-0.49616611000f, 0.66992193500f),
    float2(-0.66992193500f, 0.88013589400f),
    float2(-0.88013589400f, 1.13028038000f),
};

// 6-tap colored/alpha PCSS spiral: (cos, sin, radius).
static const float3 COLOR_TAPS[6] = {
    float3(-0.500000060f, -0.866025388f, 0.125000000f),
    float3(-1.000000000f, -3.37766238e-7f, 0.268957138f),
    float3(-0.500000238f,  0.866025269f, 0.445528179f),
    float3( 0.500000715f,  0.866025031f, 0.649519026f),
    float3( 1.000000000f,  5.96244050e-8f, 0.877641559f),
    float3( 0.500000775f, -0.866024971f, 1.127569200f),
};

// 6-tap colored/alpha PCSS penumbra annulus bounds: (-ring_lo, ring_hi).
static const float2 COLOR_RINGS[6] = {
    float2(-0.0009765625f, 0.0156250000f),
    float2(-0.0156250000f, 0.0723379403f),
    float2(-0.0723379403f, 0.1984953580f),
    float2(-0.1984953580f, 0.4218749700f),
    float2(-0.4218749700f, 0.7702547310f),
    float2(-0.7702547310f, 1.2714122500f),
};

// ---------------------------------------------------------------------------------------------------
// Arithmetic & buffer helpers (NaN-safe, zero-preserving where GCN v_mul_legacy_f32 applies).

uint raw_addr(uint off, uint sh)
{
    uint x = off + sh;
    return min(x < sh ? off : x, MAX_BYTE);
}

float mul_legacy(float a, float b)
{
    return (a == 0.0f || b == 0.0f) ? 0.0f : (a * b);
}

float max_zero(float x) { return x > 0.0f ? x : 0.0f; }
bool is_nan_f32(float x) { return (asuint(x) & 0x7fffffffu) > 0x7f800000u; }

float med3_f32(float a, float b, float c)
{
    float lo = min(a, b);
    float hi = max(a, b);
    float median = max(lo, min(hi, c));
    float least = min(lo, c);
    return (is_nan_f32(a) || is_nan_f32(b) || is_nan_f32(c)) ? least : median;
}

float fract_safe(float a)
{
    float r = frac(a);
    return r >= 1.0f ? asfloat(0x3f7fffffu) : r;
}

float sin_turns(float x)
{
    float part = (x == 0.0f) ? x : (x - round(x));
    float r = sin(part * 6.28318548f);
    return abs(part) == 0.5f ? 0.0f : r;
}

float cos_turns(float x)
{
    float part = (x == 0.0f) ? x : (x - round(x));
    float r = cos(part * 6.28318548f);
    return abs(part) == 0.25f ? 0.0f : r;
}

uint bfe_u32(uint a, uint off, uint w)
{
    uint m = (1u << w) - 1u;
    return (a >> off) & m;
}

uint med3_i32_u(uint a, uint b, uint c)
{
    int ia = asint(a), ib = asint(b), ic = asint(c);
    int lo = min(ia, ib), hi = max(ia, ib);
    return asuint(max(lo, min(hi, ic)));
}

uint mul_hi_u32(uint a, uint b)
{
    uint a0 = a & 0xffffu, a1 = a >> 16u;
    uint b0 = b & 0xffffu, b1 = b >> 16u;
    uint p00 = a0 * b0, p01 = a0 * b1, p10 = a1 * b0, p11 = a1 * b1;
    uint mid = (p00 >> 16u) + (p01 & 0xffffu) + (p10 & 0xffffu);
    return p11 + (p01 >> 16u) + (p10 >> 16u) + (mid >> 16u);
}

// ---------------------------------------------------------------------------------------------------
// Shared shader helpers.

float3 decode_oct_normal(float3 rgb)
{
    uint b0 = uint(255.0f * rgb.x);
    uint b1 = uint(255.0f * rgb.y);
    uint b2 = uint(255.0f * rgb.z);
    uint lo = (b1 << 8u) | b0;
    uint hi = (b2 << 16u) | lo;
    float ox = mad(0.000488400517f, float(lo & 0xfffu), -1.0f);
    float oy = mad(0.000488400517f, float(bfe_u32(hi, 12u, 12u)), -1.0f);
    float oz = (1.0f - abs(ox)) - abs(oy);
    float fold = saturate(-oz);
    float ny = ((0.0f <= oy) ? -fold : fold) + oy;
    float nx = ((0.0f <= ox) ? -fold : fold) + ox;
    float len2 = mad(oz, oz, mad(nx, nx, mul_legacy(ny, ny)));
    float inv_len = rsqrt(len2);
    return float3(mul_legacy(nx, inv_len), mul_legacy(ny, inv_len), mul_legacy(inv_len, oz));
}

float decode_hi_nibble_norm(float x)
{
    uint q = bfe_u32(uint(255.0f * x), 4u, 4u);
    return 0.0666666701f * float(q & 0xffu);
}

float3 normalize_yxz(float x, float y, float z)
{
    float len2 = mad(z, z, mad(x, x, mul_legacy(y, y)));
    float inv = rsqrt(len2);
    return float3(mul_legacy(inv, x), mul_legacy(inv, y), mul_legacy(inv, z));
}

float cascade_z_edge(float z, float xy_max, bool use_z)
{
    if (!use_z)
        return xy_max;
    float e = 5.00000048f * max_zero(abs(z - 0.5f) - 0.4f);
    return max(e, xy_max);
}

float eval_contact_step(
    float samp,
    float ray_z,
    float cur_step_t,
    float thick_scale,
    float s55_zbias,
    float neg_opacity,
    float pos_opacity,
    float neg_rel_bias,
    float pos_rel_bias,
    bool is_tail,
    bool allow_pos_tail,
    bool use_rel_test)
{
    bool is_neg = (0.0f > samp);
    float depth_abs = asfloat(0x7fffffffu & asuint(samp));
    float opacity;
    if (!is_tail)
    {
        opacity = is_neg ? neg_opacity : pos_opacity;
    }
    else
    {
        opacity = is_neg ? neg_opacity : (allow_pos_tail ? pos_opacity : 0.0f);
    }

    if (use_rel_test)
    {
        float k_one = s55_zbias + 1.0f;
        float rel_bias = is_neg ? neg_rel_bias : pos_rel_bias;
        float d_samp = k_one - depth_abs;
        float d_ray = k_one - ray_z;
        if (d_ray < mul_legacy(rel_bias, d_samp))
        {
            float s_wt = (depth_abs < ray_z) ? 0.0f : -1.0f;
            return mad(opacity, s_wt, 1.0f);
        }
        return 1.0f;
    }
    else
    {
        float half_w = mul_legacy(thick_scale, cur_step_t);
        float diff = (ray_z + half_w) - depth_abs;
        return (abs(diff) < half_w) ? (1.0f - opacity) : 1.0f;
    }
}

[WaveSize(32)]
[numthreads(256, 1, 1)]
void main(uint3 group_id : SV_GroupID, uint gi : SV_GroupIndex)
{
    // Unpack 2-bit 4-byte raw alignment biases from ud[1].z (USER_PROMOTED_SRV_SHIFTS).
    uint shifts   = ud[1].z;
    uint sh_t128  = (shifts & 3u) << 2u;
    uint sh_t129  = shifts & 12u;
    uint sh_t130  = (shifts >> 2u) & 12u;
    uint sh_t131  = (shifts >> 4u) & 12u;
    uint sh_t0    = (shifts >> 28u) & 12u;
    uint sh_t1    = (shifts >> 26u) & 12u;
    uint sh_t2    = (shifts >> 24u) & 12u;
    uint sh_t3    = (shifts >> 22u) & 12u;
    uint sh_t4    = (shifts >> 20u) & 12u;

    // Clear console-wave64 exchange flags before Barrier 1.
    if (gi < 16u)
        wave_flags[gi] = 0u;
    GroupMemoryBarrierWithGroupSync();

    // Load tile metadata once per Wave32 and broadcast uniformly (9-bit wide-tile layout).
    uint tile = 0u;
    if (WaveIsFirstLane())
    {
        uint group = group_id.x + ud[1].w;
        uint k = (cb135[0].x & 31u) << 3u;
        uint base_idx = t4.Load(k + sh_t4);
        tile = u0[min(base_idx + group, MAX_INDEX)];
    }
    tile = WaveReadLaneFirst(tile);
    uint tile_x     = (tile & 0x1ffu) << 4u;
    uint tile_y     = ((tile >> 9u) & 0xffu) << 4u;
    uint tile_flags = (tile >> 16u) | 1u;

    // Hoist wave-uniform target dimensions, light direction, and filter parameters.
    float4 target_dims = t128.Load<float4>(68u + sh_t128);
    float target_w = target_dims.x;
    float target_h = target_dims.y;
    float inv_w    = target_dims.z;
    float inv_h    = target_dims.w;

    float3 light_dir = t130.Load<float3>(272u + sh_t130);

    float c_e0_80_0 = asfloat(cb129[5].x);
    float c_e0_80_1 = asfloat(cb129[5].y);
    float c_e0_80_2 = asfloat(cb129[5].z);
    float c_e0_80_4 = asfloat(cb129[6].x);
    float c_e0_80_5 = asfloat(cb129[6].y);
    float c_e0_80_6 = asfloat(cb129[6].z);
    float c_e0_80_7 = asfloat(cb129[6].w);
    float p336_2    = asfloat(cb129[21].z);
    float p336_3    = asfloat(cb129[21].w);
    float pcss_vscale = 0.25f * p336_3;

    bool tile_no_ao    = ((tile_flags & 0x2004u) == 0u);
    bool tile_no_cloud = ((tile_flags & 0x8u) == 0u);
    bool csm_enabled   = (cb129[3].w != 0u);
    uint frame_id      = t129.Load(1520u + sh_t129);
    float s55_zbias    = asfloat(cb128[3].w);

    uint px = tile_x + (gi & 15u);
    uint py = tile_y + (gi >> 4u);
    bool in_bounds = (target_w > float(px)) && (target_h > float(py));

    // ---- Cross-barrier state (minimized to keep VGPR count low) ----
    // state_flags bits:
    //   0: enter_shadow   1: is_path_b      2: has_ent_f0    3: lit_side_m8
    //   4: is_c3          5: used_pcss      6: do_contact    7: cs_use_rel_test
    //   8: cs_mode1       9: cs_allow_pos  10: has_sub_m0   11: st_b3
    //  12: st_lo1        13: st_b6         14: mat_cs_ok    15: st_lo_ne5
    //  16: st_lo_fade    17: flag_m78      18: flag_s89     19: has_coarse_sm
    uint state_flags = 0u;
    bool alpha_hit_a = false;
    bool alpha_hit_b = false;

    float  out_v8 = 0.0f;
    float3 out_rgb = float3(0.0f, 0.0f, 0.0f);

    // Carried across Barrier 2 (for PCSS + AO + contact-shadow setup).
    float3 norm = float3(0.0f, 0.0f, 0.0f);
    float3 geo_n = float3(0.0f, 0.0f, 0.0f);
    float3 pos_v = float3(0.0f, 0.0f, 0.0f);
    float  lin_z = 0.0f, z_eval = 0.0f;
    float  uv_x = 0.0f, uv_y = 0.0f;
    float  jitter = 0.0f, j_sin = 0.0f, j_cos = 0.0f;
    float  sm_u = 0.0f, sm_v = 0.0f, sm_z = 0.0f;
    float  cas_z_scale = 0.0f, b_lo = 0.0f;
    float  pen_r = 0.0f, pcss_z_mul = 0.0f, pcss_blend = 0.0f;
    float  cascade_fade_v25 = 0.0f, fade_add = 0.0f;

    // ===============================================================================================
    // PHASE 1: G-buffer, normal/material decode, cloud/atmosphere, cascade setup & alpha check
    // ===============================================================================================
    if (in_bounds)
    {
        float px_f = float(int(px));
        float py_f = float(int(py));
        uint  px_u = uint(px_f);
        uint  py_u = uint(py_f);
        uv_x = mul_legacy(inv_w, px_f + 0.5f);
        uv_y = mul_legacy(inv_h, py_f + 0.5f);
        float ndc_x = mad(uv_x,  2.0f, -1.0f);
        float ndc_y = mad(uv_y, -2.0f,  1.0f);

        float s68 = asfloat(cb129[2].x);
        float s69 = asfloat(cb129[2].y);
        float s70 = asfloat(cb129[2].z);
        float s71 = asfloat(cb129[2].w);

        float3 s_cam = asfloat(cb128[2].xyz);
        float2 jit   = asfloat(cb128[4].xy);
        float4 m0    = asfloat(cb128[0]);
        float4 m1    = asfloat(cb128[1]);
        float3 l0    = asfloat(cb129[0].xyz);
        float3 l1    = asfloat(cb129[1].xyz);
        float s88_slope = t129.Load<float>(308u + sh_t129);

        int3 pix_coord = int3(px_u, py_u, 0);
        float4 gb680   = t27.Load(pix_coord);
        float  gb3c0_w = t23.Load(pix_coord).w;
        float4 gb560   = t26.Load(pix_coord);
        uint   depth_bits = asuint(t10.Load(pix_coord).x);
        uint   stencil_y  = t22.Load(pix_coord).y;
        float4 gb440   = t24.Load(pix_coord);

        // View ray and shadow-space ray.
        float rx = mul_legacy(m0.w, jit.x + ndc_x);
        float ry = mul_legacy(m1.w, jit.y + ndc_y);
        float ray_x = mad(m1.x, ry, mul_legacy(m0.x, rx)) - s_cam.x;
        float ray_y = mad(m1.y, ry, mul_legacy(m0.y, rx)) - s_cam.y;
        float ray_z = mad(m1.z, ry, mul_legacy(m0.z, rx)) - s_cam.z;

        float lray_x = mad(s68, ray_z, mad(l1.x, ray_y, mul_legacy(l0.x, ray_x)));
        float lray_y = mad(s69, ray_z, mad(l1.y, ray_y, mul_legacy(l0.y, ray_x)));
        float lray_z = mad(s70, ray_z, mad(l1.z, ray_y, mul_legacy(l0.z, ray_x)));

        norm = decode_oct_normal(gb680.yzw);
        float v35_rough_bias = mul_legacy(s88_slope, mul_legacy(
            mad(gb560.x, asfloat(0x40b84a12u), -2.879521f),
            abs(mad(gb560.x, 2.0f, -1.0f))));
        uint v30_entity = (uint(255.0f * gb560.w) << 8u) | uint(255.0f * gb560.z);
        uint mat_id     = uint(255.0f * gb3c0_w) & 0x1fu;
        uint mat_flags  = MAT_FLAGS[mat_id];
        float depth_abs = asfloat(0x7fffffffu & depth_bits);

        // Neighbor depths & geometric normal.
        float max_x_f = target_w - 1.0f;
        float max_y_f = target_h - 1.0f;
        uint  max_x_i = asuint(int(max_x_f));
        uint  max_y_i = asuint(int(max_y_f));
        float px_u_f  = float(int(px_u));
        float py_u_f  = float(int(py_u));

        uint dx_step = (px_u_f == max_x_f) ? 0xffffffffu : 1u;
        uint dy_step = (py_u_f == max_y_f) ? 0xffffffffu : 1u;
        bool flip_geo_n = (dx_step != dy_step);

        uint nx_x = med3_i32_u(dx_step + px_u, 0u, max_x_i);
        uint nx_y = med3_i32_u(py_u, 0u, max_y_i);
        uint ny_x = med3_i32_u(px_u, 0u, max_x_i);
        uint ny_y = med3_i32_u(dy_step + py_u, 0u, max_y_i);

        float d_nx = t10.Load(int3(nx_x, nx_y, 0)).x;
        float d_ny = t10.Load(int3(ny_x, ny_y, 0)).x;

        float ndc_x0 = mad((px_u_f + 0.5f) * 2.0f, inv_w, -1.0f);
        float ndc_y0 = mad(-((py_u_f + 0.5f) * 2.0f), inv_h, 1.0f);
        float ndc_x1 = mad(float(int(dx_step)) * 2.0f, inv_w, ndc_x0);
        float ndc_y1 = mad(-(float(int(dy_step)) * 2.0f), inv_h, ndc_y0);

        float4 p_a0 = t128.Load<float4>(8u  + sh_t128);
        float4 p_a1 = t128.Load<float4>(24u + sh_t128);
        float3 p_a2 = t128.Load<float3>(40u + sh_t128);
        float proj_a = p_a0.x, proj_b = p_a0.y;
        float pm00 = p_a0.z, pm01 = p_a0.w, pm02 = p_a1.x;
        float pm10 = p_a1.y, pm11 = p_a1.z, pm12 = p_a1.w;
        float pm20 = p_a2.x, pm21 = p_a2.y, pm22 = p_a2.z;

        float depth_denom_base = proj_b + 1.0f;
        lin_z = mul_legacy(proj_a, 1.0f / (depth_denom_base - depth_abs));
        pos_v = float3(mul_legacy(lin_z, ray_x), mul_legacy(lin_z, ray_y), mul_legacy(lin_z, ray_z));

        float z_nx = mul_legacy(proj_a, 1.0f / (depth_denom_base - abs(d_nx)));
        float ex_x = mad(mad(pm00, ndc_x1, mad(pm01, ndc_y0, pm02)), z_nx, -pos_v.x);
        float ex_y = mad(mad(pm10, ndc_x1, mad(pm11, ndc_y0, pm12)), z_nx, -pos_v.y);
        float ex_z = mad(mad(pm20, ndc_x1, mad(ndc_y0, pm21, pm22)), z_nx, -pos_v.z);

        float z_ny = mul_legacy(proj_a, 1.0f / (depth_denom_base - abs(d_ny)));
        float ey_x = mad(mad(pm00, ndc_x0, mad(pm01, ndc_y1, pm02)), z_ny, -pos_v.x);
        float ey_y = mad(mad(pm10, ndc_x0, mad(pm11, ndc_y1, pm12)), z_ny, -pos_v.y);
        float ey_z = mad(mad(pm20, ndc_x0, mad(ndc_y1, pm21, pm22)), z_ny, -pos_v.z);

        float cx = mad(ey_y, ex_z, -mul_legacy(ey_z, ex_y));
        float cy = mad(ey_z, ex_x, -mul_legacy(ey_x, ex_z));
        float cz = mad(ey_x, ex_y, -mul_legacy(ey_y, ex_x));

        float c_inv = mul_legacy(rsqrt(mad(cz, cz, mad(cx, cx, mul_legacy(cy, cy)))), flip_geo_n ? -1.0f : 1.0f);
        float gn_x0 = mul_legacy(c_inv, cx);
        float gn_y0 = mul_legacy(c_inv, cy);
        float gn_z0 = mul_legacy(c_inv, cz);
        float gn_inv2 = rsqrt(mad(gn_z0, gn_z0, mad(gn_x0, gn_x0, mul_legacy(gn_y0, gn_y0))));
        geo_n = float3(mul_legacy(gn_x0, gn_inv2), mul_legacy(gn_y0, gn_inv2), mul_legacy(gn_z0, gn_inv2));

        float v36_rough = 1.0f - gb680.x;
        float v38_sub   = gb440.w;

        // Material-flag tweaks & overlay/decal normal decode.
        if ((mat_flags & 0x80u) == 0u)
        {
            if ((mat_flags & 0x2400u) == 0u)
            {
                float v3_out = 0.0f;
                if ((mat_flags & 0x5u) == 0x5u)
                {
                    v3_out = 0.0f;
                }
                else if ((mat_flags & 0x8001u) == 0x8001u || (mat_flags & 0x3u) == 0x3u || (mat_flags & 0x1001u) == 0x1001u)
                {
                    v3_out = 0.0f;
                }
                else if ((mat_flags & 0xcu) == 0xcu)
                {
                    if (0.0f < gb440.w) mat_flags |= 0x10u;
                    v3_out = v38_sub;
                }
                else if ((mat_flags & 0xau) == 0xau)
                {
                    if (0.0f < gb440.w) mat_flags |= 0x10u;
                    v3_out = v38_sub;
                }
                else if ((mat_flags & 0x8040u) == 0x8040u)
                {
                    v3_out = 0.0f;
                }
                else if ((mat_flags & 0x1000u) == 0u)
                {
                    if ((mat_flags & 0x10u) == 0u)
                    {
                        if ((mat_flags & 0x4201u) == 0u && mat_flags != 0u && 0.0f < gb440.w)
                        {
                            v3_out = gb440.w;
                            mat_flags |= 0x10u;
                        }
                        else
                        {
                            v3_out = 0.0f;
                        }
                    }
                    else
                    {
                        if (mat_id == 0x1bu)
                            v38_sub = decode_hi_nibble_norm(gb440.w);
                        v3_out = v38_sub;
                    }
                }
                else
                {
                    if ((mat_flags & 0x20010u) == 0x20010u)
                        v3_out = decode_hi_nibble_norm(gb440.w);
                    else
                        v3_out = 0.0f;
                }
                v38_sub = v3_out;
            }
            else
            {
                uint lin_idx = uint(mad(target_w, float(py_u), float(px_u)));
                uint mask_bit = (1u << (lin_idx & 31u)) & t20.Load(min(lin_idx >> 5u, MAX_INDEX));
                float4 gb480 = t25.Load(pix_coord);
                float4 gb740 = t28.Load(pix_coord);

                float3 ov_n = decode_oct_normal(gb480.xyz);
                float  ov_w = 1.0f - gb480.w;
                float  blend_w = 0.0f;
                uint   apply_ov = 0u;
                float  v3_out = 0.0f;

                if ((mat_flags & 0x2000u) == 0u)
                {
                    if (((mat_flags >> 10u) & 1u) == 1u)
                    {
                        apply_ov = bfe_u32(uint(255.0f * gb560.x), 6u, 1u);
                        uint b740_y = uint(255.0f * gb740.y);
                        uint b740_x = uint(255.0f * gb740.x);
                        uint frame_idx = ((b740_y << 8u) & 0x700u) | b740_x;
                        float det_mask = ((b740_y & 8u) == 0u) ? gb740.z : 0.0f;

                        float3 fn_base = float3(0.0f, 0.0f, 1.0f);
                        float3 ft_vec  = float3(1.0f, 0.0f, 0.0f);
                        float3 fb_vec  = float3(0.0f, 0.0f, 0.0f);
                        float3 pert_n  = norm;

                        if (frame_idx != 0x7ffu)
                        {
                            float3 f0 = t1.Load<float3>(raw_addr(frame_idx * STRIDE_T1, sh_t1));
                            fn_base   = t1.Load<float3>(raw_addr(frame_idx * STRIDE_T1 + 12u, sh_t1));

                            float d01 = mad(f0.z, fn_base.z, mad(f0.x, fn_base.x, mul_legacy(f0.y, fn_base.y)));
                            float tx = mad(fn_base.x, -d01, f0.x);
                            float ty = mad(fn_base.y, -d01, f0.y);
                            float tz = mad(fn_base.z, -d01, f0.z);
                            float t_inv = rsqrt(mad(tz, tz, mad(tx, tx, mul_legacy(ty, ty))));
                            ft_vec = float3(mul_legacy(tx, t_inv), mul_legacy(ty, t_inv), mul_legacy(tz, t_inv));

                            float bx = mad(fn_base.z, f0.y, -mul_legacy(fn_base.y, f0.z));
                            float by = mad(fn_base.x, f0.z, -mul_legacy(fn_base.z, f0.x));
                            float bz = mad(fn_base.y, f0.x, -mul_legacy(fn_base.x, f0.y));
                            float b_inv = rsqrt(mad(bz, bz, mad(bx, bx, mul_legacy(by, by))));
                            fb_vec = float3(mul_legacy(bx, b_inv), mul_legacy(by, b_inv), mul_legacy(bz, b_inv));

                            if (1.0f > gb740.z)
                            {
                                float det_amp  = asfloat(cb132[3].z);
                                float det_freq = asfloat(cb132[3].w);
                                float det_w    = 1.0f - gb740.z;
                                float2 det_uv  = float2(mul_legacy(det_freq, gb440.y), mul_legacy(det_freq, gb440.z));
                                float2 det_s   = t21.SampleLevel(s0, det_uv, 0.0f).xy;
                                float dnx = mul_legacy(det_amp, mad(det_s.x, 2.0f, -1.0f));
                                float dny = mul_legacy(det_amp, mad(det_s.y, 2.0f, -1.0f));
                                float px_p = mad(dnx, ft_vec.x, mul_legacy(dny, fb_vec.x));
                                float py_p = mad(dnx, ft_vec.y, mul_legacy(dny, fb_vec.y));
                                float pz_p = mad(dnx, ft_vec.z, mul_legacy(dny, fb_vec.z));
                                float rx_p = mad(px_p, det_w, norm.x);
                                float ry_p = mad(py_p, det_w, norm.y);
                                float rz_p = mad(pz_p, det_w, norm.z);
                                float rp_inv = rsqrt(mad(rz_p, rz_p, mad(rx_p, rx_p, mul_legacy(ry_p, ry_p))));
                                pert_n = float3(mul_legacy(rx_p, rp_inv), mul_legacy(ry_p, rp_inv), mul_legacy(rz_p, rp_inv));
                            }
                        }

                        ov_n = normalize_yxz(
                            mad(ov_n.x - pert_n.x, ov_w, pert_n.x),
                            mad(ov_n.y - pert_n.y, ov_w, pert_n.y),
                            mad(ov_n.z - pert_n.z, ov_w, pert_n.z));

                        uint new_flags = mat_flags | 0x1u;
                        if (frame_idx != 0x7ffu && 0.0196078438f < det_mask)
                        {
                            float uy = mad(gb440.z, 2.0f, -1.0f);
                            float ux = mad(gb440.y, 2.0f, -1.0f);
                            float p0 = asfloat(cb132[5].x);
                            float p1 = asfloat(cb132[5].y);
                            float p2 = asfloat(cb132[5].z);
                            float p_r = asfloat(cb132[4].x);
                            new_flags = mat_flags | 0x805u;

                            float mag = sqrt(mad(ux, ux, mul_legacy(uy, uy)));
                            float pw = exp2(mul_legacy(p2, log2(saturate(mul_legacy(p0, mag)))));
                            float wx = mad(fb_vec.x, uy, mul_legacy(ft_vec.x, ux));
                            float wy = mad(fb_vec.y, uy, mul_legacy(ft_vec.y, ux));
                            float wz = mad(fb_vec.z, uy, mul_legacy(ft_vec.z, ux));
                            float winv = rsqrt(mad(wz, wz, mad(wx, wx, mul_legacy(wy, wy))));

                            float dx_b = mad(-wx, winv, -fn_base.x);
                            float dy_b = mad(-wy, winv, -fn_base.y);
                            float dz_b = mad(-wz, winv, -fn_base.z);
                            float bx_f = mad(-pw, mul_legacy(p1, dx_b), mad(p1, dx_b, fn_base.x));
                            float by_f = mad(-pw, mul_legacy(p1, dy_b), mad(p1, dy_b, fn_base.y));
                            float bz_f = mad(-pw, mul_legacy(p1, dz_b), mad(p1, dz_b, fn_base.z));
                            v36_rough = p_r;

                            float binv = rsqrt(mad(bz_f, bz_f, mad(bx_f, bx_f, mul_legacy(by_f, by_f))));
                            float nx_m = mad(mad(bx_f, binv, -norm.x), det_mask, norm.x);
                            float ny_m = mad(mad(by_f, binv, -norm.y), det_mask, norm.y);
                            float nz_m = mad(mad(bz_f, binv, -norm.z), det_mask, norm.z);
                            float ninv = rsqrt(mad(nz_m, nz_m, mad(nx_m, nx_m, mul_legacy(ny_m, ny_m))));
                            norm = float3(mul_legacy(nx_m, ninv), mul_legacy(ny_m, ninv), mul_legacy(nz_m, ninv));
                        }
                        mat_flags = new_flags;
                        blend_w = ov_w;
                        v35_rough_bias = 0.0f;
                    }
                    v3_out = 0.0f;
                }
                else
                {
                    mat_flags |= 0x10u;
                    uint b_test = (uint(255.0f * gb740.x) & 0x80u) | mask_bit;
                    if (b_test != 0u)
                        apply_ov = bfe_u32(uint(255.0f * gb560.x), 6u, 1u);
                    if (mask_bit != 0u)
                    {
                        blend_w = ov_w;
                        ov_n = normalize_yxz(
                            mad(ov_w, ov_n.x - norm.x, norm.x),
                            mad(ov_w, ov_n.y - norm.y, norm.y),
                            mad(ov_w, ov_n.z - norm.z, norm.z));
                    }
                    v35_rough_bias = 0.0f;
                    v3_out = gb740.w;
                }

                if ((((mat_flags & 0x400u) | mask_bit) != 0u) && (apply_ov != 0u))
                {
                    norm = normalize_yxz(
                        mad(blend_w, ov_n.x - norm.x, norm.x),
                        mad(blend_w, ov_n.y - norm.y, norm.y),
                        mad(blend_w, ov_n.z - norm.z, norm.z));
                }
                v38_sub = v3_out;
            }
        }

        uint stencil_lo = stencil_y & 7u;
        if (stencil_lo != 7u)
        {
            bool is_path_b = (mat_flags & 0x490u) != 0u;
            bool enter_shadow = is_path_b;
            if (!is_path_b)
            {
                float ndotl = mad(-norm.z, light_dir.z, mad(norm.x, -light_dir.x, -mul_legacy(light_dir.y, norm.y)));
                enter_shadow = (0.0f <= (0.01f + ndotl));
            }

            if (enter_shadow)
            {
                out_v8 = 1.0f;
                state_flags |= 1u | (is_path_b ? 2u : 0u);

                z_eval = lin_z;
                if ((0.0f == v36_rough) && (((mat_flags >> 6u) & 1u) == 1u))
                {
                    float alt_d = t13.Load(pix_coord).x;
                    z_eval = mul_legacy(proj_a, 1.0f / (depth_denom_base - alt_d));
                }

                uint cb120_280 = cb128[17].z;
                if (((cb120_280 >> 1u) & 1u) == 1u) state_flags |= (1u << 17u);
                if ((cb120_280 & 2u) != 0u)         state_flags |= (1u << 18u);
                if (cb128[18].y != 0u)              state_flags |= (1u << 19u);

                // Pack stencil & mat flags needed after Barrier 2.
                if (0.0f < v38_sub)                                     state_flags |= (1u << 10u);
                if (((stencil_y >> 3u) & 1u) == 1u)                     state_flags |= (1u << 11u);
                if ((stencil_y & 3u) == 1u)                             state_flags |= (1u << 12u);
                if (((stencil_y >> 6u) & 1u) == 1u)                     state_flags |= (1u << 13u);
                if ((mat_flags & 0xc20u) == 0u)                         state_flags |= (1u << 14u);
                if (stencil_lo != 5u)                                   state_flags |= (1u << 15u);
                if (((stencil_lo + 0xfffffffdu) > 1u))                  state_flags |= (1u << 16u);

                float3 cam_pos = asfloat(cb128[3].xyz);
                float3 world_pos = float3(
                    mad(z_eval, ray_x, cam_pos.x),
                    mad(z_eval, ray_y, cam_pos.y),
                    mad(z_eval, ray_z, cam_pos.z));

                // Cloud / terrain macro shadow.
                if (!tile_no_cloud)
                {
                    float2 cl_p = t131.Load<float2>(580u + sh_t131);
                    float4 cm0 = asfloat(cb129[33]);
                    float4 cm1 = asfloat(cb129[34]);
                    float4 cm2 = asfloat(cb129[35]);

                    float cl_u = cm0.w + mad(cm0.z, world_pos.z, mad(cm0.y, world_pos.y, mul_legacy(cm0.x, world_pos.x)));
                    float cl_v = cm1.w + mad(cm1.z, world_pos.z, mad(cm1.y, world_pos.y, mul_legacy(cm1.x, world_pos.x)));
                    float cl_z = cm2.w + mad(cm2.z, world_pos.z, mad(cm2.y, world_pos.y, mul_legacy(cm2.x, world_pos.x)));

                    float au = abs(mad(cl_u, 2.0f, -1.0f));
                    float av = abs(mad(cl_v, 2.0f, -1.0f));
                    float3 cs = float3(0.0f, 0.0f, 0.0f);
                    float edge_fade = 1.0f;
                    if (au <= 1.0f && av <= 1.0f)
                    {
                        cs = t15.SampleLevel(s1, float2(cl_u, cl_v), 1.0f).xyz;
                        edge_fade = saturate(10.0f * (max(au, av) - 0.9f));
                    }
                    float cl_d = min(cs.z, max_zero(mad(cs.y, cl_z, -cs.x)));
                    float cl_vis = saturate(exp2(-1.442695f * cl_d) + cl_p.y);
                    out_v8 = mad(cl_p.x - cl_vis, edge_fade, cl_vis);
                }

                // Blue noise & per-entity shadow flags.
                uint pix_ix = uint(int(px_f));
                uint pix_iy = uint(int(py_f));
                float3 lpos = float3(mul_legacy(z_eval, lray_x), mul_legacy(z_eval, lray_y), mul_legacy(z_eval, lray_z));

                float bn_raw = t17.Load(int4(pix_ix & 63u, pix_iy & 63u, 0, 0)).x;
                jitter = fract_safe(mad(0.618034f, float(frame_id & 0x3fu), bn_raw));
                float turn = jitter - trunc(jitter);
                j_sin = sin_turns(turn);
                j_cos = cos_turns(turn);

                uint ent_f0 = 0u, ent_f1 = 0u;
                if ((0.0f < v38_sub) && (stencil_lo == 0u))
                {
                    uint e_idx = t3.Load(raw_addr(v30_entity * STRIDE_T3 + 12u, sh_t3)) >> 16u;
                    uint e_w   = t0.Load(raw_addr(e_idx * STRIDE_T0 + 24u, sh_t0));
                    ent_f0 = bfe_u32(e_w, 20u, 1u);
                    ent_f1 = ((e_w & 0x300000u) == 0x200000u) ? 1u : 0u;
                }
                if (ent_f0 != 0u) state_flags |= 4u;

                if (csm_enabled)
                {
                    bool use_cascade_fade = (cb129[8].z != 0u);
                    float cascade_cnt_f   = asfloat(cb129[8].w);
                    bool use_z_metric     = (cb129[28].y != 0u);

                    // Slope-based receiver bias.
                    float ndotv = mad(-norm.z, ray_z, mad(norm.x, -ray_x, -mul_legacy(norm.y, ray_y)));
                    float s88_half_neg = mul_legacy(s88_slope, -0.5f);
                    float s88_half_pos = mul_legacy(s88_slope,  0.5f);
                    float cl_bias   = med3_f32(mul_legacy(ndotv, v35_rough_bias), s88_half_neg, s88_half_pos);
                    float base_bias = (mat_id != 6u) ? (min(abs(v35_rough_bias), s88_half_pos) * 0.5f) : 0.0f;
                    float recv_bias = mad(1.5f, abs(cl_bias), base_bias);

                    float p336_0 = asfloat(cb129[21].x);
                    float thr_base = mad(-s71, jitter, 0.5f);
                    float c0_thr = mad(c_e0_80_4, -p336_2, thr_base);
                    float c1_thr = mad(c_e0_80_5, -p336_2, thr_base);
                    float c2_thr = mad(c_e0_80_6, -p336_2, thr_base);

                    // Cascade 0..3 projected coords and containment metrics.
                    float3 c0_p = mad(asfloat(cb129[9].xyz),  lpos, asfloat(cb129[13].xyz));
                    float c0_m = cascade_z_edge(c0_p.z, max(abs(c0_p.x), abs(c0_p.y)), use_z_metric);

                    uint cas_mask = 8u;
                    if (c0_m < c0_thr)
                    {
                        uint allow_c0 = 0xffffffffu;
                        if (t129.Load(1324u + sh_t129) != 0x3f800000u)
                        {
                            uint bit_idx = uint(target_w) * pix_iy + pix_ix;
                            uint word = t2.Load(raw_addr((bit_idx >> 5u) * STRIDE_T2, sh_t2));
                            allow_c0 = ((word & (1u << (bit_idx & 31u))) != 0u) ? 0xffffffffu : 0u;
                        }
                        if (allow_c0 == 0xffffffffu)
                            cas_mask = 9u;
                    }

                    float3 c1_p = mad(asfloat(cb129[10].xyz), lpos, asfloat(cb129[14].xyz));
                    float c1_m = cascade_z_edge(c1_p.z, max(abs(c1_p.x), abs(c1_p.y)), use_z_metric);
                    if (c1_m < c1_thr) cas_mask |= 2u;

                    float3 c2_p = mad(asfloat(cb129[11].xyz), lpos, asfloat(cb129[15].xyz));
                    float c2_m = cascade_z_edge(c2_p.z, max(abs(c2_p.x), abs(c2_p.y)), use_z_metric);
                    if (c2_m < c2_thr) cas_mask |= 4u;

                    float3 c3_p = mad(asfloat(cb129[12].xyz), lpos, asfloat(cb129[16].xyz));
                    float c3_m = cascade_z_edge(c3_p.z, max(abs(c3_p.x), abs(c3_p.y)), use_z_metric);

                    // Precompute cascade distance fade before Barrier 2 so c0_m..c3_m die early.
                    cascade_fade_v25 = 1.0f;
                    fade_add = 0.0f;
                    if (use_cascade_fade)
                    {
                        float min_m = min(1.0f, min(min(c0_m, c1_m), c2_m));
                        if (int(cascade_cnt_f) != 3)
                            min_m = min(min_m, c3_m);
                        float f_k = asfloat(0x41855556u);
                        float fa = saturate(mad(min_m, f_k, -7.0f));
                        cascade_fade_v25 = saturate(mad(min_m, f_k, -6.0f));
                        fade_add = mul_legacy(fa, fa);
                    }

                    uint cas = firstbitlow(cas_mask);
                    bool is_c0 = (cas == 0u);
                    bool is_c1 = (cas == 1u);
                    bool is_c2 = (cas == 2u);
                    bool is_c3 = (cas == 3u);
                    if (is_c3) state_flags |= 16u;
                    float cas_f = float(int(cas));

                    float3 sel_p = c0_p;
                    if (is_c1) sel_p = c1_p;
                    if (is_c2) sel_p = c2_p;
                    if (is_c3) sel_p = c3_p;

                    sm_u = 0.5f + sel_p.x;
                    sm_v = 0.25f * ((0.5f + cas_f) + sel_p.y);
                    sm_z = sel_p.z;

                    cas_z_scale = asfloat(cb129[9u + cas].z);
                    float dist_w = saturate(-0.05f * (z_eval - 35.0f));
                    float inv_cas_scale = 1.0f / mad(cas_f + cas_f, dist_w, 1.0f);
                    float inv_p336 = 1.0f / p336_0;

                    // Sample colored/alpha transmittance texture at center UV for console Wave64 test!
                    float3 tint_center = t7.SampleLevel(s1, float2(sm_u, sm_v), 0.0f).xyz;
                    bool has_tint = !((tint_center.x == 1.0f) && (tint_center.y == 1.0f) && (tint_center.z == 1.0f));
                    alpha_hit_a = has_tint && !is_path_b;
                    alpha_hit_b = has_tint &&  is_path_b;

                    float4 v_blo = asfloat(cb129[17]);
                    float4 v_bhi = asfloat(cb129[18]);
                    float4 v_bmx = asfloat(cb129[19]);
                    b_lo = v_blo.x;
                    float b_hi = v_bhi.x;
                    float b_mx = v_bmx.x;
                    if (is_c1) { b_lo = v_blo.y; b_hi = v_bhi.y; b_mx = v_bmx.y; }
                    if (is_c2) { b_lo = v_blo.z; b_hi = v_bhi.z; b_mx = v_bmx.z; }
                    if (is_c3) { b_lo = v_blo.w; b_hi = v_bhi.w; b_mx = v_bmx.w; }

                    float ndotl_pos = mad(light_dir.z, norm.z, mad(light_dir.x, norm.x, mul_legacy(light_dir.y, norm.y)));
                    bool lit_side_m8 = (0.0f < ndotl_pos);
                    if (lit_side_m8) state_flags |= 8u;
                    float slope_bias = min(mad(mul_legacy(saturate(ndotl_pos + 1.0f), inv_p336), b_hi, b_lo), b_mx);

                    sm_z = mad(-mul_legacy(inv_cas_scale, recv_bias), cas_z_scale, sm_z);
                    float bias_mul = jitter;
                    float extra_bias = b_lo;
                    if (is_c0 && (ent_f1 != 0u) && lit_side_m8)
                    {
                        float k_ang = mad(7.0f, 1.0f - abs(ndotl_pos), 2.0f);
                        bias_mul = k_ang + jitter;
                        extra_bias = mul_legacy(k_ang, b_lo);
                    }
                    sm_z = mad(-slope_bias, bias_mul, sm_z - extra_bias);

                    // Atmospheric / cloud-layer shadow attenuation.
                    float soft_att = saturate(1.33333337f * (1.0f - out_v8));
                    float3 cam_o = asfloat(cb130[12].xyz);
                    uint atm_flags = cb131[115].w;
                    float4 a116 = asfloat(cb131[116]);

                    float rel_z = world_pos.z - cam_o.z;
                    if (((atm_flags & 3u) != 0u) && (a116.w > rel_z))
                    {
                        float3 col_a = asfloat(cb131[115].xyz);
                        float3 col_b = a116.xyz;

                        if ((atm_flags & 8u) != 0u)
                        {
                            float dx_w = world_pos.x - cam_o.x;
                            float dy_w = world_pos.y - cam_o.y;
                            float4 r0 = asfloat(cb134[0]);
                            float4 r1 = asfloat(cb134[1]);

                            float bx_c = saturate(mul_legacy(abs(mad(-0.5f, r1.z, dx_w) - r1.x), 1.0f / mul_legacy(r1.z, 0.5f)));
                            float by_c = saturate(mul_legacy(abs(mad(-0.5f, r1.w, dy_w) - r1.y), 1.0f / mul_legacy(r1.w, 0.5f)));
                            float bf = saturate(5.00000048f * (max(bx_c, by_c) - 0.8f));
                            bf = mul_legacy(mul_legacy(bf, bf), mad(-2.0f, bf, 3.0f));

                            float2 uv_hi = float2(
                                mul_legacy(dx_w - r1.x, 1.0f / r1.z),
                                mad(-(dy_w - r1.y), 1.0f / r1.w, 1.0f));
                            float2 uv_lo = float2(
                                mul_legacy(dx_w - r0.x, 1.0f / r0.z),
                                mad(-(dy_w - r0.y), 1.0f / r0.w, 1.0f));

                            float4 b0 = lerp(t14.SampleLevel(s1, uv_hi, 0.0f), t12.SampleLevel(s1, uv_lo, 0.0f), bf);
                            float4 b1 = lerp(t18.SampleLevel(s1, uv_hi, 0.0f), t11.SampleLevel(s1, uv_lo, 0.0f), bf);
                            col_a = b0.xyz * b0.w;
                            col_b = b1.xyz * b1.w;
                        }
                        if ((atm_flags & 0x28u) == 0x28u)
                        {
                            col_a *= asfloat(cb131[115].xyz);
                            col_b *= a116.xyz;
                        }
                        if ((atm_flags & 0x10u) != 0u)
                        {
                            float lr = asfloat(cb131[112].w);
                            col_a = lerp(col_a, asfloat(cb131[112].xyz), lr);
                            col_b = lerp(col_b, asfloat(cb131[113].xyz), lr);
                        }
                        float sum_c = (max(col_b.y, col_a.y) + max(col_b.x, col_a.x)) + max(col_b.z, col_a.z);
                        float path_d = max_zero(mul_legacy(a116.w - rel_z, 1.0f / max(0.0001f, -s70)));
                        float ext_k = asfloat(cb129[4].w);
                        float att = 1.0f - exp2(mul_legacy(ext_k, mul_legacy(-1.442695f * sum_c, path_d)));
                        soft_att = max(soft_att, att);
                    }

                    // Penumbra radius & mask.
                    float pcss_scale = mad(c_e0_80_1, saturate(soft_att), c_e0_80_0);
                    pen_r = c_e0_80_4;
                    if (is_c1) pen_r = c_e0_80_5;
                    if (is_c2) pen_r = c_e0_80_6;
                    if (is_c3) pen_r = c_e0_80_7;

                    float4 v_pzs = asfloat(cb129[7]);
                    float pen_z_s = v_pzs.x;
                    if (is_c1) pen_z_s = v_pzs.y;
                    if (is_c2) pen_z_s = v_pzs.z;
                    if (is_c3) pen_z_s = v_pzs.w;
                    pcss_z_mul = mul_legacy(pcss_scale, pen_z_s);

                    float pen_mask = 1.0f;
                    if ((stencil_y & 8u) == 0u)
                        pen_mask = t19.Load(int3(pix_ix, pix_iy, 0)).x;

                    pcss_blend = 0.0f;
                    if (0.0f < pen_mask)
                    {
                        pen_r = mul_legacy(mad(c_e0_80_2 - 1.0f, pen_mask, 1.0f), pen_r);
                        pcss_blend = pen_mask;
                    }
                }
            }
        }
    }

    // ---- Barrier 2: Top-level convergent console-Wave64 alpha-shadow exchange ----
    uint w64 = gi >> 6u;
    if (WaveActiveAnyTrue(alpha_hit_a) && WaveIsFirstLane())
        InterlockedOr(wave_flags[w64], 1u);
    if (WaveActiveAnyTrue(alpha_hit_b) && WaveIsFirstLane())
        InterlockedOr(wave_flags[4u + w64], 1u);
    GroupMemoryBarrierWithGroupSync();

    // ===============================================================================================
    // PHASE 2: Alpha/Opaque PCSS, cascade fade, bilateral AO, contact-shadow steps 0..3 & probe
    // ===============================================================================================
    bool cs_probe_a = false;
    bool cs_probe_b = false;

    // Contact-shadow continuation state across Barrier 3 (steps 4..11).
    float cs_acc = 1.0f;
    float cs_pos_u = 0.0f, cs_pos_v = 0.0f, cs_pos_z = 0.0f;
    float cs_step_u = 0.0f, cs_step_v = 0.0f, cs_step_z = 0.0f, cs_step_t = 0.0f;
    float cs_scale = 0.0f, cs_thick_scale = 0.0f;
    float cs_neg_op = 0.0f, cs_pos_op = 0.0f, cs_neg_bias = 0.0f, cs_pos_bias = 0.0f;
    float cs_v10_fade = 0.0f, cs_v11_fade = 0.0f;

    // Hoist contact-shadow depth heap handle uniformly outside all loops.
    Texture2D<float4> contact_depth_tex = ResourceDescriptorHeap[min(cb133[33].z & 0x7ffffffu, TITLE_LIMIT)];

    if ((state_flags & 1u) != 0u)
    {
        bool is_path_b = (state_flags & 2u) != 0u;
        uint wave_slot = (is_path_b ? 4u : 0u) + w64;

        float  csm_vis = 0.0f;
        float3 csm_col = float3(1.0f, 1.0f, 1.0f);

        if (csm_enabled)
        {
            bool lit_side_m8 = (state_flags & 8u) != 0u;
            bool is_c3       = (state_flags & 16u) != 0u;
            bool has_coarse  = (state_flags & (1u << 19u)) != 0u;
            bool wave_alpha  = (wave_flags[wave_slot] != 0u);

            // 3-tap hardware PCF UVs (shared by both Alpha-PCSS and Opaque-PCSS).
            float2 pcf_uv0 = float2(mad(p336_2, j_sin + j_sin, sm_u), mad(p336_3,  0.5f   * j_cos, sm_v));
            float2 pcf_uv1 = float2(mad(p336_2, -j_cos,        sm_u), mad(p336_3,  0.25f  * j_sin, sm_v));
            float2 pcf_uv2 = float2(mad(p336_2, 0.5f * j_sin,  sm_u), mad(p336_3, -0.125f * j_cos, sm_v));

            float sm_vis;
            float3 tint = float3(1.0f, 1.0f, 1.0f);

            if (wave_alpha)
            {
                // ---- Alpha-shadow PCSS path (at least one lane in console Wave64 had non-white tint) ----
                state_flags |= 32u; // used_pcss = true
                float cmp0 = t5.SampleCmpLevelZero(s3, pcf_uv0, sm_z);
                float cmp1 = t5.SampleCmpLevelZero(s3, pcf_uv1, sm_z);
                float cmp2 = t5.SampleCmpLevelZero(s3, pcf_uv2, sm_z);
                float cmp_sum = (cmp0 + cmp1) + cmp2;
                float pcf_vis = 0.333333343f * cmp_sum;

                if (lit_side_m8 && (pcf_vis < 0.0001f))
                {
                    sm_vis = 0.0f;
                }
                else
                {
                    float r_scale = mad(pcss_blend, 0.5f, 0.5f) * 2.0f;
                    float sc_sin  = mul_legacy(pen_r, j_sin);
                    float sc_cos  = mul_legacy(pen_r, j_cos);
                    float inv_pen_r = 1.0f / pen_r;
                    float dz_scale = mul_legacy(mul_legacy(pen_r, r_scale), b_lo);
                    float sx = mul_legacy(p336_2, sc_sin);
                    float sy = mul_legacy(p336_2, sc_cos);
                    float tx = mul_legacy(sc_sin, pcss_vscale);
                    float ty = mul_legacy(sc_cos, pcss_vscale);

                    float sum_wd = 0.0f, sum_w = 0.0f;
                    float sum_wd_c = 0.0f, sum_w_c = 0.0f;
                    uint hit_mask = 0u, hit_col_mask = 0u;

                    [loop]
                    for (uint k = 0u; k < 12u; ++k)
                    {
                        float4 tap = PCSS_TAPS[k];
                        float dx = mad(tap.y, sy, tap.x * sx);
                        float dy = mad(tap.y, tx, -(tap.x * ty));
                        float2 uv_k = float2(mad(tap.z, dx, sm_u), mad(tap.z, dy, sm_v));
                        float d_s = t5.SampleLevel(s2, uv_k, 0.0f).x;
                        float d_c = t6.SampleLevel(s2, uv_k, 0.0f).x;
                        float cmp_z = mad(-tap.z, dz_scale, sm_z);

                        bool hit_s = (cmp_z > d_s);
                        bool hit_c = (cmp_z > d_c);
                        if (hit_s) hit_mask |= (1u << k);
                        if (hit_c) hit_col_mask |= (1u << k);

                        float wt_s = hit_s ? tap.w : 0.0f;
                        float wt_c = hit_c ? tap.w : 0.0f;
                        sum_wd   = mad(wt_s, d_s, sum_wd);
                        sum_w   += wt_s;
                        sum_wd_c = mad(wt_c, d_c, sum_wd_c);
                        sum_w_c += wt_c;
                    }

                    float col_sm_d = t6.SampleLevel(s2, float2(sm_u, sm_v), 0.0f).x;

                    // Opaque 12-ring PCSS visibility.
                    float avg_z = mad(1.0f / max(0.000010f, sum_w), -sum_wd, sm_z);
                    float pen = (sum_w != 0.0f) ? mul_legacy(avg_z, pcss_z_mul) : 0.0f;
                    pen = max(0.031250f, saturate(mul_legacy(pen, inv_pen_r)));
                    float pen_r2 = pen * pen;
                    float inv_pen_r2 = 1.0f / pen_r2;
                    float blend_k = mul_legacy(saturate(3.0f * pen), pcss_blend);
                    float acc_lit = lit_side_m8 ? asfloat(0x3a800000u) : (0.000325520843f * cmp_sum);

                    [loop]
                    for (uint k2 = 0u; k2 < 12u; ++k2)
                    {
                        float2 rb = PCSS_RINGS[k2];
                        float ring = saturate(rb.x + min(rb.y, pen_r2));
                        if ((hit_mask & (1u << k2)) == 0u)
                            acc_lit += ring;
                    }

                    float vis = mul_legacy(acc_lit, inv_pen_r2);
                    if (lit_side_m8) vis = mul_legacy(vis, pcf_vis);
                    float vis2 = vis * vis;
                    float sm_v2 = mad(vis, -2.0f, 3.0f);
                    sm_vis = mad(blend_k, mad(vis2, sm_v2, -vis2), vis2);

                    // Colored 6-tap PCSS transmittance.
                    float3 center_tint = float3(1.0f, 1.0f, 1.0f);
                    if (sm_z > col_sm_d)
                    {
                        float3 tc0 = t7.SampleLevel(s1, pcf_uv0, sm_z).xyz;
                        float3 tc1 = t7.SampleLevel(s1, pcf_uv1, sm_z).xyz;
                        float3 tc2 = t7.SampleLevel(s1, pcf_uv2, sm_z).xyz;
                        float3 avg3 = mad(0.333333343f, (tc0 + tc1) + tc2, -1.0f);
                        center_tint = mad(avg3, pcf_vis, 1.0f);
                    }

                    float avg_z_c = mad(1.0f / max(0.000010f, sum_w_c), -sum_wd_c, sm_z);
                    float pen_c = (sum_w_c != 0.0f) ? mul_legacy(avg_z_c, pcss_z_mul) : 0.0f;
                    pen_c = max(0.031250f, saturate(mul_legacy(pen_c, inv_pen_r)));
                    float pen_c_r2 = pen_c * pen_c;
                    float inv_pen_c_r2 = 1.0f / pen_c_r2;

                    float3 acc_rgb = 0.0009765625f * center_tint;
                    [loop]
                    for (uint kc = 0u; kc < 6u; ++kc)
                    {
                        float2 rb = COLOR_RINGS[kc];
                        float ring = saturate(rb.x + min(rb.y, pen_c_r2));
                        if (((hit_col_mask & (1u << kc)) != 0u) && (ring > 0.0f))
                        {
                            float3 ctap = COLOR_TAPS[kc];
                            float dx = mad(ctap.y, sy, ctap.x * sx);
                            float dy = mad(ctap.y, tx, -(ctap.x * ty));
                            float2 uv_c = float2(mad(ctap.z, dx, sm_u), mad(ctap.z, dy, sm_v));
                            acc_rgb += ring * t7.SampleLevel(s2, uv_c, 0.0f).xyz;
                        }
                        else
                        {
                            acc_rgb += ring;
                        }
                    }
                    tint = acc_rgb * inv_pen_c_r2;
                }
            }
            else
            {
                // ---- Opaque fast path (all 64 lanes in console Wave64 had white transmittance) ----
                bool skip_pcss = is_c3 || (2.0f > pen_r);
                if (has_coarse && !skip_pcss)
                {
                    float2 coarse_d = t16.SampleLevel(s2, float2(sm_u, sm_v), 0.0f).xy;
                    float dz_c = mul_legacy(sm_z - coarse_d.x, pcss_z_mul);
                    float hi_c = mad(0.5f, cas_z_scale, coarse_d.y);
                    if ((!(2.0f < dz_c)) || (sm_z > hi_c))
                        skip_pcss = true;
                }

                float cmp0 = t5.SampleCmpLevelZero(s3, pcf_uv0, sm_z);
                float cmp1 = t5.SampleCmpLevelZero(s3, pcf_uv1, sm_z);
                float cmp2 = t5.SampleCmpLevelZero(s3, pcf_uv2, sm_z);
                float cmp_sum = (cmp0 + cmp1) + cmp2;
                sm_vis = 0.333333343f * cmp_sum;

                if (!skip_pcss)
                {
                    state_flags |= 32u; // used_pcss = true
                    float pcss_out = 0.0f;
                    if (!lit_side_m8 || (0.0001f <= sm_vis))
                    {
                        float r_scale = mad(pcss_blend, 0.5f, 0.5f) * 2.0f;
                        float sc_sin  = mul_legacy(pen_r, j_sin);
                        float sc_cos  = mul_legacy(pen_r, j_cos);
                        float inv_pen_r = 1.0f / pen_r;
                        float dz_scale = mul_legacy(mul_legacy(pen_r, r_scale), b_lo);
                        float sx = mul_legacy(p336_2, sc_sin);
                        float sy = mul_legacy(p336_2, sc_cos);
                        float tx = mul_legacy(sc_sin, pcss_vscale);
                        float ty = mul_legacy(sc_cos, pcss_vscale);

                        float sum_wd = 0.0f, sum_w = 0.0f;
                        uint hit_mask = 0u;

                        [loop]
                        for (uint k = 0u; k < 12u; ++k)
                        {
                            float4 tap = PCSS_TAPS[k];
                            float dx = mad(tap.y, sy, tap.x * sx);
                            float dy = mad(tap.y, tx, -(tap.x * ty));
                            float d_s = t5.SampleLevel(s2, float2(mad(tap.z, dx, sm_u), mad(tap.z, dy, sm_v)), 0.0f).x;
                            float cmp_z = mad(-tap.z, dz_scale, sm_z);
                            bool hit = (cmp_z > d_s);
                            if (hit) hit_mask |= (1u << k);
                            float wt = hit ? tap.w : 0.0f;
                            sum_wd = mad(wt, d_s, sum_wd);
                            sum_w += wt;
                        }

                        float avg_z = mad(1.0f / max(0.000010f, sum_w), -sum_wd, sm_z);
                        float pen = (sum_w != 0.0f) ? mul_legacy(avg_z, pcss_z_mul) : 0.0f;
                        pen = max(0.031250f, saturate(mul_legacy(pen, inv_pen_r)));
                        float pen_r2 = pen * pen;
                        float inv_pen_r2 = 1.0f / pen_r2;
                        float blend_k = mul_legacy(saturate(3.0f * pen), pcss_blend);
                        float acc_lit = lit_side_m8 ? asfloat(0x3a800000u) : (0.000325520843f * cmp_sum);

                        [loop]
                        for (uint k2 = 0u; k2 < 12u; ++k2)
                        {
                            float2 rb = PCSS_RINGS[k2];
                            float ring = saturate(rb.x + min(rb.y, pen_r2));
                            if ((hit_mask & (1u << k2)) == 0u)
                                acc_lit += ring;
                        }

                        float vis = mul_legacy(acc_lit, inv_pen_r2);
                        if (lit_side_m8) vis = mul_legacy(vis, sm_vis);
                        float vis2 = vis * vis;
                        float sm_v2 = mad(vis, -2.0f, 3.0f);
                        pcss_out = mad(blend_k, mad(vis2, sm_v2, -vis2), vis2);
                    }
                    sm_vis = pcss_out;
                }
            }

            // Apply precomputed cascade distance fade.
            float vis_f = saturate(fade_add + sm_vis);
            float vis_s = saturate(fade_add + 1.0f);
            csm_col = saturate(fade_add + tint);
            csm_vis = mul_legacy(vis_s, vis_f);
        }

        out_rgb = csm_col;

        // Per-entity smoothstep modulation.
        if ((state_flags & 4u) != 0u)
        {
            float ndl = mad(light_dir.z, norm.z, mad(light_dir.x, norm.x, mul_legacy(light_dir.y, norm.y)));
            float t_s = saturate(5.0f * ndl);
            float t_ss = saturate(mad(-(t_s * t_s), mad(-2.0f, t_s, 3.0f), 1.0f));
            csm_vis = mul_legacy(t_ss, csm_vis);
        }

        out_v8 = (0.0001f < csm_vis) ? mul_legacy(csm_vis, out_v8) : csm_vis;

        // Half-res bilateral shadow/AO blend & contact-shadow steps 0..3.
        if (0.0001f < out_v8)
        {
            float inv_fade = 1.0f - cascade_fade_v25;
            float vis_check = out_v8;

            if (!tile_no_ao)
            {
                bool flag_m78 = (state_flags & (1u << 17u)) != 0u;
                bool flag_s89 = (state_flags & (1u << 18u)) != 0u;
                float ao_base = flag_m78 ? 0.0f : inv_fade;
                if (!flag_s89)
                {
                    uint2 jit_xy = t129.Load2(1532u + sh_t129);
                    float jx_raw = 0.333333343f * float(jit_xy.x + px);
                    float jy_raw = 0.333333343f * float(jit_xy.y + py);
                    float jx_f = fract_safe(jx_raw);
                    float jx_s = (jx_raw >= -jx_raw) ? jx_f : -jx_f;
                    float jy_f = fract_safe(jy_raw);
                    float jy_s = (jy_raw >= -jy_raw) ? jy_f : -jy_f;
                    uint pat_idx = frame_id + uint(int(mad(9.0f, jy_s, 3.0f * jx_s)));
                    uint q9 = mul_hi_u32(0x38e38e39u, pat_idx) >> 1u;
                    uint rem9 = pat_idx - ((q9 << 3u) + q9);

                    float ang_v = asfloat(0x3f666666u);
                    if (rem9 != 0u)
                    {
                        uint nib = bfe_u32(0x18476352u, ((rem9 << 2u) + 0x1cu) & 0x1cu, 4u);
                        ang_v = 0.1f * float(nib & 0xffu);
                    }
                    float half_ang = mad(ang_v, 0.5f, -trunc(0.5f * ang_v));
                    float sa = sin_turns(half_ang);
                    float ca = cos_turns(half_ang);

                    float pxf = float(px);
                    float pyf = float(py);
                    uint x_m = uint(mad(-1.05f, ca, pxf)) >> 1u;
                    uint x_p = uint(mad( 1.05f, ca, pxf)) >> 1u;
                    uint x_s = uint(mad( 1.05f, sa, pxf)) >> 1u;
                    uint y_s = uint(mad( 1.05f, sa, pyf)) >> 1u;
                    uint y_m = uint(mad(-1.05f, sa, pyf)) >> 1u;
                    uint y_p = uint(mad( 1.05f, ca, pyf)) >> 1u;

                    float hd0 = t9.Load(int3(x_m, y_s, 0)).x;
                    float hd1 = t9.Load(int3(x_s, y_p, 0)).x;
                    float hd2 = t9.Load(int3(x_p, y_m, 0)).x;
                    float hd3 = t9.Load(int3(x_m, y_m, 0)).x;

                    uint hs1 = t8.Load(int3(x_s, y_p, 0)).x;
                    uint hs0 = t8.Load(int3(x_m, y_s, 0)).x;
                    uint hs2 = t8.Load(int3(x_p, y_m, 0)).x;
                    uint hs3 = t8.Load(int3(x_m, y_m, 0)).x;
                    uint hsc = t8.Load(int3(px >> 1u, py >> 1u, 0)).x;

                    float z_a = abs(z_eval);
                    float w0 = (0.075f > abs(mad(-z_a, 1.0f / abs(hd0), 1.0f))) ? 1.0f : 0.0f;
                    float w1 = (0.075f > abs(mad(-z_a, 1.0f / abs(hd1), 1.0f))) ? 1.0f : 0.0f;
                    float w2 = (0.075f > abs(mad(-z_a, 1.0f / abs(hd2), 1.0f))) ? 1.0f : 0.0f;
                    float w3 = (0.075f > abs(mad(-z_a, 1.0f / abs(hd3), 1.0f))) ? 1.0f : 0.0f;

                    float w_sum = ((w0 + w1) + w2) + w3;
                    float flag_sum = ((float(bfe_u32(hs0, 13u, 1u)) + float(bfe_u32(hs1, 13u, 1u)))
                        + float(bfe_u32(hs2, 13u, 1u))) + float(bfe_u32(hs3, 13u, 1u));
                    bool any_b13 = (((hsc >> 13u) & 1u) == 1u) || (0.0f < flag_sum);

                    float sc_v = 0.00392156886f * float(hsc & 0xffu);
                    sc_v *= sc_v;
                    float ao_val = any_b13 ? 0.0f : sc_v;
                    if (w_sum != 0.0f)
                    {
                        float s0_v = 0.00392156886f * float(hs0 & 0xffu); s0_v *= s0_v;
                        float s1_v = 0.00392156886f * float(hs1 & 0xffu); s1_v *= s1_v;
                        float s2_v = 0.00392156886f * float(hs2 & 0xffu); s2_v *= s2_v;
                        float s3_v = 0.00392156886f * float(hs3 & 0xffu); s3_v *= s3_v;
                        float s_acc = mad(s3_v, w3, mad(s2_v, w2, mad(s0_v, w0, mul_legacy(s1_v, w1))));
                        ao_val = mul_legacy(s_acc, 1.0f / w_sum);
                    }
                    ao_base = any_b13 ? ao_val : saturate(ao_val + ao_base);
                }
                else
                {
                    uint hsc = t8.Load(int3(px, py, 0)).x;
                    float sc_v = 0.00392156886f * float(hsc & 0xffu);
                    ao_base = saturate(mad(sc_v, sc_v, ao_base));
                }
                vis_check = mul_legacy(ao_base, out_v8);
                out_v8 = vis_check;
            }

            // Contact-shadow setup & pre-barrier march (steps 0..3).
            if ((0.0001f < out_v8) || (0.0001f < vis_check))
            {
                float cs_fade = saturate(mad(inv_fade, -2.0f, 1.0f));
                bool st_b3      = (state_flags & (1u << 11u)) != 0u;
                bool st_lo1     = (state_flags & (1u << 12u)) != 0u;
                bool fade_zero  = (0.0f == cs_fade);
                bool cs_special = (st_lo1 || st_b3) && fade_zero;

                float4 c96 = asfloat(cb128[6]);
                bool step2x_m28 = (cb128[18].z != 0u);

                float3 ray_orig = float3(
                    mad(c96.w, mul_legacy(norm.x, lin_z), pos_v.x),
                    mad(c96.w, mul_legacy(norm.y, lin_z), pos_v.y),
                    mad(c96.w, mul_legacy(norm.z, lin_z), pos_v.z));

                float cs_v21, cs_v27, cs_v22, cs_v28;
                if (cs_special)
                {
                    cs_v21 = asfloat(cb128[11].z);
                    cs_v27 = asfloat(cb128[9].z);
                    cs_v22 = asfloat(cb128[15].z);
                    cs_v28 = asfloat(cb128[11].y);
                }
                else
                {
                    cs_v21 = mad(asfloat(cb128[7].y),  cs_fade, c96.y);
                    cs_v27 = mad(asfloat(cb128[7].z),  cs_fade, c96.z);
                    cs_v22 = mad(asfloat(cb128[15].y), cs_fade, asfloat(cb128[15].x));
                    cs_v28 = mad(asfloat(cb128[7].x),  cs_fade, c96.x);
                }

                if (!fade_zero)
                {
                    float4 c256 = asfloat(cb128[16]);
                    float t_d = saturate(mul_legacy(lin_z - c256.x, 1.0f / (c256.y - c256.x)));
                    t_d = mul_legacy(t_d * t_d, mad(-2.0f, t_d, 3.0f));
                    cs_v27 = mad(asfloat(cb128[17].x) - cs_v27, t_d, cs_v27);
                    cs_v28 = mad(c256.w - cs_v28, t_d, cs_v28);
                    cs_v22 = mad(t_d, c256.z - cs_v22, cs_v22);
                }

                float cs_v26_op = st_b3 ? asfloat(0x3f666666u) : asfloat(cb128[17].y);

                bool do_geo_off = ((state_flags & (1u << 13u)) != 0u) || cs_special
                    || (((state_flags & (1u << 10u)) != 0u) && ((state_flags & (1u << 14u)) != 0u) && ((state_flags & (1u << 15u)) != 0u));
                if (do_geo_off)
                {
                    float gdot = mad(geo_n.z, norm.z, mad(geo_n.x, norm.x, mul_legacy(geo_n.y, norm.y)));
                    float g2 = gdot * gdot;
                    float off_k = mul_legacy(saturate(mad(-g2, g2, 1.0f)), mad(0.005f, jitter, asfloat(0x3ba3d70au)));
                    ray_orig = mad(off_k, geo_n, ray_orig);
                }

                float z_len = mul_legacy(max(lin_z, cs_special ? asfloat(0x3ecccccdu) : 2.5f), cs_v28);
                float cs_v13_op = sqrt(cs_v27);
                uint cs_flags_base = cb128[15].w;
                float ray_len;
                uint cs_flags;
                if (fade_zero)
                {
                    ray_len = min(cs_special ? asfloat(0x3e4ccccdu) : 8.0f, z_len);
                    cs_flags = cs_flags_base;
                }
                else
                {
                    ray_len = mad(mad(z_len, mad(0.65f, cs_fade, 1.0f), -8.0f), cs_fade, 8.0f);
                    cs_flags = (cs_fade > jitter) ? (cs_flags_base & 0xffffffefu) : cs_flags_base;
                }

                float ndotl_cs = mad(light_dir.z, norm.z, mad(light_dir.x, norm.x, mul_legacy(light_dir.y, norm.y)));
                float v10_fade = (-0.0f > ndotl_cs) ? 1.0f : 0.0f;
                float v11_fade = asfloat(0x3c4ccccdu);
                if (!cs_special && ((state_flags & (1u << 16u)) != 0u))
                    v11_fade = asfloat(cb128[9].w);

                float3 ray_end = ray_orig - light_dir * ray_len;

                float step_scale = cs_special ? asfloat(0x3f933333u) : 1.25f;
                float inv_steps  = cs_special ? (1.0f / 6.0f) : (1.0f / 32.0f);
                float step_mult  = step2x_m28 ? 2.0f : 1.0f;
                bool cs_b2 = (((cs_flags >> 2u) & 1u) == 1u);
                bool cs_b9 = (((cs_flags >> 9u) & 1u) == 1u);

                float4 vp0 = asfloat(cb128[31]);
                float4 vp1 = asfloat(cb128[32]);
                float4 vp2 = asfloat(cb128[33]);
                float4 vp3 = asfloat(cb128[34]);
                float clip_w = vp3.w + mad(vp2.w, ray_end.z, mad(vp1.w, ray_end.y, mul_legacy(vp0.w, ray_end.x)));
                float clip_y = -vp3.y - mad(vp2.y, ray_end.z, mad(vp1.y, ray_end.y, mul_legacy(vp0.y, ray_end.x)));
                float clip_x = vp3.x + mad(vp2.x, ray_end.z, mad(vp1.x, ray_end.y, mul_legacy(vp0.x, ray_end.x)));
                float clip_z = vp3.z + mad(vp2.z, ray_end.z, mad(vp1.z, ray_end.y, mul_legacy(vp0.z, ray_end.x)));

                float inv_cw = 1.0f / clip_w;
                float end_u = mul_legacy((clip_x + clip_w) * 0.5f, inv_cw);
                float end_v = mul_legacy((clip_y + clip_w) * 0.5f, inv_cw);
                float end_z = mul_legacy(clip_z, inv_cw);

                float2 wz0 = asfloat(cb130[22].zw);
                float2 wz1 = asfloat(cb130[23].zw);
                float2 wz2 = asfloat(cb130[24].zw);
                float2 wz3 = asfloat(cb130[25].zw);
                float start_zw = wz3.y + mad(wz2.y, ray_orig.z, mad(wz1.y, ray_orig.y, mul_legacy(wz0.y, ray_orig.x)));
                float start_zn = wz3.x + mad(wz2.x, ray_orig.z, mad(wz1.x, ray_orig.y, mul_legacy(wz0.x, ray_orig.x)));
                float inv_szw = 1.0f / start_zw;
                float start_z = mul_legacy(start_zn, inv_szw);

                float du_step = mul_legacy(end_u - uv_x, inv_steps);
                float dv_step = mul_legacy(end_v - uv_y, inv_steps);
                float dz_step = mul_legacy(end_z - start_z, inv_steps);

                float pix_dx = mul_legacy(target_w, du_step);
                float pix_dy = mul_legacy(target_h, dv_step);
                float pix_inv = rsqrt(mad(pix_dx, pix_dx, mul_legacy(pix_dy, pix_dy)));

                float pos_u = mad(mul_legacy(du_step, step_mult), pix_inv, uv_x);
                float pos_v = mad(mul_legacy(dv_step, step_mult), pix_inv, uv_y);
                float pos_z = mad(mul_legacy(dz_step, step_mult), pix_inv, start_z);

                float thick_scale = 1.0f;
                bool use_rel_test = true;
                if (cs_b9)
                {
                    float dz_end = end_z - pos_z;
                    thick_scale = max(abs(dz_end), pos_z - dz_end);
                    use_rel_test = false;
                }

                float neg_rel_bias = cs_b2 ? cs_v22 : cs_v21;
                float pos_opacity  = cs_b2 ? cs_v26_op : cs_v13_op;
                bool mode1         = ((cs_flags & 0x20u) != 0u);
                bool allow_pos_tail = (!mode1) && ((cs_flags & 0x10u) == 0u);

                float step_u = du_step, step_v = dv_step, step_z = dz_step, step_t = inv_steps;
                float acc = 1.0f;

                [loop]
                for (uint step = 0u; step < 4u; ++step)
                {
                    if (step > 0u)
                    {
                        pos_u += step_u; pos_v += step_v; pos_z += step_z;
                        step_u *= step_scale; step_v *= step_scale; step_z *= step_scale; step_t *= step_scale;
                    }
                    float su = mad(step_u, jitter, pos_u);
                    float sv = mad(step_v, jitter, pos_v);
                    float sz = mad(step_z, jitter, pos_z);
                    float samp = contact_depth_tex.SampleLevel(s4, float2(su, sv), 0.0f).x;
                    float contrib = eval_contact_step(
                        samp, sz, step_t, thick_scale, s55_zbias,
                        cs_v13_op, pos_opacity, neg_rel_bias, cs_v21,
                        false, false, use_rel_test);
                    acc = (step == 0u) ? contrib : mul_legacy(acc, contrib);
                }

                if (mode1)
                {
                    float eu = pos_u + step_u;
                    float ev = pos_v + step_v;
                    float pu = mad(end_u - eu, jitter, eu);
                    float pv = mad(end_v - ev, jitter, ev);
                    float probe_d = t10.SampleLevel(s4, float2(pu, pv), 0.0f).x;
                    if (0.0f > probe_d)
                    {
                        cs_probe_a = !is_path_b;
                        cs_probe_b =  is_path_b;
                    }
                }

                state_flags |= 64u
                    | (use_rel_test   ? 128u : 0u)
                    | (mode1          ? 256u : 0u)
                    | (allow_pos_tail ? 512u : 0u);
                cs_acc = acc;
                cs_pos_u = pos_u; cs_pos_v = pos_v; cs_pos_z = pos_z;
                cs_step_u = step_u; cs_step_v = step_v; cs_step_z = step_z; cs_step_t = step_t;
                cs_scale = step_scale; cs_thick_scale = thick_scale;
                cs_neg_op = cs_v13_op; cs_pos_op = pos_opacity;
                cs_neg_bias = neg_rel_bias; cs_pos_bias = cs_v21;
                cs_v10_fade = v10_fade; cs_v11_fade = v11_fade;
            }
        }
    }

    // ---- Barrier 3: Top-level convergent console-Wave64 contact-shadow probe exchange ----
    if (WaveActiveAnyTrue(cs_probe_a) && WaveIsFirstLane())
        InterlockedOr(wave_flags[8u + w64], 1u);
    if (WaveActiveAnyTrue(cs_probe_b) && WaveIsFirstLane())
        InterlockedOr(wave_flags[12u + w64], 1u);
    GroupMemoryBarrierWithGroupSync();

    // ===============================================================================================
    // PHASE 3: Contact-shadow tail (steps 4..11), ambient lift, output stores & tile mark
    // ===============================================================================================
    if ((state_flags & 64u) != 0u)
    {
        float acc = cs_acc;
        bool mode1 = (state_flags & 256u) != 0u;
        uint wave_slot = (((state_flags & 2u) != 0u) ? 4u : 0u) + w64;
        if (!mode1 || (wave_flags[8u + wave_slot] != 0u))
        {
            bool use_rel_test   = (state_flags & 128u) != 0u;
            bool allow_pos_tail = (state_flags & 512u) != 0u;
            float pos_u = cs_pos_u, pos_v = cs_pos_v, pos_z = cs_pos_z;
            float step_u = cs_step_u, step_v = cs_step_v, step_z = cs_step_z, step_t = cs_step_t;

            [loop]
            for (uint step = 4u; step < 12u; ++step)
            {
                pos_u += step_u; pos_v += step_v; pos_z += step_z;
                step_u *= cs_scale; step_v *= cs_scale; step_z *= cs_scale; step_t *= cs_scale;
                float su = mad(step_u, jitter, pos_u);
                float sv = mad(step_v, jitter, pos_v);
                float sz = mad(step_z, jitter, pos_z);
                float samp = contact_depth_tex.SampleLevel(s4, float2(su, sv), 0.0f).x;
                float contrib = eval_contact_step(
                    samp, sz, step_t, cs_thick_scale, s55_zbias,
                    cs_neg_op, cs_pos_op, cs_neg_bias, cs_pos_bias,
                    true, allow_pos_tail, use_rel_test);
                acc = mul_legacy(acc, contrib);
            }
        }

        float cs_k = mad(acc - 1.0f, cs_v10_fade, 1.0f);
        float cs_d = saturate(mul_legacy(cs_v11_fade, lin_z));
        float cs_vis = saturate(mad(acc - cs_k, cs_d, cs_k));
        out_v8 = mul_legacy(cs_vis, out_v8);
    }

    if ((state_flags & 1u) != 0u)
    {
        float lift = asfloat(cb128[5].z);
        out_v8  = mad(lift, 1.0f - out_v8,  out_v8);
        out_rgb = mad(lift, 1.0f - out_rgb, out_rgb);
    }

    bool mark = false;
    if (in_bounds)
    {
        float s_sqrt = sqrt(out_v8);
        mark = (state_flags & 32u) != 0u;
        u2[uint2(px, py)] = float4(s_sqrt, s_sqrt, s_sqrt, s_sqrt);
        u1[uint2(px, py)] = float4(out_rgb.x, out_rgb.y, out_rgb.z, out_rgb.x);
    }

    // Set tile flag bit 14 if any pixel in the wave used PCSS (atomic R32_UINT OR).
    if (WaveActiveAnyTrue(mark) && WaveIsFirstLane())
    {
        uint nx = (uint(target_w) + 15u) >> 4u;
        uint ny = (uint(target_h) + 15u) >> 4u;
        uint tile_i = (nx * (tile_y >> 4u) + (tile_x >> 4u)) + ((ny * nx) << 1u);
        InterlockedOr(u0[min(tile_i, MAX_INDEX)], 0x4000u);
    }
}
