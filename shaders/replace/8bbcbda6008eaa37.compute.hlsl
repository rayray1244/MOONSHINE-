// 8bbcbda6008eaa37 — CS_Gather_Classified_2_255b235d
// Native [WaveSize(32)] [numthreads(8, 4, 1)] 100% lossless promoted replacement.
//
// Lossless optimizations over translated DXIL (5427 IR lines, 36 root DW, no WaveSize(32)):
//  - Explicit [WaveSize(32)] matching the native 8x4 (32-lane) console wave with ZERO LDS
//    and ZERO 64-bit integer emulation (eliminates @code 64-bit pointer arithmetic).
//  - Promotes all 5 CBVs (b128..b132), 6 bounded root SRVs (t128..t133 with shift packed in
//    free ud[1].z -> 8-DW UserData, 32 root DW total vs 36 DW), 31 table SRVs (t0..t30
//    in 1 DW), and 10 table UAVs (u0..u9 in 1 DW); ZERO t252/t253/ResourceDescriptorHeap.
//  - Hoists ALL 16 loop-invariant rawBufferLoads (ZERO rawBufferLoads inside the raymarch
//    or sun-shadow loops), the 6 @code 3D-erosion offsets, hot loop-invariant reciprocals,
//    sun-angle CSM sample curve, and dual-lobe volumetric cloud phase function out of the
//    raymarch loop while keeping plain cbuffer reads inline (LDC constant cache -> 0 VGPR/UR).
//  - Hoists inv_n_sun reciprocal out of the volumetric cloud sun self-shadow march loop and
//    factors the 4-layer volumetric cloud evaluator cleanly for compact instruction cache.
//  - Packs pixel coords & flags into 1 uint, eliminates dead/redundant loop PHIs (3 loop
//    counters -> 1, water_hit PHI removed, t_prev removed via prev_slice tracking), and uses
//    WaveReadLaneFirst lazy cascade 0->1->2->3 selection.
//  - Preserves 100% bit-exact FP32 arithmetic, exact MulLegacy zero-dominates-inf/NaN rules,
//    exact 4-layer volumetric clouds + sun self-shadow + cloud wind motion vectors + 3x3
//    depth-max slice ownership + froxel and 2D UAV outputs.

static const uint c_code[70] = {
    0u, 2u, 1u, 3u,
    0u, 0u, 0u, 1056964608u, 0u, 0u, 0u, 1056964608u,
    0u, 0u, 0u, 1056964608u, 1056964608u, 1056964608u, 0u, 1056964608u,
    0u, 1056964608u, 0u, 1056964608u, 1056964608u, 1056964608u, 1056964608u, 1056964608u,
    0u, 0u, 0u,
    3212902400u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u,
    3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u,
    3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u,
    3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u,
    3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u,
    3214868480u, 3214868480u, 3214868480u, 3214868480u
};

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2]; // ud[1].z = shift 6 (USER_PROMOTED_SRV_SHIFTS), ud[1].w = Other(260) (USER_GROUP_BASE)
};

cbuffer Cb128 : register(b128, space1) { float4 cb128[36];  }; // (1, 19)
cbuffer Cb129 : register(b129, space1) { float4 cb129[214]; }; // (0, 101)
cbuffer Cb130 : register(b130, space1) { float4 cb130[15];  }; // (0, 99)
cbuffer Cb131 : register(b131, space1) { float4 cb131[30];  }; // (1, 20)
cbuffer Cb132 : register(b132, space1) { float4 cb132[1];   }; // (0, 100)

ByteAddressBuffer t128 : register(t128, space1); // (0,  9) max 1780, shift [1:0]
ByteAddressBuffer t129 : register(t129, space1); // (0,  8) max 2012, shift [3:2]
ByteAddressBuffer t130 : register(t130, space1); // (0,  6) max   16, shift [5:4]
ByteAddressBuffer t131 : register(t131, space1); // (0, 11) max  244, shift [7:6]
ByteAddressBuffer t132 : register(t132, space1); // (1,  2) max   76, shift [9:8]
ByteAddressBuffer t133 : register(t133, space1); // (1,  0) max  288, shift [11:10]

Texture2D<float4>      t_csm_depth     : register(t0,  space2); // (0, 20)
Texture2D<float4>      t_csm_color     : register(t1,  space2); // (0, 42)
Texture3D<float4>      t_erosion_3d    : register(t2,  space2); // (0, 43)
Texture2D<float4>      t_csm_mask      : register(t3,  space2); // (0, 50)
Texture2D<float4>      t_depth_sub     : register(t4,  space2); // (1,  5)
Texture2D<float4>      t_phase_lut     : register(t5,  space2); // (0, 34)
Texture3D<float4>      t_curl_3d       : register(t6,  space2); // (0, 24)
Texture2D<float4>      t_cloud_hmap    : register(t7,  space2); // (0, 25)
Texture2DArray<float4> t_sky_top       : register(t8,  space2); // (0, 31)
Texture3D<float4>      t_step_dens     : register(t9,  space2); // (0, 35)
Texture2DArray<float4> t_sky_bot       : register(t10, space2); // (0, 36)
Texture3D<float4>      t_froxel1       : register(t11, space2); // (0, 40)
Texture3D<float4>      t_step_dist     : register(t12, space2); // (0, 53)
Texture2D<float4>      t_cloud_shadow  : register(t13, space2); // (0, 64)
Texture2D<float4>      t_ground_albedo : register(t14, space2); // (0, 66)
Texture2D<float4>      t_csm_bounds    : register(t15, space2); // (0, 67)
Texture3D<float4>      t_volgi_3d      : register(t16, space2); // (0, 79)
Texture3D<float4>      t_froxel2       : register(t17, space2); // (0, 80)
Texture3D<float4>      t_froxel4       : register(t18, space2); // (0, 83)
Texture3D<float4>      t_froxel0       : register(t19, space2); // (0, 87)
Texture1D<float4>      t_trans_1d      : register(t20, space2); // (0, 89)
Texture3D<float4>      t_froxel3       : register(t21, space2); // (0, 92)
Texture2D<float4>      t_water_bounce  : register(t22, space2); // (0, 19)
Texture2D<uint4>       t_water_mask    : register(t23, space2); // (0, 71)
Texture2DArray<float4> t_blue_noise    : register(t24, space2); // (0, 75)
Buffer<float4>         t_tile_list     : register(t25, space2); // (1,  1)
Texture2D<float4>      t_water_depth   : register(t26, space2); // (1,  4)
Texture2D<float4>      t_extra_depth   : register(t27, space2); // (1,  6)
Texture2D<float4>      t_split_depth   : register(t28, space2); // (1,  8)
Texture3D<float4>      t_weather_3d    : register(t29, space2); // (0, 26)
Texture3D<float4>      t_vol_amb_3d    : register(t30, space2); // (0, 97)

RWTexture3D<float4> u_froxel_trans     : register(u0, space2); // (1, 11)
RWTexture3D<float4> u_froxel_inscatter : register(u1, space2); // (1, 12)
RWTexture2D<float4> u_rmw_lum          : register(u2, space2); // (1, 13)
RWTexture2D<float4> u_rmw_max_dens     : register(u3, space2); // (1, 18)
RWTexture2D<float4> u_split_trans      : register(u4, space2); // (1,  9)
RWTexture2D<float4> u_out_trans        : register(u5, space2); // (1, 10)
RWTexture2D<float4> u_split_inscatter  : register(u6, space2); // (1, 14)
RWTexture2D<float4> u_out_motion_depth : register(u7, space2); // (1, 15)
RWTexture2D<float4> u_out_inscatter    : register(u8, space2); // (1, 16)
RWTexture2D<float4> u_out_zero         : register(u9, space2); // (1, 17)

// Exact immediate sampler bindings matching 8bbcbda6008eaa37's host root signature (s0..s7).
SamplerState           s0 : register(s0, space0);
SamplerState           s1 : register(s1, space0);
SamplerState           s2 : register(s2, space0);
SamplerState           s3 : register(s3, space0);
SamplerState           s4 : register(s4, space0);
SamplerState           s5 : register(s5, space0);
SamplerState           s6 : register(s6, space0);
SamplerComparisonState s7 : register(s7, space0);

// Exact GFX10 v_mul_legacy_f32: returns +0.0f when lhs == 0.0f (even if rhs is inf/NaN).
float MulLegacy(float a, float b)
{
    return (a == 0.0f) ? 0.0f : (a * b);
}

// Exact integer division by 3 for all x in [0, 65535].
uint Div3Fast(uint x)
{
    return (x * 0xAAABu) >> 17u;
}

struct CascadeSample
{
    uint  casc;
    float u;
    float v_raw;
    float z;
    float m;
};

float CascadeMetric(float3 uvz, bool check_z)
{
    float m = max(abs(uvz.x), abs(uvz.y));
    if (check_z)
    {
        float zm = max(0.0f, abs(uvz.z - 0.5f) + asfloat(0xBECCCCCDu)) * asfloat(0x40A00001u);
        m = max(m, zm);
    }
    return m;
}

CascadeSample SelectCascade(float3 lp, bool csm0_valid, bool need_m3)
{
    float max_ext = 0.5f - (cb128[23].z + cb128[23].z);
    bool  check_z = (asuint(cb128[28].y) != 0u);
    CascadeSample o;
    [loop]
    for (uint c = csm0_valid ? 0u : 1u; c < 3u; ++c)
    {
        uint   cu  = WaveReadLaneFirst(c);
        float3 uvz = mad(cb128[9u + cu].xyz, lp, cb128[13u + cu].xyz);
        float  m   = CascadeMetric(uvz, check_z);
        if (m < max_ext)
        {
            o.casc  = cu;
            o.u     = uvz.x + 0.5f;
            o.v_raw = uvz.y + ((float)cu + 0.5f);
            o.z     = uvz.z;
            o.m     = m;
            return o;
        }
    }
    {
        float3 uvz = mad(cb128[12].xyz, lp, cb128[16].xyz);
        o.casc  = 3u;
        o.u     = uvz.x + 0.5f;
        o.v_raw = uvz.y + 3.5f;
        o.z     = uvz.z;
        o.m     = need_m3 ? CascadeMetric(uvz, check_z) : 0.0f;
        return o;
    }
}

float3 LightSpacePos(float3 rel_pos)
{
    return mad(cb128[2].xyz, rel_pos.z, mad(cb128[1].xyz, rel_pos.y, cb128[0].xyz * rel_pos.x));
}

int SliceOf(float dist, float inv_slice_max, float slice_k, float slice_scale)
{
    float norm_d = saturate(MulLegacy(dist, inv_slice_max));
    float l = log2(mad(norm_d, slice_k, 1.0f));
    return (int)MulLegacy(slice_scale, l);
}

// 3-octave volumetric cloud layer density evaluator (layers 0..3 -> base_reg = 186, 193, 200, 207).
float EvalCloudLayer3Oct(float cov, float h_sat, float3 n_a, float3 n_b, uint base_reg)
{
    float4 c149 = cb129[149];
    float4 r0   = cb129[base_reg + 0u];
    float4 r1   = cb129[base_reg + 1u];
    float4 r2   = cb129[base_reg + 2u];
    float4 r3   = cb129[base_reg + 3u];
    float4 r4   = cb129[base_reg + 4u];

    float  ht    = saturate(mad(h_sat, r2.w, r2.z));
    float4 w_oct = mad(r1 - r0, ht, r0);
    float  o0    = mad(r4.x, n_b.x, r3.x * n_a.x);
    float  o1    = mad(r4.y, n_b.y, r3.y * n_a.y);
    float  o2    = mad(r4.z, n_b.z, r3.z * n_a.z);
    float  n_sum = mad(o2, w_oct.z, mad(o0, w_oct.x, o1 * w_oct.y));
    float  base  = mad(r4.w - r3.w, cov, r3.w) + n_sum;
    float  d0    = max(0.0f, (w_oct.w * saturate(r2.x * cov)) * base);
    float  edge  = saturate(mad(abs(cov - d0), c149.y, c149.x));
    return max(0.0f, mad(c149.w - c149.z, edge, c149.z) * d0);
}

// 2-octave volumetric cloud layer density evaluator for sun self-shadow march (LOD 2).
float EvalCloudLayer2Oct(float cov, float h_sat, float2 n_a, float2 n_b, uint base_reg, float layer_scale)
{
    float4 c149 = cb129[149];
    float4 r0   = cb129[base_reg + 0u];
    float4 r1   = cb129[base_reg + 1u];
    float4 r2   = cb129[base_reg + 2u];
    float4 r3   = cb129[base_reg + 3u];
    float4 r4   = cb129[base_reg + 4u];

    float  ht    = saturate(mad(h_sat, r2.w, r2.z));
    float  wx    = mad(r1.x - r0.x, ht, r0.x);
    float  wy    = mad(r1.y - r0.y, ht, r0.y);
    float  ww    = mad(r1.w - r0.w, ht, r0.w);
    float  o0    = mad(r4.x, n_b.x, r3.x * n_a.x);
    float  o1    = mad(r4.y, n_b.y, r3.y * n_a.y);
    float  base  = mad(o0, wx, mad(o1, wy, mad(r4.w - r3.w, cov, r3.w)));
    float  d0    = max(0.0f, (ww * saturate(r2.x * cov)) * base);
    float  d_sc  = layer_scale * d0;
    float  edge  = saturate(mad(abs(mad(-d0, layer_scale, cov)), c149.y, c149.x));
    return max(0.0f, mad(c149.w - c149.z, edge, c149.z) * d_sc);
}

[WaveSize(32)]
[numthreads(8, 4, 1)]
void main(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID)
{
    uint shifts  = WaveReadLaneFirst(ud[1].z);
    uint group_x = WaveReadLaneFirst(gid.x + ud[1].w);

    uint shift_t128 = (shifts & 3u) << 2u;
    uint shift_t129 = shifts & 12u;
    uint shift_t130 = (shifts >> 2u) & 12u;
    uint shift_t131 = (shifts >> 4u) & 12u;
    uint shift_t132 = (shifts >> 6u) & 12u;
    uint shift_t133 = (shifts >> 8u) & 12u;

    uint tile_word = WaveReadLaneFirst(asuint(t_tile_list[min(group_x, 0x07FFFFFFu)].x));
    uint px = ((tile_word & 0xFFu) << 3u) + gtid.x;
    uint py = (((tile_word >> 8u) & 0xFFu) << 2u) + gtid.y;

    // Camera ray basis + viewport dims from t132.
    float4 r16 = t132.Load<float4>(16u + shift_t132);
    float4 r32 = t132.Load<float4>(32u + shift_t132);
    float  r48 = t132.Load<float>(48u  + shift_t132);
    float  c_water_far = t132.Load<float>(56u + shift_t132);
    float2 r68 = t132.Load<float2>(68u + shift_t132);
    uint2  wm_dim = t128.Load2(900u + shift_t128);

    // Pixel depth + sub-pixel index + 3x3 cell max depth (froxel slice ownership).
    float2 depth_px     = t_depth_sub.Load(int3(px, py, 0)).xy;
    uint   sub_idx      = (uint)depth_px.x;
    float  depth_center = depth_px.y;

    uint bcx = Div3Fast(px) * 3u;
    uint bcy = Div3Fast(py) * 3u;

    float d00 = t_depth_sub.Load(int3(bcx,      bcy,      0)).y;
    float d10 = t_depth_sub.Load(int3(bcx + 1u, bcy,      0)).y;
    float d20 = t_depth_sub.Load(int3(bcx + 2u, bcy,      0)).y;
    float d01 = t_depth_sub.Load(int3(bcx,      bcy + 1u, 0)).y;
    float d11 = t_depth_sub.Load(int3(bcx + 1u, bcy + 1u, 0)).y;
    float d21 = t_depth_sub.Load(int3(bcx + 2u, bcy + 1u, 0)).y;
    float d02 = t_depth_sub.Load(int3(bcx,      bcy + 2u, 0)).y;
    float d12 = t_depth_sub.Load(int3(bcx + 1u, bcy + 2u, 0)).y;
    float d22 = t_depth_sub.Load(int3(bcx + 2u, bcy + 2u, 0)).y;

    float max_3x3 = max(0.0f, d00);
    max_3x3 = max(max_3x3, d10);
    max_3x3 = max(max_3x3, d20);
    max_3x3 = max(max_3x3, d01);
    max_3x3 = max(max_3x3, d11);
    max_3x3 = max(max_3x3, d21);
    max_3x3 = max(max_3x3, d02);
    max_3x3 = max(max_3x3, d12);
    max_3x3 = max(max_3x3, d22);
    bool is_slice_writer = (depth_center == max_3x3);

    uint fx = (px << 1u) | ((sub_idx == 1u || sub_idx == 2u) ? 1u : 0u);
    uint fy = (py << 1u) | ((sub_idx == 2u || sub_idx == 3u) ? 1u : 0u);

    float uv_x = ((float)fx + 0.5f) * cb129[27].x;
    float uv_y = ((float)fy + 0.5f) * cb129[27].y;

    float ndc_y = mad(uv_y, -2.0f, 1.0f);
    float ndc_x = mad(uv_x,  2.0f, -1.0f);
    float3 ray_dir = float3(
        mad(r16.x, ndc_x, mad(ndc_y, r16.y, r16.z)),
        mad(r16.w, ndc_x, mad(ndc_y, r32.x, r32.y)),
        mad(r32.z, ndc_x, mad(ndc_y, r32.w, r48))
    );

    // Water bitmask + water start distance.
    uint wm_x      = min(wm_dim.x - 1u, (uint)(r68.x * uv_x));
    uint wm_y_full = (uint)(r68.y * uv_y);
    uint wm_y      = min(wm_dim.y - 1u, wm_y_full >> 4u);
    uint wm_word   = t_water_mask.Load(int3(wm_x, wm_y, 0)).x;

    float t_start = 0.0f;
    if ((wm_word & (1u << (wm_y_full & 15u))) != 0u)
    {
        float4 wd = t_water_depth.GatherRed(s0, float2(uv_x, uv_y));
        float min_wd = min(min(wd.x, wd.y), min(wd.z, wd.w));
        if (min_wd > 0.0f)
        {
            float2 proj_z = t132.Load<float2>(8u + shift_t132);
            t_start = max(0.0f, MulLegacy(proj_z.x, rcp((proj_z.y + 1.0f) - min_wd)));
        }
    }

    // Planet and outer atmosphere sphere intersections.
    float4 t129_592 = t129.Load<float4>(592u + shift_t129);
    float  a_ray    = mad(ray_dir.z, ray_dir.z, mad(ray_dir.x, ray_dir.x, ray_dir.y * ray_dir.y));

    float t_limit;
    {
        float3 cam_neg   = cb131[12].xyz;
        float  planet_r  = cb129[145].z;
        float4 c130_2    = cb130[2];
        float  inv_2a    = rcp(a_ray + a_ray);
        bool   zero_a    = (a_ray == 0.0f);

        // Sphere 1 (outer atmosphere).
        float3 o1 = float3(-cam_neg.x - t129_592.z, -cam_neg.y - t129_592.w, planet_r - cam_neg.z);
        float  r1 = cb129[62].y + planet_r;
        float  c1 = mad(o1.z, o1.z, mad(o1.y, o1.y, o1.x * o1.x)) - r1 * r1;
        float  b1 = mad(o1.z, ray_dir.z, mad(o1.x, ray_dir.x, o1.y * ray_dir.y)) * 2.0f;
        float  disc1 = mad(b1, b1, -(4.0f * a_ray * c1));
        bool   miss1 = (disc1 < 0.0f) || zero_a;
        float  sq1 = sqrt(disc1);
        float  s1_lo = miss1 ? -1.0f : MulLegacy(-b1 - sq1, inv_2a);
        float  s1_hi = miss1 ? -1.0f : MulLegacy(sq1 - b1, inv_2a);

        // Sphere 2 (inner planet km-space).
        float3 o2 = float3(
            asfloat(0xBA83126Fu) * cam_neg.x - c130_2.y,
            asfloat(0xBA83126Fu) * cam_neg.y - c130_2.z,
            c130_2.x + (asfloat(0xBA83126Fu) * cam_neg.z - c130_2.w)
        );
        float  c2 = mad(o2.z, o2.z, mad(o2.y, o2.y, o2.x * o2.x)) - c130_2.x * c130_2.x;
        float  b2 = mad(o2.z, ray_dir.z, mad(o2.x, ray_dir.x, o2.y * ray_dir.y)) * 2.0f;
        float  disc2 = mad(b2, b2, -(4.0f * a_ray * c2));
        bool   miss2 = (disc2 < 0.0f) || zero_a;
        float  sq2 = sqrt(disc2);
        float  s2_lo = miss2 ? -1000.0f : (1000.0f * MulLegacy(-b2 - sq2, inv_2a));
        float  s2_hi = miss2 ? -1000.0f : (1000.0f * MulLegacy(sq2 - b2, inv_2a));

        bool  use_s1 = true;
        float t_s2   = 0.0f;
        if ((s2_hi > 0.0f) && (s2_lo > 0.0f))
        {
            if (depth_center > c_water_far)
            {
                t_s2 = min(min(depth_center, s2_lo), s2_hi);
                use_s1 = false;
            }
        }
        if (use_s1)
        {
            bool hit1 = (s1_lo > 0.0f) ? true : (s1_hi > 0.0f);
            t_limit = hit1 ? min(depth_center, max(s1_lo, s1_hi)) : 0.0f;
        }
        else
        {
            t_limit = t_s2;
        }
    }

    float t_max = min(cb129[128].z, t_limit);

    // Blue noise temporal jitter + extra depth + optional split depth.
    float bn = t_blue_noise.Load(int4(fx & 63u, fy & 63u, 0, 0)).x;
    uint  code_idx0 = min(((uint)(int)cb129[75].x) & 0x3FFFFFFFu, 69u);
    float jitter_raw = frac(mad(0.25f, (float)(int)c_code[code_idx0], bn));
    float jitter = (jitter_raw >= 1.0f) ? asfloat(0x3F7FFFFFu) : jitter_raw;

    float max_dens_dist = t_extra_depth.Load(int3((uint)(cb132[0].z * uv_x), (uint)(cb132[0].w * uv_y), 0)).x;

    bool  has_split_flag = ((asuint(cb129[150].w) >> 9u) & 1u) != 0u;
    float split_depth    = asfloat(0xFFFFFFFFu);
    bool  split_active   = false;
    if (has_split_flag)
    {
        split_depth  = t_split_depth.Load(int3(px, py, 0)).x;
        split_active = (asuint(split_depth) != 0xFFFFFFFFu);
    }

    // Pack pixel coords & flags into 1 VGPR across the entire raymarch loop.
    uint px_py_flags = (px & 0x3FFFu) | ((py & 0x3FFFu) << 14u)
                     | (is_slice_writer ? 0x80000000u : 0u)
                     | (split_active    ? 0x40000000u : 0u);

    // Wave-uniform raw buffer loads shared across march and post-march.
    float  inv_slice_max = rcp(t129.Load<float>(576u + shift_t129));
    float  slice_scale   = 68.0f * t129_592.x;
    float3 c_t130        = t130.Load<float3>(0u + shift_t130); // .x=volgi_scale, .y=exp_scale, .z=sky/water_gain

    // March outputs (initialized to exact skip-march values).
    float3 inscatter       = float3(0.0f, 0.0f, 0.0f);
    float3 trans           = float3(1.0f, 1.0f, 1.0f);
    float3 split_inscatter = float3(0.0f, 0.0f, 0.0f);
    float3 split_trans     = float3(1.0f, 1.0f, 1.0f);
    float3 vel_acc         = float3(0.0f, 0.0f, 0.0f);
    float  vel_w_acc       = 0.0f;
    float  max_dens        = 0.0f;
    float  w_sum_acc       = 0.0f;
    float  w_depth_sum     = 0.0f;
    float  avg_depth       = t_start;
    float  water_hit_out   = 0.0f;
    float  t_final         = t_start;
    int    prev_slice      = 0;
    uint   loop_state      = 0u; // [15:0]=iter, [31]=split_done

    if ((cb129[65].z < 1.0f) && (t_start <= t_max))
    {
        // Pre-loop wave-uniform rawBufferLoads ONLY (ZERO rawBufferLoads inside march or sun-shadow loops!).
        float  c_cloud_z_max   = t128.Load<float>(1756u + shift_t128);
        bool   c_csm0_valid    = (t128.Load(1324u + shift_t128) == 0x3F800000u);
        float  c_emissive_max  = t128.Load<float>(1224u + shift_t128);

        float2 c_volgi_log     = t129.Load<float2>(1024u + shift_t129);
        float  c_inv_volgi_z   = rcp((float)t129.Load(1012u + shift_t129));
        float3 c_sky_map       = t129.Load<float3>(1996u + shift_t129);

        float4 c_sun_col4      = t131.Load<float4>(144u + shift_t131); // .xyz=sun_color, .w=vol_sun_gain
        float  c_sun_intensity = t131.Load<float>(240u  + shift_t131);
        float3 c_sun_dir       = t133.Load<float3>(272u + shift_t133);

        // Hot loop-invariant reciprocals + 3D erosion @code offsets (zero i64 in loop).
        float  c_inv_h_falloff = rcp(asfloat(0x33D6BF95u) + cb129[167].w);
        float  c_inv_step_dist = rcp(cb129[65].w);
        uint   c_code_base     = (uint)(asint(cb129[31].z) * 3);
        float3 c_ero_off0      = float3(
            asfloat(c_code[min(((c_code_base + 0u) + 4u) & 0x3FFFFFFFu, 69u)]),
            asfloat(c_code[min(((c_code_base + 1u) + 4u) & 0x3FFFFFFFu, 69u)]),
            asfloat(c_code[min(((c_code_base + 2u) + 4u) & 0x3FFFFFFFu, 69u)])
        );
        float3 c_ero_off1      = float3(
            asfloat(c_code[min(((c_code_base + 3u) + 4u) & 0x3FFFFFFFu, 69u)]),
            asfloat(c_code[min(((c_code_base + 4u) + 4u) & 0x3FFFFFFFu, 69u)]),
            asfloat(c_code[min(((c_code_base + 5u) + 4u) & 0x3FFFFFFFu, 69u)])
        );

        // Pre-loop ray-direction phase functions & dual-lobe volumetric cloud phase.
        float  inv_len = rsqrt(max(a_ray, asfloat(0x00800000u)));
        float3 ray_n   = ray_dir * inv_len;
        float  cos_sun = clamp(mad(cb129[73].z, ray_n.z, mad(cb129[73].x, ray_n.x, cb129[73].y * ray_n.y)), -1.0f, 1.0f);
        float  abs_cos = abs(cos_sun);

        float  acos_p  = mad(abs_cos, mad(abs_cos, mad(abs_cos, asfloat(0xBC996E30u), asfloat(0x3D981627u)), asfloat(0xBE593484u)), asfloat(0x3FC90DA4u));
        float  acos_s  = sqrt(1.0f - abs_cos);
        float  acos_lo = acos_s * acos_p;
        float  acos_hi = mad(-acos_s, acos_p, asfloat(0x40490FDBu));

        float  phase_u = (cos_sun > 0.0f) ? 0.4375f : 0.5625f;
        float  phase_v = saturate(asfloat(0x403758B4u) * ((!(abs_cos >= 0.0f)) ? acos_hi : acos_lo));
        float3 fwd_lut_col = t_phase_lut.SampleLevel(s0, float2(phase_u, phase_v), 0.0f).xyz
                           * ((cos_sun > 0.0f) ? cb129[71].x : cb129[71].y);

        float  neg_2cos   = -(cos_sun + cos_sun);
        float  g1         = cb129[160].x;
        float  g1_sq      = g1 * g1;
        float  hg1_den    = exp2(1.5f * log2(mad(g1, neg_2cos, 1.0f + g1_sq)));
        float  hg1_scale  = cb129[160].y * (asfloat(0x3DA2F983u) * MulLegacy(1.0f - g1_sq, rcp(hg1_den)));

        float  g2         = cb130[6].w;
        float  g2_sq      = g2 * g2;
        float  rayleigh_f = mad(cos_sun, cos_sun, 1.0f);
        float  hg2_num    = (asfloat(0x3DF47645u) * (1.0f - g2_sq)) * rcp(2.0f + g2_sq) * rayleigh_f;
        float  hg2_den    = exp2(1.5f * log2(mad(neg_2cos, g2, 1.0f + g2_sq)));
        float  frox_phase2 = MulLegacy(hg2_num, rcp(hg2_den));
        float  frox_phase1 = asfloat(0x3D747645u) * rayleigh_f;
        float  mie_v      = saturate(asfloat(0x3FF47645u) * (((!(-0.0f >= cos_sun)) ? acos_hi : acos_lo) + asfloat(0xBF060A92u)));

        // Volumetric cloud dual-lobe Cornette-Shanks + HG phase function (pre-loop!).
        float vol_phase;
        {
            float p_param = cb129[126].w;
            float g_fwd   = exp2(asfloat(0xBE1256A2u) * rcp(p_param + asfloat(0xBFD5F506u)));
            float c_cor   = exp2(asfloat(0x40A758F9u) - asfloat(0x413F6CF1u) * rcp(p_param + asfloat(0x40B0E76Du)));
            float w_mix   = exp2(asfloat(0xBF75EEB0u) - asfloat(0x3F5D4290u) * rcp(p_param + asfloat(0xBF243EC9u)));
            float g_bck   = exp2(asfloat(0xBF1E6B0Du) - asfloat(0x404BC226u) * rcp(p_param + asfloat(0x407A4231u)));

            float gf2     = g_fwd * g_fwd;
            float hg_f_d  = exp2(1.5f * log2(mad(neg_2cos, g_fwd, 1.0f + gf2)));
            float hg_f    = MulLegacy(asfloat(0x3DA2F983u) * (1.0f - gf2), rcp(hg_f_d));

            float gb2     = g_bck * g_bck;
            float hg_b_d  = exp2(1.5f * log2(mad(neg_2cos, g_bck, 1.0f + gb2)));
            float hg_b    = MulLegacy(asfloat(0x3DA2F983u) * (1.0f - gb2), rcp(hg_b_d));

            float cor_num = hg_b * mad(cos_sun * cos_sun, c_cor, 1.0f);
            float cor_den = mad(1.0f + (gb2 + gb2), asfloat(0x3EAAAAABu) * c_cor, 1.0f);
            vol_phase     = mad(w_mix, mad(cor_num, rcp(cor_den), -hg_f), hg_f);
        }

        // Single scalar for CSM sample curve.
        float  csm_dot       = mad(ray_n.z, -c_sun_dir.z, mad(ray_n.x, -c_sun_dir.x, ray_n.y * -c_sun_dir.y));
        float  csm_acos      = mad(mad(csm_dot * csm_dot, asfloat(0xBF32B8B7u), asfloat(0xBF5F66E8u)), csm_dot, asfloat(0x3FC90FDBu));
        float  csm_ang_t     = saturate(mad(asfloat(0xBEA2F983u), csm_acos, 1.0f));
        float  csm_samp_near = mad(csm_ang_t, cb129[178].y - 2.0f, 2.0f);

        float  t_curr      = t_start;
        float  step_size   = asfloat(0x3DCCCCCDu);
        float  step_budget = cb129[145].y;

        [loop]
        while (true)
        {
            float  dt       = min(step_size, max(asfloat(0x3C23D70Au), t_max - t_curr));
            float  t_sample = min(t_max, mad(dt, jitter, t_curr));
            float3 pos      = mad(t_sample, ray_dir, -cb131[12].xyz);

            // Planet radius distance + saturated normalized cloud-layer height.
            float  planet_dist;
            float  h_sat;
            {
                float  pr = cb129[145].z;
                float3 po = float3(pos.x - t129_592.z, pos.y - t129_592.w, pr + pos.z);
                planet_dist = sqrt(mad(po.z, po.z, mad(po.x, po.x, po.y * po.y)));
                h_sat = saturate(((planet_dist - pr) - cb129[62].x) * cb129[62].z);
            }

            // Planet-km horizon shadow factor.
            float planet_sun;
            {
                float  pkm = cb130[2].x;
                float3 p_km = float3(asfloat(0x3A83126Fu) * pos.x, asfloat(0x3A83126Fu) * pos.y, mad(asfloat(0x3A83126Fu), pos.z, pkm));
                float  r_km = sqrt(mad(p_km.z, p_km.z, mad(p_km.x, p_km.x, p_km.y * p_km.y)));
                if (r_km <= (pkm + asfloat(0x3D4CCCCDu)))
                {
                    float inv_r   = rcp(r_km);
                    float top_rel = cb130[5].x - pkm;
                    float alt_c   = clamp(r_km - pkm, min(asfloat(0x3D4CCCCDu), top_rel), max(asfloat(0x3D4CCCCDu), top_rel));
                    float r_cl    = pkm + alt_c;
                    p_km = float3(
                        r_cl * MulLegacy(p_km.x, inv_r),
                        r_cl * MulLegacy(p_km.y, inv_r),
                        r_cl * MulLegacy(p_km.z, inv_r)
                    );
                }
                float3 sdir = cb129[73].xyz;
                float  d_sun = mad(sdir.z, p_km.z, mad(sdir.x, p_km.x, sdir.y * p_km.y));
                float3 perp  = mad(-d_sun, sdir, p_km);
                float  perp_len = sqrt(mad(perp.z, perp.z, mad(perp.x, perp.x, perp.y * perp.y)));
                planet_sun = max((d_sun > 0.0f) ? 1.0f : 0.0f, saturate((1.0f - pkm) + perp_len));
            }

            // Sample 5 froxel 3D volumes + compute froxel emissive/scatter/extinction.
            float3 frox_emis;
            float3 frox_scat;
            float3 ext_rgb;
            {
                float  frox_w = sqrt(cb129[128].w * t_sample);
                float3 frox0  = t_froxel0.SampleLevel(s1, float3(uv_x, uv_y, frox_w), 0.0f).xyz;
                float3 frox1  = t_froxel1.SampleLevel(s1, float3(uv_x, uv_y, frox_w), 0.0f).xyz;
                float3 frox2  = t_froxel2.SampleLevel(s1, float3(uv_x, uv_y, frox_w), 0.0f).xyz;
                float3 frox3  = t_froxel3.SampleLevel(s1, float3(uv_x, uv_y, frox_w), 0.0f).xyz;
                float3 frox4  = t_froxel4.SampleLevel(s1, float3(uv_x, uv_y, frox_w), 0.0f).xyz;

                float4 c11 = cb130[11];
                float3 c14 = cb130[14].xyz;
                float2 c12 = cb130[12].xy;
                float  t_sat = saturate(c14.x * t_sample);
                float  k_term = c11.w * (c11.z - t_sat);
                float  w_curve = (t_sat < c11.z)
                    ? MulLegacy(c11.z * t_sat, rcp(k_term + t_sat))
                    : mad((1.0f - c11.z) * (t_sat - 1.0f), rcp((asfloat(0x3F800008u) - t_sat) - k_term), 1.0f);
                float  d_mul   = mad(c11.y - 1.0f, saturate(w_curve), 1.0f);
                float  h_mul   = mad(c12.y - c12.x, saturate(mad(planet_dist, c14.y, c14.z)), c12.x);
                float  d_scale = (asfloat(0x38D1B717u) * d_mul) * h_mul;

                float3 frox_lit = mad(mad(frox1, frox_phase2, frox0 * frox_phase1), planet_sun, frox4);
                frox_emis = (frox_lit * d_scale) * cb129[162].xyz;
                frox_scat = frox2 * d_scale;
                ext_rgb   = frox3 * d_scale;
            }

            float frox_max = max(max(frox_scat.x, frox_scat.y), frox_scat.z);

            // 4-layer 3D Volumetric Clouds density & wind velocity.
            float3 vol_scat  = float3(0.0f, 0.0f, 0.0f);
            float3 vol_alb   = float3(0.0f, 0.0f, 0.0f);
            float3 vel_sum   = float3(0.0f, 0.0f, 0.0f);
            float  vel_w     = 0.0f;
            float  vol_dens  = 0.0f;
            float  w_sum_vf  = frox_max;
            if ((h_sat > 0.0f) && (h_sat < cb129[178].x))
            {
                float  w_sc = cb129[63].x;
                float4 w_raw = t_weather_3d.SampleLevel(s2, float3(mad(w_sc, pos.x, 0.5f), mad(w_sc, pos.y, 0.5f), h_sat), 0.0f);
                float  v_d = 0.0f;
                if ((w_raw.x > 0.0f) || (w_raw.y > 0.0f) || (w_raw.z > 0.0f) || (w_raw.w > 0.0f))
                {
                    float3 rel_p = cb131[12].xyz + pos;
                    float  r_dist = sqrt(mad(rel_p.z, rel_p.z, mad(rel_p.x, rel_p.x, rel_p.y * rel_p.y)));
                    float4 w_cov = w_raw * saturate(32.0f * h_sat);

                    float  curl_f = saturate(mad(r_dist, cb129[164].x, cb129[164].y));
                    float2 disp = float2(0.0f, 0.0f);
                    if (curl_f > 0.0f)
                    {
                        float2 c_s = t_curl_3d.SampleLevel(s3, mad(cb129[164].z, pos, cb129[126].xyz), 0.0f).xy;
                        float  w_tot = (w_cov.x + w_cov.y) + (w_cov.z + w_cov.w);
                        float4 c163 = cb129[163];
                        float  w_num = mad(c163.z, w_cov.z, mad(c163.w, w_cov.w, mad(c163.x, w_cov.x, c163.y * w_cov.y)));
                        float  amp   = MulLegacy(w_num, rcp(w_tot)) * curl_f;
                        disp = (c_s - 0.5f) * amp;
                    }

                    float3 p_d = float3(pos.x + disp.x, pos.y + disp.y, pos.z + disp.x);
                    float3 c150 = cb129[150].xyz;
                    float2 n0_s = t_curl_3d.SampleLevel(s4, mad(c150.x, p_d, cb129[123].xyz), 0.0f).xy;
                    float2 n1_s = t_curl_3d.SampleLevel(s4, mad(c150.y, p_d, cb129[124].xyz), 0.0f).xy;
                    float2 n2_s = float2(0.5f, 0.5f);
                    if (r_dist < abs(cb129[128].y))
                    {
                        n2_s = t_curl_3d.SampleLevel(s4, mad(c150.z, p_d, cb129[125].xyz), 0.0f).xy;
                    }

                    float3 n_a = mad(float3(n0_s.x, n1_s.x, n2_s.x), 2.0f, -1.0f);
                    float3 n_b = mad(float3(n0_s.y, n1_s.y, n2_s.y), 2.0f, -1.0f);

                    if (w_cov.x > 0.0f) v_d = max(v_d, EvalCloudLayer3Oct(w_cov.x, h_sat, n_a, n_b, 186u));
                    if (w_cov.y > 0.0f) v_d = max(v_d, EvalCloudLayer3Oct(w_cov.y, h_sat, n_a, n_b, 193u));
                    if (w_cov.z > 0.0f) v_d = max(v_d, EvalCloudLayer3Oct(w_cov.z, h_sat, n_a, n_b, 200u));
                    if (w_cov.w > 0.0f) v_d = max(v_d, EvalCloudLayer3Oct(w_cov.w, h_sat, n_a, n_b, 207u));
                }
                vol_dens = saturate(v_d);
                vol_scat = cb129[53].xyz * vol_dens;
                float3 c59 = cb129[59].xyz;
                ext_rgb  = mad(c59, vol_dens, ext_rgb);
                float  vol_max = max(max(vol_scat.x, vol_scat.y), vol_scat.z);
                vol_alb  = cb129[41].xyz * vol_max;
                w_sum_vf = vol_max + frox_max;
                float3 ve = c59 * vol_max;
                vel_w    = sqrt(mad(ve.z, ve.z, mad(ve.x, ve.x, ve.y * ve.y)));
                vel_sum  = vel_w * (-cb129[122].xyz);
            }

            // Height-fog / ground-cloud layer.
            float3 cloud_scat = float3(0.0f, 0.0f, 0.0f);
            float3 cloud_alb  = vol_alb;
            float2 cloud_ero  = float2(0.0f, 0.0f);
            float  cloud_max  = 0.0f;
            float  cloud_mask = 1.0f;
            float  water_hit  = 0.0f;
            if (pos.z < c_cloud_z_max)
            {
                float  curl_amp = cb129[123].w * saturate(mad(t_sample, cb129[164].x, cb129[164].y));
                float2 disp = float2(0.0f, 0.0f);
                if (curl_amp > 0.0f)
                {
                    float2 cs = t_curl_3d.SampleLevel(s3, mad(cb129[165].z, pos, cb129[127].xyz), 0.0f).xy;
                    disp = (cs - 0.5f) * curl_amp;
                }
                float2 c33 = cb129[33].xy;
                float2 c34 = cb129[34].xy;
                float3 hm = t_cloud_hmap.SampleLevel(s5, float2(mad(c33.x, pos.x + disp.x, c34.x), mad(-c33.y, pos.y + disp.y, 1.0f - c34.y)), 0.0f).xyz;

                float z_disp = pos.z + disp.x;
                float cloud_dens = saturate(MulLegacy(hm.x - z_disp, c_inv_h_falloff)) * hm.z;
                if (t_curr > c_water_far)
                {
                    water_hit = ((z_disp < hm.y) && (hm.y > 0.0f)) ? 1.0f : 0.0f;
                }
                cloud_mask = (pos.z < (hm.y - cb129[179].x)) ? 0.0f : 1.0f;

                if (cloud_dens > 0.0f)
                {
                    ext_rgb    = mad(cb129[57].xyz, cloud_dens, ext_rgb);
                    cloud_scat = cb129[51].xyz * cloud_dens;
                    cloud_max  = max(max(cloud_scat.x, cloud_scat.y), cloud_scat.z);
                    cloud_ero  = cb129[45].xy * cloud_max;
                    cloud_alb  = mad(cb129[39].xyz, cloud_max, vol_alb);
                }
            }

            // Phase / erosion weight normalization.
            float p_g    = mad(cb129[72].y, cloud_max, cb129[72].x * frox_max);
            float p_ero  = cb129[32].w * cloud_max;
            float w_sum  = cloud_max + w_sum_vf;
            float w_norm = 1.0f;
            if (WaveActiveAnyTrue(w_sum > 0.0f))
            {
                if (w_sum > 0.0f)
                {
                    float inv_w = rcp(w_sum);
                    p_g       = MulLegacy(p_g, inv_w);
                    w_norm    = w_sum * inv_w;
                    p_ero     = MulLegacy(p_ero, inv_w);
                    cloud_ero = float2(MulLegacy(cloud_ero.x, inv_w), MulLegacy(cloud_ero.y, inv_w));
                    cloud_alb = float3(MulLegacy(cloud_alb.x, inv_w), MulLegacy(cloud_alb.y, inv_w), MulLegacy(cloud_alb.z, inv_w));
                }
            }

            // 3D noise erosion.
            {
                float fade_3d = saturate(mad(cb129[31].x, t_curr, cb129[31].y));
                if ((fade_3d < 1.0f) && (cloud_ero.x != 0.0f) && (cloud_ero.y != 0.0f))
                {
                    float  ero_w   = cb129[31].w;
                    float3 ero_vel = cb129[32].xyz * p_ero;
                    float2 ero_f   = cb129[30].zw;
                    float3 base_p  = float3(ero_f.x * pos.x, ero_f.x * pos.y, ero_f.y * pos.z);

                    float3 uvw0 = mad(c_ero_off0, p_ero, mad(base_p, 4.0f, -(ero_w * ero_vel)));
                    float3 uvw1 = mad(c_ero_off1, p_ero, mad(base_p, 4.0f, -((ero_w - 1.0f) * ero_vel)));
                    float  n0 = t_erosion_3d.SampleLevel(s4, uvw0, 0.0f).x;
                    float  n1 = t_erosion_3d.SampleLevel(s4, uvw1, 0.0f).x;

                    float  n_t = saturate(MulLegacy(mad(ero_w, n1 - n0, n0 - cloud_ero.x), rcp(cloud_ero.y)));
                    float  ss  = (n_t * n_t) * mad(-2.0f, n_t, 3.0f);
                    float  ero_mul = mad(1.0f - ss, fade_3d, ss);
                    ext_rgb    *= ero_mul;
                    cloud_scat *= ero_mul;
                }
            }

            // Cloud shadow map projection.
            float cloud_sh;
            float cs_tr;
            float cs_edge;
            {
                float3 rel_pos = cb131[12].xyz + pos;
                float4 r33 = cb128[33];
                float4 r34 = cb128[34];
                float4 r35 = cb128[35];
                float cs_u = r33.w + mad(r33.z, rel_pos.z, mad(r33.y, rel_pos.y, r33.x * rel_pos.x));
                float cs_v = r34.w + mad(r34.z, rel_pos.z, mad(r34.y, rel_pos.y, r34.x * rel_pos.x));
                float cs_z = r35.w + mad(r35.z, rel_pos.z, mad(r35.y, rel_pos.y, r35.x * rel_pos.x));
                float ax = abs(mad(cs_u, 2.0f, -1.0f));
                float ay = abs(mad(cs_v, 2.0f, -1.0f));

                float  edge_fade = 1.0f;
                float3 cs_tex    = float3(0.0f, 0.0f, 0.0f);
                if (!((ay > 1.0f) || (ax > 1.0f)))
                {
                    cs_tex    = t_cloud_shadow.SampleLevel(s0, float2(cs_u, cs_v), 1.0f).xyz;
                    edge_fade = saturate(10.0f * (max(ax, ay) + asfloat(0xBF666666u)));
                }
                float cs_od     = min(cs_tex.z, max(0.0f, mad(cs_tex.y, cs_z, -cs_tex.x)));
                float cs_tr_raw = exp2(asfloat(0xBFB8AA3Bu) * cs_od) + cb129[68].y;
                cs_tr    = saturate(cs_tr_raw);
                cs_edge  = saturate(1.0f - cs_tr_raw) * edge_fade;
                cloud_sh = mad(cb129[68].z - cs_tr, edge_fade, cs_tr);
            }

            float shadow_base = saturate(mad(t_curr, cb129[185].z, cb129[185].w)) * w_norm;
            bool  csm_enabled = (asuint(cb128[3].w) != 0u);

            // Cascaded Shadow Maps (structured single-sample vs multi-sample, tracking both shadow_rgb and csm_raw_rgb).
            float3 shadow_rgb  = float3(shadow_base, shadow_base, shadow_base);
            float3 csm_raw_rgb = float3(1.0f, 1.0f, 1.0f);
            if (csm_enabled)
            {
                shadow_rgb = float3(w_norm, w_norm, w_norm);
                if (t_sample < cb129[160].z)
                {
                    float n_samp = max(1.0f, round(mad(1.0f - csm_samp_near, saturate((t_curr - 16.0f) * asfloat(0x3D924925u)), csm_samp_near)));
                    if (n_samp > 1.0f)
                    {
                        float3 lp0    = LightSpacePos(cb131[12].xyz + mad(t_curr,      ray_dir, -cb131[12].xyz));
                        float3 lp1    = LightSpacePos(cb131[12].xyz + mad(t_curr + dt, ray_dir, -cb131[12].xyz));
                        float3 d_lp   = lp1 - lp0;
                        float  inv_n  = rcp(n_samp);
                        float  n_m1   = n_samp - 1.0f;
                        float3 lp_s   = mad(jitter * inv_n, d_lp, lp0);
                        float3 d_span = d_lp * (n_m1 * inv_n);

                        CascadeSample cs_s = SelectCascade(lp_s, c_csm0_valid, true);
                        bool in_csm_s = (cs_s.z >= 0.0f) && (cs_s.z <= 1.0f) && (abs(cs_s.m) <= 0.5f);

                        if (in_csm_s)
                        {
                            CascadeSample cs_c = SelectCascade(LightSpacePos(cb131[12].xyz + pos), c_csm0_valid, false);
                            float2 c_uv = float2(cs_c.u, cs_c.v_raw * 0.25f);
                            float3 csm_tint = float3(1.0f, 1.0f, 1.0f);
                            if (t_csm_mask.SampleLevel(s6, c_uv, 0.0f).x < cs_c.z)
                            {
                                csm_tint = t_csm_color.SampleLevel(s0, c_uv, 0.0f).xyz;
                            }

                            CascadeSample cs_e = SelectCascade(lp_s + d_span, c_csm0_valid, false);
                            float2 uv_s = float2(cs_s.u, cs_s.v_raw * 0.25f);
                            float2 uv_e = float2(cs_e.u, cs_e.v_raw * 0.25f);

                            float sh_acc = t_csm_depth.SampleCmpLevelZero(s7, uv_s, cs_s.z);
                            if (cs_s.casc == cs_e.casc)
                            {
                                if (n_m1 > 1.0f)
                                {
                                    float inv_nm1 = rcp(n_m1);
                                    float du = uv_e.x - uv_s.x;
                                    float dv = 0.25f * (cs_e.v_raw - cs_s.v_raw);
                                    float dz = cs_e.z - cs_s.z;
                                    for (uint k = 1u; k <= 4096u; ++k)
                                    {
                                        float sk = (float)k;
                                        float ft = sk * inv_nm1;
                                        sh_acc += t_csm_depth.SampleCmpLevelZero(s7, float2(mad(ft, du, uv_s.x), mad(ft, dv, uv_s.y)), mad(ft, dz, cs_s.z));
                                        if ((sk + 1.0f) >= n_m1) break;
                                    }
                                }
                                sh_acc += t_csm_depth.SampleCmpLevelZero(s7, uv_e, cs_e.z);
                            }
                            else
                            {
                                if (n_m1 > 1.0f)
                                {
                                    float inv_nm1 = rcp(n_m1);
                                    for (uint k = 1u; k <= 4096u; ++k)
                                    {
                                        float sk = (float)k;
                                        float ft = sk * inv_nm1;
                                        CascadeSample cs_i = SelectCascade(mad(ft, d_span, lp_s), c_csm0_valid, false);
                                        sh_acc += t_csm_depth.SampleCmpLevelZero(s7, float2(cs_i.u, cs_i.v_raw * 0.25f), cs_i.z);
                                        if ((sk + 1.0f) >= n_m1) break;
                                    }
                                }
                                sh_acc += t_csm_depth.SampleCmpLevelZero(s7, uv_e, cs_e.z);
                            }
                            shadow_rgb = csm_tint * (sh_acc * inv_n);
                        }
                    }
                    else
                    {
                        CascadeSample cs_c = SelectCascade(LightSpacePos(cb131[12].xyz + pos), c_csm0_valid, true);
                        bool in_csm = (cs_c.z >= 0.0f) && (cs_c.z <= 1.0f) && (abs(cs_c.m) <= 0.5f);
                        if (in_csm)
                        {
                            float2 c_uv = float2(cs_c.u, cs_c.v_raw * 0.25f);
                            float2 bnd  = t_csm_bounds.SampleLevel(s6, c_uv, 0.0f).xy;
                            if (cs_c.z > bnd.y)
                            {
                                shadow_rgb = float3(0.0f, 0.0f, 0.0f);
                            }
                            else
                            {
                                float3 csm_tint = float3(1.0f, 1.0f, 1.0f);
                                if (t_csm_mask.SampleLevel(s6, c_uv, 0.0f).x < cs_c.z)
                                {
                                    csm_tint = t_csm_color.SampleLevel(s0, c_uv, 0.0f).xyz;
                                }
                                if (cs_c.z < bnd.x)
                                {
                                    shadow_rgb = csm_tint;
                                }
                                else
                                {
                                    shadow_rgb = csm_tint * t_csm_depth.SampleCmpLevelZero(s7, c_uv, cs_c.z);
                                }
                            }
                        }
                    }
                    csm_raw_rgb = shadow_rgb;
                }
            }

            float3 sh_mix = mad(cb129[160].w, shadow_rgb - shadow_base, shadow_base);

            // Sky ambient + Volumetric GI + 1D transmittance + Phase + Volumetric cloud sun march + Ground bounce.
            float3 step_inscatter;
            {
                float3 rel_pos = cb131[12].xyz + pos;
                float2 sky_uv  = mad(c_sky_map.z, rel_pos.xy, c_sky_map.xy);
                float3 sky_top = t_sky_top.SampleLevel(s0, float3(sky_uv, 0.0f), 0.0f).xyz;
                float3 sky_bot = t_sky_bot.SampleLevel(s0, float3(sky_uv, 0.0f), 0.0f).xyz;
                float  sky_t   = saturate(cb129[134].w * pos.z);

                float3 amb_sky = mad(c_t130.z * (asfloat(0x3F62DFCFu) * (sky_top - sky_bot)), sky_t, c_t130.z * (asfloat(0x3F62DFCFu) * sky_bot));
                float3 amb_w   = amb_sky * w_norm;
                float  amb_len = sqrt(mad(amb_w.z, amb_w.z, mad(amb_w.x, amb_w.x, amb_w.y * amb_w.y)));

                float  gi_z   = MulLegacy(c_volgi_log.x, log2(mad(c_volgi_log.y, t_sample, 1.0f)));
                float3 gi_rgb = amb_w;
                if (gi_z < 1.0f)
                {
                    float  gi_w = max(0.0f, gi_z - c_inv_volgi_z);
                    float3 vgi  = max(0.0f, asfloat(0x3F62DFCFu) * t_volgi_3d.SampleLevel(s0, float3(uv_x, uv_y, gi_w), 0.0f).xyz);
                    float  gi_f = saturate(asfloat(0x419FFFFEu) * (gi_z + asfloat(0xBF733333u)));
                    gi_rgb = mad(mad(-c_t130.x, vgi, amb_sky), gi_f, c_t130.x * vgi) * w_norm;
                }

                float3 trans_1d   = t_trans_1d.SampleLevel(s0, exp2(0.25f * log2(asfloat(0x3903126Fu) * pos.z)), 0.0f).xyz;
                float3 sun_base_c = cb129[69].xyz * trans_1d;
                float3 amb_lit    = gi_rgb * (cb129[161].z * cloud_mask);

                float3 vol_amb = float3(0.0f, 0.0f, 0.0f);
                if (vol_dens > 0.0f)
                {
                    float w_sc = cb129[63].x;
                    vol_amb = t_vol_amb_3d.SampleLevel(s2, float3(mad(w_sc, pos.x, 0.5f), mad(w_sc, pos.y, 0.5f), h_sat), 0.0f).xyz * c_t130.z;
                }

                float  c_scat_max = max(max(cloud_scat.x, cloud_scat.y), cloud_scat.z);
                float  g_eff  = saturate(mad(cb129[148].z, c_scat_max, -1.0f) * -2.0f) * p_g;
                float  hg_den = exp2(1.5f * log2(mad(neg_2cos, g_eff, mad(g_eff, g_eff, 1.0f))));
                float  hg_val = asfloat(0x3DA2F983u) * MulLegacy(mad(-g_eff, g_eff, 1.0f), rcp(hg_den));

                float3 mie_col = float3(0.0f, 0.0f, 0.0f);
                if (cloud_alb.x > 0.0f)
                {
                    mie_col = t_phase_lut.SampleLevel(s0, float2(0.3125f * cloud_alb.y, mie_v), 0.0f).xyz * cloud_alb.x;
                }
                if (cloud_alb.z > 0.0f)
                {
                    float h_s = saturate(1.25f * h_sat);
                    mie_col = mad(fwd_lut_col * cloud_alb.z, h_s, mie_col);
                }

                float  mie_w      = saturate((cloud_sh - 0.5f) * 2.0f);
                float3 mie_scaled = mie_w * mie_col;
                float3 phase_rgb  = mie_scaled + hg_val;
                float3 sun_direct = ((sh_mix * cloud_sh) * sun_base_c) * c_sun_intensity * phase_rgb;
                float3 sun_ms_base = c_sun_col4.xyz * (((cloud_mask * hg1_scale) * sh_mix) * amb_len);
                float3 sun_ms     = sun_ms_base * mad(0.5f, 1.0f - cloud_sh, cloud_sh);

                // Volumetric cloud sun self-shadow march & multi-scattering.
                float3 vol_lit = float3(0.0f, 0.0f, 0.0f);
                if (vol_dens > 0.0f)
                {
                    float tr_m  = max(max(trans.x, trans.y), trans.z);
                    int   n_sun = (int)max(4.0f, (8.0f * saturate(mad(asfloat(0xB951B717u), t_sample, 1.0f))) * sqrt(tr_m));
                    float3 sun_tr = float3(1.0f, 1.0f, 1.0f);
                    if (n_sun > 0)
                    {
                        float  inv_ns    = rcp((float)n_sun);
                        float3 sun_dir_c = cb129[74].xyz;
                        float4 l_scales  = float4(cb129[192].x, cb129[199].x, cb129[206].x, cb129[213].x);
                        float  pr        = cb129[145].z;
                        float2 c62_xz    = cb129[62].xz;
                        float  s_prev    = 0.0f;
                        int    max_s     = min(n_sun, 4096);

                        [loop]
                        for (int k = 0; k < max_s; ++k)
                        {
                            float  u_s    = MulLegacy((float)k + 0.5f, inv_ns);
                            float  s_dist = 500.0f * (u_s * u_s);
                            float3 sp     = mad(sun_dir_c, s_dist, pos);
                            float3 spo    = float3(sp.x - t129_592.z, sp.y - t129_592.w, pr + sp.z);
                            float  sh_sat = saturate(((sqrt(mad(spo.z, spo.z, mad(spo.x, spo.x, spo.y * spo.y))) - pr) - c62_xz.x) * c62_xz.y);

                            float3 s_ext = float3(0.0f, 0.0f, 0.0f);
                            if ((sh_sat > 0.0f) && (sh_sat < 1.0f))
                            {
                                float  w_sc = cb129[63].x;
                                float4 sw = t_weather_3d.SampleLevel(s2, float3(mad(w_sc, sp.x, 0.5f), mad(w_sc, sp.y, 0.5f), sh_sat), 0.0f);
                                float  sd = 0.0f;
                                if ((sw.x > 0.0f) || (sw.y > 0.0f) || (sw.z > 0.0f) || (sw.w > 0.0f))
                                {
                                    float2 c150_xy = cb129[150].xy;
                                    float2 sn0 = t_curl_3d.SampleLevel(s4, mad(c150_xy.x, sp, cb129[123].xyz), 2.0f).xy;
                                    float2 sn1 = t_curl_3d.SampleLevel(s4, mad(c150_xy.y, sp, cb129[124].xyz), 2.0f).xy;
                                    sw *= saturate(32.0f * sh_sat);
                                    float2 sna = mad(float2(sn0.x, sn1.x), 2.0f, -1.0f);
                                    float2 snb = mad(float2(sn0.y, sn1.y), 2.0f, -1.0f);

                                    if (sw.x > 0.0f) sd = max(sd, EvalCloudLayer2Oct(sw.x, sh_sat, sna, snb, 186u, l_scales.x));
                                    if (sw.y > 0.0f) sd = max(sd, EvalCloudLayer2Oct(sw.y, sh_sat, sna, snb, 193u, l_scales.y));
                                    if (sw.z > 0.0f) sd = max(sd, EvalCloudLayer2Oct(sw.z, sh_sat, sna, snb, 200u, l_scales.z));
                                    if (sw.w > 0.0f) sd = max(sd, EvalCloudLayer2Oct(sw.w, sh_sat, sna, snb, 207u, l_scales.w));
                                }
                                s_ext = cb129[59].xyz * saturate(sd);
                            }

                            float3 st = exp2((asfloat(0xBFB8AA3Bu) * (s_dist - s_prev)) * s_ext);
                            sun_tr = float3(MulLegacy(sun_tr.x, st.x), MulLegacy(sun_tr.y, st.y), MulLegacy(sun_tr.z, st.z));
                            if ((sun_tr.x == 0.0f) || (sun_tr.y == 0.0f) || (sun_tr.z == 0.0f))
                            {
                                break;
                            }
                            s_prev = s_dist;
                        }
                    }

                    float3 st_s    = sun_tr + asfloat(0xBC23D70Au);
                    float3 t_hi    = saturate(st_s * asfloat(0x3F814AFDu));
                    float3 t_lo    = saturate(mad(st_s, asfloat(0xBF814AFDu), 1.0f));
                    float3 t_ms    = mad(0.5f, t_lo, t_hi);
                    float  cs_f    = saturate(asfloat(0x3F8E38E4u) * ((cs_tr + asfloat(0xBDCCCCCDu)) + cs_edge));
                    float3 csm_cs  = csm_raw_rgb * cs_f;
                    float3 amb_att = mad(abs(cb129[69].w), mad(cs_f, csm_raw_rgb, -1.0f), 1.0f);
                    float3 amb_w3  = mad(0.75f, mad(-amb_att, t_hi, 1.0f), amb_att * t_hi);

                    float  vs_max  = max(max(vol_scat.x, vol_scat.y), vol_scat.z);
                    float3 c130_w  = saturate(mad(vs_max, cb129[130].xyz, cb129[131].xyz));
                    float  ph_iso  = mad(asfloat(0x3EA2F983u), c130_w.y, c130_w.x * vol_phase);
                    float3 sun_dv  = ((c_sun_col4.w * sun_base_c) * t_hi) * (mie_scaled + ph_iso);
                    vol_lit = mad(vol_amb * c130_w.z, amb_w3, mad(sun_dv, csm_cs, t_ms * sun_ms_base));
                }

                // Ground bounce albedo map.
                float4 c139 = cb129[139];
                float4 c140 = cb129[140];
                float3 c137 = cb129[137].yzw;
                float  g_lod = max(0.0f, cb129[148].w + (1.0f + log2(MulLegacy(pos.z, rcp(cb129[138].z)))));
                float3 g_tex = t_ground_albedo.SampleLevel(s5, float2(mad(c139.z, pos.x, c139.x), mad(c139.w, pos.y, c139.y)), g_lod).xyz;
                float  g_dist = sqrt(mad(rel_pos.z, rel_pos.z, mad(rel_pos.x, rel_pos.x, rel_pos.y * rel_pos.y)));
                float  g_fade = mad(c140.w - c140.z, saturate(mad(g_dist, c140.x, c140.y)), c140.z);
                float  g_att  = exp2(MulLegacy(c137.z, log2(saturate(1.0f - mad(c137.y, pos.z, c137.x)))));
                float3 g_col  = mad(cb129[136].xyz, g_tex, cb129[180].yzw);

                float  rad_fade = 1.0f;
                float4 c141 = cb129[141];
                if (c141.z != -1.0f)
                {
                    float2 dxy = pos.xy - c141.xy;
                    float  rt  = saturate(MulLegacy(mad(c141.z, sqrt(mad(dxy.x, dxy.x, dxy.y * dxy.y)), -c141.w), rcp(1.0f - c141.w)));
                    rad_fade = mad(rt * rt, mad(-2.0f, rt, 3.0f), asfloat(0x38D1B717u));
                }
                float3 ground_lit = float3(
                    MulLegacy(g_col.x, g_att),
                    MulLegacy(g_col.y, g_att),
                    MulLegacy(g_col.z, g_att)
                ) * (g_fade * rad_fade);

                float  csm_amb_w = csm_enabled ? 1.0f : w_norm;
                float3 frox_amb  = mad(ground_lit * cloud_mask, csm_amb_w, cb129[162].w * amb_lit);
                float3 cloud_tot = mad(mad(csm_amb_w, ground_lit, sun_direct), cloud_mask, amb_lit + sun_ms);
                float  cs_emis_w = saturate((cloud_sh - 0.25f) * asfloat(0x3FAAAAABu));
                float3 emis_cl   = clamp((frox_emis * sh_mix) * cs_emis_w, min(0.0f, c_emissive_max), max(0.0f, c_emissive_max));

                step_inscatter = mad(emis_cl * cloud_mask, csm_amb_w, mad(cloud_tot, cloud_scat, mad(frox_amb, frox_scat, vol_lit * vol_scat)));
            }

            float3 tot_scat      = (vol_scat + frox_scat) + cloud_scat;
            float  step_max_dens = max(max(tot_scat.x, tot_scat.y), tot_scat.z);

            float  t_next   = t_curr + dt;
            float3 ext_safe = max(asfloat(0x358637BDu), ext_rgb);
            float3 inv_ext  = rcp(ext_safe);

            // Split-depth sub-step integration.
            if ((t_curr < split_depth) && (split_depth < t_next))
            {
                float  sub_dt = split_depth - t_curr;
                float3 sub_tr = exp2((asfloat(0xBFB8AA3Bu) * sub_dt) * ext_rgb);
                float3 sub_sc = ((1.0f - sub_tr) * step_inscatter) * inv_ext;
                split_inscatter = mad(sub_sc, trans, inscatter);
                split_trans     = float3(MulLegacy(trans.x, sub_tr.x), MulLegacy(trans.y, sub_tr.y), MulLegacy(trans.z, sub_tr.z));
                loop_state     |= 0x80000000u;
            }

            // Full-step analytical integration + wind velocity accumulation.
            float3 step_tr = exp2((asfloat(0xBFB8AA3Bu) * dt) * ext_rgb);
            float3 step_sc = ((1.0f - step_tr) * step_inscatter) * inv_ext;
            inscatter      = mad(step_sc, trans, inscatter);
            trans          = float3(MulLegacy(trans.x, step_tr.x), MulLegacy(trans.y, step_tr.y), MulLegacy(trans.z, step_tr.z));

            float  sc_w    = max(asfloat(0x2B8CBCCCu), max(max(step_sc.x, step_sc.y), step_sc.z));
            w_depth_sum    = mad(sc_w, t_curr, w_depth_sum);
            w_sum_acc     += sc_w;

            float3 step_vel = float3(0.0f, 0.0f, 0.0f);
            if (vel_w > 0.0f)
            {
                float inv_vw = rcp(vel_w);
                step_vel = float3(MulLegacy(vel_sum.x, inv_vw), MulLegacy(vel_sum.y, inv_vw), MulLegacy(vel_sum.z, inv_vw));
            }
            vel_acc    = mad(step_vel, sc_w, vel_acc);
            vel_w_acc += sc_w;

            float tr_r2 = trans.x * trans.x;
            avg_depth   = mad(tr_r2 * tr_r2, t_curr - avg_depth, avg_depth);

            // Adaptive step size.
            float step_t_norm = saturate(MulLegacy(t_next, c_inv_step_dist));
            float next_step   = dt;
            if (step_t_norm < 1.0f)
            {
                float4 c154 = cb129[154];
                float  sd_z = MulLegacy(c154.w, log2(mad(c154.z, t_next, 1.0f)));
                float  sd_v = t_step_dens.SampleLevel(s0, float3(uv_x, uv_y, sd_z), 0.0f).x;
                float3 gdim = float3((float)asuint(cb129[155].x), (float)asuint(cb129[155].y), (float)asuint(cb129[155].z));
                int    tx   = (int)min(gdim.x - 1.0f, floor(gdim.x * uv_x));
                int    ty   = (int)min(gdim.y - 1.0f, floor(gdim.y * uv_y));
                int    tz   = (int)min(gdim.z - 1.0f, floor(gdim.z * sd_z));
                float  s_d  = t_step_dist.Load(int4(tx, ty, tz, 0)).x;

                float3 c153   = cb129[153].xyz;
                float  s_ramp = mad(mad(step_t_norm, c153.y - 1.0f, 1.0f), c153.x, asfloat(0xBDCCCCCDu));
                float  s_exp  = saturate(c154.y * (exp2(c154.x * t_next) - 1.0f));
                float  s_base = mad(s_exp, s_ramp, asfloat(0x3DCCCCCDu));

                float  z_lin  = (cb129[156].z * (float)tz) * cb129[155].w;
                float  z_off  = max(0.0f, mad(exp2(z_lin) - 1.0f, -cb129[157].x, t_next));
                float  bud_u  = saturate(mad(-saturate(1.0f - step_budget), step_t_norm, sd_v));
                step_budget   = max(0.0f, step_budget - bud_u);

                float  s_fine = mad(c153.z - 1.0f, bud_u, 1.0f) * s_base;
                float  tr_max = max(max(trans.x, trans.y), trans.z);
                float  s_dist = mad(asfloat(0x3DCCCCCDu), 1.0f - tr_max, 1.0f) * (s_d - z_off);
                next_step     = min(s_fine, s_dist);
            }

            // Froxel 3D slice stores (only for 3x3 max-depth owner pixel).
            if ((px_py_flags & 0x80000000u) != 0u)
            {
                int cur_slice = SliceOf(t_next, inv_slice_max, t129_592.y, slice_scale);
                if (prev_slice < cur_slice)
                {
                    uint cx = Div3Fast(px_py_flags & 0x3FFFu);
                    uint cy = Div3Fast((px_py_flags >> 14u) & 0x3FFFu);
                    do
                    {
                        u_froxel_inscatter[uint3(cx, cy, (uint)prev_slice)] = float4(inscatter, 0.0f);
                        u_froxel_trans[uint3(cx, cy, (uint)prev_slice)]     = float4(trans, 1.0f);
                        prev_slice++;
                    } while (prev_slice < cur_slice);
                }
            }

            // Track max density within max_dens_dist and test termination.
            if (t_next <= max_dens_dist)
            {
                max_dens = max(max_dens, step_max_dens);
            }

            uint next_iter = (loop_state & 0xFFFFu) + 1u;
            loop_state = (loop_state & 0x80000000u) | next_iter;
            float t_thr = cb129[65].z;
            bool trans_done = (trans.x <= t_thr) && (trans.y <= t_thr) && (trans.z <= t_thr);
            if ((water_hit != 0.0f) || (t_next > t_max) || trans_done || (next_iter > 9999u))
            {
                water_hit_out = water_hit;
                t_final = t_next;
                break;
            }
            t_curr    = t_next;
            step_size = max(asfloat(0x3DCCCCCDu), next_step);
        }
    }

    uint out_px = px_py_flags & 0x3FFFu;
    uint out_py = (px_py_flags >> 14u) & 0x3FFFu;

    // Fill remaining froxel 3D slices up to 68.
    if ((px_py_flags & 0x80000000u) != 0u)
    {
        if (prev_slice < 68)
        {
            uint cx = Div3Fast(out_px);
            uint cy = Div3Fast(out_py);
            int end_slice = SliceOf(t_max, inv_slice_max, t129_592.y, slice_scale);
            for (int z = prev_slice; z < 68; ++z)
            {
                u_froxel_inscatter[uint3(cx, cy, (uint)z)] = float4(inscatter, 0.0f);
                u_froxel_trans[uint3(cx, cy, (uint)z)]     = float4(trans, (z > end_slice) ? 0.0f : 1.0f);
            }
        }
    }

    // Transmittance remap by 1 / (1 - t_thresh), clearing sign bit on +/-inf.
    float t_thresh  = cb129[65].z;
    float inv_t_rem = rcp(1.0f - t_thresh);
    if (isinf(inv_t_rem))
    {
        inv_t_rem = asfloat(asuint(inv_t_rem) & 0x7FFFFFFFu);
    }
    float3 trans_rem = saturate(float3(
        MulLegacy(trans.x - t_thresh, inv_t_rem),
        MulLegacy(trans.y - t_thresh, inv_t_rem),
        MulLegacy(trans.z - t_thresh, inv_t_rem)
    ));
    float3 split_trans_rem = saturate(float3(
        MulLegacy(split_trans.x - t_thresh, inv_t_rem),
        MulLegacy(split_trans.y - t_thresh, inv_t_rem),
        MulLegacy(split_trans.z - t_thresh, inv_t_rem)
    ));

    // Water / cloud-base bounce when march hit water past c_water_far.
    float2 cb129_161xy = cb129[161].xy;
    if ((t_final > c_water_far) && (water_hit_out > 0.0f))
    {
        float2 wb_scale = t128.Load<float2>(1760u + shift_t128);
        float2 wb_off   = t128.Load<float2>(1772u + shift_t128);
        float2 wb_uv    = mad(wb_scale, mad(t_final, ray_dir.xy, -cb131[12].xy), wb_off);
        float3 wb_col   = t_water_bounce.SampleLevel(s0, wb_uv, 0.0f).xyz * c_t130.z;
        float  wb_max   = max(max(wb_col.x, wb_col.y), wb_col.z);
        float  wb_fade  = max(asfloat(0x3D4CCCCDu), saturate(mad(t_final, cb129_161xy.x, cb129_161xy.y)));

        inscatter   = mad(wb_col * trans_rem, wb_fade, inscatter);
        w_sum_acc  += wb_max;
        w_depth_sum = mad(wb_max, t_final, w_depth_sum);
        trans_rem   = float3(0.0f, 0.0f, 0.0f);
        avg_depth   = t_final;
    }

    // Select split outputs vs full outputs.
    bool   use_split     = ((loop_state & 0x80000000u) != 0u) || ((px_py_flags & 0x40000000u) == 0u);
    float3 out_split_ins = use_split ? split_inscatter : inscatter;
    float3 out_split_tr  = use_split ? split_trans_rem : trans_rem;

    // Far transmittance fade for depth_center < 2 * cb129[145].w.
    float3 out_trans = trans_rem;
    if (depth_center < (cb129[145].w + cb129[145].w))
    {
        float f = max(asfloat(0x3D4CCCCDu), saturate(mad(depth_center, cb129_161xy.x, cb129_161xy.y)));
        out_trans *= f;
    }

    // Motion vector + weighted depth + cloud wind velocity reprojection.
    float avg_d    = (w_sum_acc > 0.0f) ? MulLegacy(w_depth_sum, rcp(w_sum_acc)) : w_depth_sum;
    float fallback = (avg_depth > t_start) ? min(avg_depth, depth_center) : depth_center;
    float reproj_d = ((w_sum_acc > 0.0f) || (w_sum_acc < 0.0f)) ? avg_d : fallback;

    float3 vel_off = float3(0.0f, 0.0f, 0.0f);
    if (vel_w_acc > 0.0f)
    {
        float inv_vwa = rcp(vel_w_acc);
        vel_off = float3(MulLegacy(vel_acc.x, inv_vwa), MulLegacy(vel_acc.y, inv_vwa), MulLegacy(vel_acc.z, inv_vwa));
    }

    float3 rp     = cb131[12].xyz + (mad(reproj_d, ray_dir, -cb131[12].xyz) + vel_off);
    float4 m0     = cb131[26];
    float4 m1     = cb131[27];
    float4 m2     = cb131[28];
    float4 m3     = cb131[29];
    float  clip_x = m3.x + mad(m2.x, rp.z, mad(m1.x, rp.y, m0.x * rp.x));
    float  clip_y = m3.y + mad(m2.y, rp.z, mad(m1.y, rp.y, m0.y * rp.x));
    float  clip_w = m3.w + mad(m2.w, rp.z, mad(m1.w, rp.y, m0.w * rp.x));
    float  inv_cw = rcp(clip_w);
    float  mv_x   = mad( 0.5f, MulLegacy(clip_x, inv_cw), 0.5f - uv_x);
    float  mv_y   = mad(-0.5f, MulLegacy(clip_y, inv_cw), 0.5f - uv_y);

    float  split_fade = max(asfloat(0x3D4CCCCDu), saturate(mad(split_depth, cb129_161xy.x, cb129_161xy.y)));
    float  avg_weight = w_sum_acc * rcp(max(1.0f, (float)(loop_state & 0xFFFFu)));

    // Write all 8 2D UAV targets.
    uint2  out_xy    = uint2(out_px, out_py);
    float3 out_ins_s = inscatter * c_t130.y;
    u_out_inscatter[out_xy]    = float4(out_ins_s, 0.0f);
    u_split_inscatter[out_xy]  = float4(out_split_ins * c_t130.y, 0.0f);
    u_out_trans[out_xy]        = float4(out_trans, 0.0f);
    u_split_trans[out_xy]      = float4(out_split_tr * split_fade, 0.0f);
    u_out_motion_depth[out_xy] = float4(mv_x, mv_y, avg_d, avg_weight);

    float4 old3 = u_rmw_max_dens[out_xy];
    u_rmw_max_dens[out_xy] = float4(max(asfloat(0x358637BDu), max_dens), old3.yzw);

    float  lum  = mad(asfloat(0x3D93A92Au), out_ins_s.z, mad(asfloat(0x3E59999Au), out_ins_s.x, asfloat(0x3F372474u) * out_ins_s.y));
    float  tmax = max(max(out_trans.x, out_trans.y), out_trans.z);
    float4 old2 = u_rmw_lum[out_xy];
    u_rmw_lum[out_xy] = float4(mad(old2.x, tmax, lum), old2.yzw);

    u_out_zero[out_xy] = float4(0.0f, 0.0f, 0.0f, 0.0f);
}
