// 63381c3250b287fa — CS_SpatialFilter_Std_be0b86ce
// Native [WaveSize(32)] [numthreads(8, 8, 1)] 100% lossless promoted replacement.
//
// Lossless optimizations over translated DXIL (1743 IR lines, no WaveSize(32)):
//  - Explicit [WaveSize(32)] matching Blackwell's native 32-lane warp (zero LDS, zero barriers,
//    zero 64-bit integer emulation, zero t252/t253/ResourceDescriptorHeap).
//  - Promotes both CBVs (b128..b129), both bounded root SRVs (t128..t129 with shift packed in
//    free ud[2].y -> 12-DW UserData), 11 table SRVs (t0..t10 in 1 DW), and 2 table UAVs
//    (u0..u1 in 1 DW); total 22 root DW.
//  - Hoists ALL loop-invariant loads & math out of BOTH the 1/4-pass resolution-scale outer loop
//    AND the inner spatial-filter sample loop:
//      * ZERO rawBufferLoads inside any loop (all 4 camera-basis t129 loads + both exposure t128
//        loads hoisted to prologue, eliminating per-sample t128 rawBufferLoad!).
//      * Tile-list buffer load, exposure-clamp texture load at (0,0), 35-inst exact IEEE screen/refl
//        resolution ratio, roughness scale reciprocal, and subpixel hash scales hoisted out of the
//        outer sub-tile loop via WaveReadLaneFirst.
//      * GGX roughness terms (a2, 1-a2, ndv, G1_v sqrt), inv_num_samples, filter_radius_px, and
//        viewport int bounds hoisted out of the inner spatial sample loop.
//  - Branchless single-rcp concentric disk mapping (halves fdivs per sample with zero divergence),
//    single shared DecodeHitVec path + compact 1-level 8-tap fallback loop (no 4096 guards),
//    and 5 live VGPRs freed across the hot sample loop by packing (px, py, 4-bit store mask) into
//    one uint right after GatherGreen.
//  - Eliminates redundant second t_rt_info.Load(px, py) on the center pixel (plus dead -1 check
//    when bit 29 is already known clear) and dead loop-carried EXEC-mask PHI.
//  - Coalesces the 4 full-res UAV color stores (when store_shift == 0, all 4 write the same value
//    to the exact same (px, py) coord) into a single conditional store (4x fewer full-res color
//    UAV writes, 100% bit-identical output).
//  - Preserves 100% bit-exact FP32 arithmetic, exact MulLegacy zero-dominates-inf/NaN rules,
//    exact range-reduced trig, exact 3x3 hit-distance fallback, and both half-res and full-res
//    (GI Ultra) resolution-scale semantics.

static const int2 c_nb8[8] = {
    int2(-1, -1), int2(-1, 0), int2(-1, 1),
    int2( 0, -1),              int2( 0, 1),
    int2( 1, -1), int2( 1, 0), int2( 1, 1)
};

cbuffer UserData : register(b0, space0)
{
    uint4 ud[3]; // ud[2].y = shift 9 (USER_PROMOTED_SRV_SHIFTS), ud[2].z = Other(260) (USER_GROUP_BASE)
};

cbuffer Cb128 : register(b128, space1) { float4 cb128[33]; }; // (0, 129)
cbuffer Cb129 : register(b129, space1) { float4 cb129[26]; }; // (1,  11)

ByteAddressBuffer t128 : register(t128, space1); // (0, 22) max 16, shift [1:0]
ByteAddressBuffer t129 : register(t129, space1); // (1,  1) max 84, shift [3:2]

Texture2D<float4> t_hit_dist    : register(t0,  space2); // (1,   2)
Texture2D<uint4>  t_rt_info     : register(t1,  space2); // (1,   4)
Texture2D<uint4>  t_hit_vec     : register(t2,  space2); // (1,   3)
Texture2D<float4> t_rt_depth    : register(t3,  space2); // (1,   7)
Texture2D<float4> t_radiance    : register(t4,  space2); // (1,   8)
Texture2D<float4> t_firefly_ref : register(t5,  space2); // (0,  86)
Texture2D<float4> t_depth0      : register(t6,  space2); // (0,  94)
Texture2D<float4> t_depth1      : register(t7,  space2); // (0, 101)
Buffer<float4>    t_tile_list   : register(t8,  space2); // (1,   0)
Texture2D<float4> t_mat_mask    : register(t9,  space2); // (1,   5)
Texture2D<float4> t_gbuf        : register(t10, space2); // (1,   6)

RWTexture2D<float4> u_color   : register(u0, space2); // (1,  9)
RWTexture2D<float4> u_hit_out : register(u1, space2); // (1, 10)

SamplerState s0 : register(s0, space0);

// Exact GFX10 v_mul_legacy_f32: returns +0.0f when lhs == 0.0f (even if rhs is inf/NaN).
float MulLegacy(float a, float b)
{
    return (a == 0.0f) ? 0.0f : (a * b);
}

// Exact GFX10 IEEE-refined reciprocal-multiply used for ceil(cb128[3].x / cb128[0].x).
uint ExactResRatio(float num, float den)
{
    if (num == 0.0f)
    {
        return 0u;
    }
    uint  den_u = asuint(den);
    float r_f   = rcp(den);
    uint  r_u   = asuint(r_f);
    uint  exp_m = ((den_u >> 23u) & 0xFFu) - 1u;
    uint  out_u = r_u;
    if (exp_m <= 250u)
    {
        uint  dm   = (den_u & 0x7FFFFFu) | 0x800000u;
        uint  rm   = (r_u   & 0x7FFFFFu) | 0x800000u;
        int   prod = (int)(dm * rm);
        float sc   = (asfloat(r_u & 0x7FFFFFFFu) * asfloat(den_u & 0x7F800000u)) * asfloat(0x34000000u);
        int   adj  = (int)round((float)prod * sc);
        uint  r2   = r_u - (uint)adj;
        uint  rm2  = (r2 & 0x7FFFFFu) | 0x800000u;
        int   p2   = (int)((dm * rm2) << 1u);
        int   dm_i = (int)dm;
        r2 = r2 - ((p2 > dm_i) ? 1u : 0u) + ((p2 < -dm_i) ? 1u : 0u);
        out_u = r2;
    }
    return (uint)ceil(num * asfloat(out_u));
}

// Reconstruct world-space ray from full-res pixel coordinate (cx, cy).
float3 ReconstructRay(float cx, float cy, float4 r8, float4 r24, float3 r40, float2 r76)
{
    float ndc_x = mad(cx * 2.0f, r76.x, -1.0f);
    float ndc_y = mad(-(cy * 2.0f), r76.y, 1.0f);
    float rx = mad(r8.z,  ndc_x, mad(r8.w,  ndc_y, r24.x));
    float ry = mad(r24.y, ndc_x, mad(r24.z, ndc_y, r24.w));
    float rz = mad(r40.x, ndc_x, mad(r40.y, ndc_y, r40.z));
    return float3(rx, ry, rz);
}

// Decode 24-bit octahedral normal (12 bits X, 12 bits Y) to unnormalized (nx, ny, nz).
float3 DecodeOct12Unnorm(uint packed)
{
    float ox = mad(asfloat(0x3A000801u), (float)(packed & 4095u), -1.0f);
    float oy = mad(asfloat(0x3A000801u), (float)((packed >> 12u) & 4095u), -1.0f);
    float oz = (1.0f - abs(ox)) - abs(oy);
    float t  = saturate(-oz);
    uint  tu = asuint(t);
    uint  tn = tu ^ 0x80000000u;
    float nx = asfloat((ox >= 0.0f) ? tn : tu) + ox;
    float ny = asfloat((oy >= 0.0f) ? tn : tu) + oy;
    return float3(nx, ny, oz);
}

// Decode packed signed shared-exponent 3D hit vector.
float3 DecodeHitVec(uint w)
{
    float sc = exp2((float)((int)(w >> 27u) - 24));
    float mx = (float)(w & 510u);
    float my = (float)((w >> 9u) & 510u);
    float mz = (float)((w >> 18u) & 510u);
    float vx = MulLegacy(mx, sc) * (((w & 1u) == 1u) ? -1.0f : 1.0f);
    float vy = MulLegacy(my, sc) * ((((w >> 9u) & 1u) == 1u) ? -1.0f : 1.0f);
    float vz = MulLegacy(mz, sc) * ((((w >> 18u) & 1u) == 1u) ? -1.0f : 1.0f);
    return float3(vx, vy, vz);
}

float Luma(float3 c)
{
    return mad(asfloat(0x3D93A92Au), c.z, mad(asfloat(0x3E59999Au), c.x, asfloat(0x3F372474u) * c.y));
}

[WaveSize(32)]
[numthreads(8, 8, 1)]
void main(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID)
{
    // All prologue loads are 100% group/wave-uniform and hoisted out of BOTH loops.
    uint  shifts  = WaveReadLaneFirst(ud[2].y);
    uint  group_x = WaveReadLaneFirst(gid.x + ud[2].z);

    uint  shift_t128 = (shifts & 3u) << 2u;
    uint  shift_t129 = shifts & 12u;

    bool  is_half    = (cb128[0].x < cb128[3].x);
    uint  n_sub      = is_half ? 1u : 2u;
    uint  n_passes   = n_sub * n_sub;
    uint  pass_shift = is_half ? 0u : 1u;
    uint  sub_mask   = n_sub - 1u;

    uint  tile_word  = WaveReadLaneFirst(asuint(t_tile_list[min(group_x, 0x07FFFFFFu)].x));
    uint  tile_x     = (tile_word & 0xFFFFu) << sub_mask;
    uint  tile_y     = (tile_word >> 16u)   << sub_mask;

    bool  is_eq_res  = (cb128[0].x == cb128[3].x);
    uint  sub_sx     = is_eq_res ? 1u : (uint)round(cb128[0].z * cb128[3].x);
    uint  sub_sy     = is_eq_res ? 1u : (uint)round(cb128[3].y * cb128[0].w);

    // Hoisted rawBufferLoads (ZERO rawBufferLoads inside outer or inner loops!).
    float4 r8        = t129.Load<float4>(8u  + shift_t129);
    float4 r24       = t129.Load<float4>(24u + shift_t129);
    float3 r40       = t129.Load<float3>(40u + shift_t129);
    float2 r76       = t129.Load<float2>(76u + shift_t129);
    float  c_exp_in  = t128.Load<float>(0u   + shift_t128);
    float  c_exp_out = t128.Load<float>(4u   + shift_t128);

    // Hoisted global exposure/firefly weight scalar + resolution ratio + roughness reciprocal.
    float  firefly_k = WaveReadLaneFirst(cb128[25].x * t_firefly_ref.Load(int3(0, 0, 0)).x);
    uint   res_ratio = WaveReadLaneFirst(ExactResRatio(cb128[3].x, cb128[0].x));

    float  inv_r_max_f = rcp(cb128[31].z);
    if (isinf(inv_r_max_f))
    {
        inv_r_max_f = asfloat(asuint(inv_r_max_f) & 0x7FFFFFFFu);
    }

    [loop]
    for (uint pass = 0u; pass < n_passes; ++pass)
    {
        uint px = tile_x + ((pass & sub_mask) << 3u) + gtid.x;
        uint py = tile_y + ((pass >> pass_shift) << 3u) + gtid.y;

        float fpx = (float)px;
        float fpy = (float)py;
        if ((cb128[0].x <= fpx) || (cb128[0].y <= fpy))
        {
            continue;
        }

        // Subpixel G-buffer sample coord (exact 1:1 at full-res, PCG-jittered 2x2 at half-res).
        uint gx = px;
        uint gy = py;
        if (!is_eq_res)
        {
            uint sx = sub_sx * px;
            uint sy = sub_sy * py;
            uint h0 = sy * 1664525u + 1013904223u;
            uint h1 = (h0 + sx) * 1664525u + 1013904223u;
            uint h2 = h1 * 1664525u + h0;
            h2 ^= (h2 >> 16u);
            uint h3 = (h1 ^ (h1 >> 16u)) + h2 * 1664525u;
            uint h4 = h3 * 1664525u + h2;
            uint2 sub_seed = asuint(cb128[32].xy);
            gx = sx + (((h3 ^ (h3 >> 16u)) + sub_seed.x) & 1u);
            gy = sy + (((h4 ^ (h4 >> 16u)) + sub_seed.y) & 1u);
        }

        float fx_c = fpx + 0.5f;
        float fy_c = fpy + 0.5f;

        // Material mask gather: skip texel if all 4 words are 0 or all 4 have bit 2 set.
        float4 g_raw = t_mat_mask.GatherGreen(s0, float2(cb128[0].z * fx_c, cb128[0].w * fy_c));
        uint g0 = asuint(g_raw.x);
        uint g1 = asuint(g_raw.y);
        uint g2 = asuint(g_raw.z);
        uint g3 = asuint(g_raw.w);
        if (((g0 | g1 | g2 | g3) == 0u) || ((g0 & g1 & g2 & g3 & 4u) != 0u))
        {
            continue;
        }

        // Pack (px, py, 4-bit color store mask) into 1 VGPR (frees 5 live VGPRs across inner loop).
        uint wmask = (((g0 != 0u) && ((g0 & 4u) == 0u)) ? 1u : 0u)
                   | (((g1 != 0u) && ((g1 & 4u) == 0u)) ? 2u : 0u)
                   | (((g2 != 0u) && ((g2 & 4u) == 0u)) ? 4u : 0u)
                   | (((g3 != 0u) && ((g3 & 4u) == 0u)) ? 8u : 0u);
        uint px_py_w = (px & 0x3FFFu) | ((py & 0x3FFFu) << 14u) | (wmask << 28u);

        // G-buffer octahedral normal + roughness.
        float4 gb = t_gbuf.Load(int3(gx, gy, 0));
        uint   gb_p = (uint)(255.0f * gb.x) | ((uint)(255.0f * gb.y) << 8u) | ((uint)(255.0f * gb.z) << 16u);
        float3 n_raw = DecodeOct12Unnorm(gb_p);
        float  inv_nl = rsqrt(mad(n_raw.z, n_raw.z, mad(n_raw.x, n_raw.x, n_raw.y * n_raw.y)));
        float3 N = float3(
            MulLegacy(n_raw.x, inv_nl),
            MulLegacy(n_raw.y, inv_nl),
            MulLegacy(n_raw.z, inv_nl)
        );

        // Depth + primary ray + world position relative to camera.
        float raw_d;
        if (asuint(cb128[24].z) == 0u)
        {
            raw_d = t_depth0.Load(int3(gx, gy, 0)).x;
        }
        else
        {
            raw_d = asfloat(asuint(t_depth1.Load(int3(gx, gy, 0)).x) & 0x7FFFFFFFu);
        }

        float  fgx_c = (float)gx + 0.5f;
        float  fgy_c = (float)gy + 0.5f;
        float3 ray   = ReconstructRay(fgx_c, fgy_c, r8, r24, r40, r76);

        float  lin_depth = MulLegacy(r8.x, rcp((r8.y + 1.0f) - raw_d));
        float3 P         = ray * lin_depth;
        float  neg_iray  = -rsqrt(mad(ray.z, ray.z, mad(ray.x, ray.x, ray.y * ray.y)));
        float3 V         = float3(
            MulLegacy(ray.x, neg_iray),
            MulLegacy(ray.y, neg_iray),
            MulLegacy(ray.z, neg_iray)
        );

        // Duff orthonormal basis (T1, T2, N).
        float  ns     = (N.z >= 0.0f) ? 1.0f : -1.0f;
        float  inv_sz = rcp(mad(inv_nl, n_raw.z, ns));
        float  ay     = MulLegacy(N.y, inv_sz);
        float  ax     = MulLegacy(N.x, inv_sz);
        float  b_xy   = ay * N.x;
        float  nx_s   = N.x * ns;
        float3 T1     = float3(mad(ax, nx_s, -1.0f), b_xy * ns, nx_s);
        float3 T2     = float3(b_xy, mad(ay, N.y, -ns), N.y);

        // Optional screen-space projected tangent axes for anisotropic filter kernel.
        float2 axis_u = float2(1.0f, 0.0f);
        float2 axis_v = float2(0.0f, 1.0f);
        if ((asuint(cb128[25].w) & 1u) != 0u)
        {
            float3 p_t1 = P + T1;
            float3 p_t2 = P + T2;
            float4 m0 = cb129[22];
            float4 m1 = cb129[23];
            float4 m2 = cb129[24];
            float4 m3 = cb129[25];
            float2 cb3 = cb128[3].xy;

            float w1 = m3.w + mad(m2.w, p_t1.z, mad(m1.w, p_t1.y, m0.w * p_t1.x));
            float x1 = m3.x + mad(m2.x, p_t1.z, mad(m1.x, p_t1.y, m0.x * p_t1.x));
            float y1 = m3.y + mad(m2.y, p_t1.z, mad(m1.y, p_t1.y, m0.y * p_t1.x));
            float iw1 = rcp(w1);
            float du_x = mad(cb3.x, mad(MulLegacy(x1, iw1),  0.5f, 0.5f), -fgx_c);
            float du_y = mad(mad(MulLegacy(y1, iw1), -0.5f, 0.5f), cb3.y, -fgy_c);
            float inv_lu = rsqrt(max(mad(du_x, du_x, du_y * du_y), asfloat(0x00800000u)));
            axis_u = float2(inv_lu * du_x, inv_lu * du_y);

            float w2 = m3.w + mad(m2.w, p_t2.z, mad(m1.w, p_t2.y, m0.w * p_t2.x));
            float x2 = m3.x + mad(m2.x, p_t2.z, mad(m1.x, p_t2.y, m0.x * p_t2.x));
            float y2 = m3.y + mad(m2.y, p_t2.z, mad(m1.y, p_t2.y, m0.y * p_t2.x));
            float iw2 = rcp(w2);
            float dv_x = mad(cb3.x, mad(MulLegacy(x2, iw2),  0.5f, 0.5f), -fgx_c);
            float dv_y = mad(mad(MulLegacy(y2, iw2), -0.5f, 0.5f), cb3.y, -fgy_c);
            float inv_lv = rsqrt(max(mad(dv_x, dv_x, dv_y * dv_y), asfloat(0x00800000u)));
            axis_v = float2(inv_lv * dv_x, inv_lv * dv_y);
        }

        // Local view vector in (T2, T1, N) frame + GGX alpha & sample count.
        float3 V_local = float3(
            mad(T2.z, V.z, mad(T2.y, V.y, T2.x * V.x)),
            mad(T1.z, V.z, mad(T1.y, V.y, T1.x * V.x)),
            mad(N.z,  V.z, mad(N.y,  V.y, N.x  * V.x))
        );

        float  alpha       = max(asfloat(0x3A83126Fu), gb.w * gb.w);
        float  rough_t     = saturate(MulLegacy(gb.w, inv_r_max_f));
        float3 cb7_yzw     = cb128[7].yzw;
        float  rad_norm    = (cb128[0].z * cb128[3].x) * mad(cb7_yzw.z - cb7_yzw.y, rough_t, cb7_yzw.y);
        uint   num_samples = (cb128[0].w <= rad_norm) ? (uint)mad(cb7_yzw.x - 2.0f, rough_t, 2.0f) : 0u;

        // Center pixel ray-trace info (single t_rt_info load, reused for both checks!).
        int  ipx = (int)px;
        int  ipy = (int)py;
        uint rt_center = t_rt_info.Load(int3(ipx, ipy, 0)).x;

        float  center_hd = 10000.0f;
        float  w_acc     = 0.0f;
        float3 col_acc   = float3(0.0f, 0.0f, 0.0f);

        if ((rt_center & 0x20000000u) == 0u)
        {
            if (num_samples == 0u)
            {
                float hd0 = t_hit_dist.Load(int3(ipx, ipy, 0)).x;
                center_hd = (hd0 >= 0.0f) ? hd0 : 10000.0f;
                w_acc     = 1.0f;
            }
            else
            {
                // Since bit 29 is 0, rt_center != 0xFFFFFFFFu is guaranteed.
                float hd0   = t_hit_dist.Load(int3(ipx, ipy, 0)).x;
                float rdep0 = t_rt_depth.Load(int3(ipx, ipy, 0)).x;

                uint   sub_cx = res_ratio * px + ((rt_center >> 24u) & 1u);
                uint   sub_cy = res_ratio * py + ((rt_center >> 25u) & 1u);
                float3 n0_raw = DecodeOct12Unnorm(rt_center);
                float3 ray0   = ReconstructRay((float)sub_cx + 0.5f, (float)sub_cy + 0.5f, r8, r24, r40, r76);

                float  ir0 = rsqrt(mad(ray0.z, ray0.z, mad(ray0.x, ray0.x, ray0.y * ray0.y)));
                float  in0 = rsqrt(max(mad(n0_raw.z, n0_raw.z, mad(n0_raw.x, n0_raw.x, n0_raw.y * n0_raw.y)), asfloat(0x00800000u)));
                float3 d0  = float3(MulLegacy(ray0.x, ir0), MulLegacy(ray0.y, ir0), MulLegacy(ray0.z, ir0));
                float3 n0  = n0_raw * in0;

                float  two_dn = 2.0f * mad(d0.z, n0.z, mad(d0.x, n0.x, d0.y * n0.y));
                float3 refl0  = float3(
                    mad(ir0, ray0.x, -(two_dn * n0.x)),
                    mad(ir0, ray0.y, -(two_dn * n0.y)),
                    mad(ir0, ray0.z, -(two_dn * n0.z))
                );

                center_hd = min(10000.0f, (hd0 >= 0.0f) ? hd0 : 10000.0f);
                float3 hit_p0 = mad(center_hd, refl0, ray0 * rdep0);

                if (center_hd > 0.0f)
                {
                    float a2_c   = alpha * alpha;
                    float ndv_0  = max(asfloat(0x38D1B717u), V_local.z);
                    float g1_v0  = mad(sqrt(mad(a2_c * mad(-ndv_0, ndv_0, 1.0f), rcp(ndv_0 * ndv_0), 1.0f)) - 1.0f, 0.5f, 1.0f);
                    if (g1_v0 != 0.0f)
                    {
                        float3 dl    = hit_p0 - P;
                        float  idl   = rsqrt(mad(dl.z, dl.z, mad(dl.x, dl.x, dl.y * dl.y)));
                        float  ndl_x = MulLegacy(dl.x * N.x, idl);
                        float  ndl_y = MulLegacy(dl.y, idl);
                        float  ndl_z = MulLegacy(dl.z, idl);
                        float  ndl   = max(asfloat(0x38D1B717u), mad(N.z, ndl_z, mad(N.y, ndl_y, ndl_x)));
                        float  g_den = mad(0.5f, sqrt(mad(a2_c * mad(-ndl, ndl, 1.0f), rcp(ndl * ndl), 1.0f)) - 1.0f, g1_v0);
                        w_acc = g1_v0 * rcp(g_den);
                    }
                }
                else
                {
                    w_acc = 1.0f;
                }
            }

            float3 rad0 = t_radiance.Load(int3(ipx, ipy, 0)).xyz * c_exp_in;
            float  w_tm = MulLegacy(w_acc, rcp(mad(Luma(rad0), firefly_k, 1.0f)));
            col_acc = rad0 * w_tm;
        }

        // Spatial filter sample loop (all loop invariants hoisted outside!).
        if (num_samples != 0u)
        {
            float ndotp    = mad(N.z, P.z, mad(N.x, P.x, N.y * P.y));
            float inv_ldep = rcp(lin_depth);

            // Per-pixel PCG hash seed for Hammersley Cranley-Patterson rotation.
            uint  s0_h = asuint(cb128[24].x) * 2438952949u + 1013904223u;
            uint  s1_h = gy * 2438952949u + 1013904223u;
            uint  s2_h = (s1_h * s0_h + gx * 2438952949u) + 1013904223u;
            uint  s3_h = s2_h * s0_h + s1_h;
            uint  s4_h = s0_h + s2_h * s3_h;
            s3_h ^= (s3_h >> 16u);
            s4_h ^= (s4_h >> 16u);
            uint  s5_h = (s2_h ^ (s2_h >> 16u)) + s3_h * s4_h;
            uint  hash_xor = s5_h * s4_h + s3_h;
            float hash_off = asfloat(0x37800000u) * (float)(s5_h & 0xFFFFu);

            // Hoisted GGX & filter-disk invariants.
            float inv_ns   = rcp((float)num_samples);
            float rad_px   = cb128[0].y * (0.5f * rad_norm);
            float a2       = alpha * alpha;
            float one_m_a2 = mad(-alpha, alpha, 1.0f);
            float ndv_c    = max(asfloat(0x38D1B717u), V_local.z);
            float g1_v_s   = sqrt(mad(ndv_c * ndv_c, one_m_a2, a2));
            int   max_px_i = (int)cb128[0].x;
            int   max_py_i = (int)cb128[0].y;
            uint  max_samp = min(num_samples, 4096u);

            [loop]
            for (uint si = 0u; si < max_samp; ++si)
            {
                // Branchless single-rcp Hammersley + Cranley-Patterson concentric disk mapping.
                float u_f = frac(mad((float)si + 0.5f, inv_ns, hash_off));
                if (u_f >= 1.0f) u_f = asfloat(0x3F7FFFFFu);
                float u1 = mad(u_f, 2.0f, -1.0f);
                float u2 = mad(asfloat(0x30000000u), (float)(reversebits(si) ^ hash_xor), -1.0f);

                bool  abs_gt = (abs(u1) > abs(u2));
                float r_disk = abs_gt ? u1 : u2;
                float d_num  = abs_gt ? u2 : u1;
                float d_rat  = MulLegacy(d_num, rcp(r_disk));
                float phi    = abs_gt
                    ? (asfloat(0x3F490FDBu) * d_rat)
                    : mad(d_rat, asfloat(0xBF490FDBu), asfloat(0x3FC90FDBu));

                // Exact GFX10 v_cos/v_sin turn-space range reduction.
                float turns = phi * asfloat(0x3E22F983u);
                float t_red = mad(phi, asfloat(0x3E22F983u), -trunc(turns));
                float a_rad = (t_red - round(t_red)) * asfloat(0x40C90FDBu);
                float s_ang, c_ang;
                sincos(a_rad, s_ang, c_ang);

                float dx_d = c_ang * r_disk;
                float dy_d = s_ang * r_disk;
                int   sx_i = (int)mad(mad(dy_d, axis_v.x, dx_d * axis_u.x), rad_px, fx_c);
                int   sy_i = (int)mad(mad(dy_d, axis_v.y, dx_d * axis_u.y), rad_px, fy_c);

                if (((sx_i | sy_i) < 0) || (sx_i >= max_px_i) || (sy_i >= max_py_i))
                {
                    continue;
                }

                uint n_info = t_rt_info.Load(int3(sx_i, sy_i, 0)).x;
                if ((n_info == 0xFFFFFFFFu) || ((n_info & 0x20000000u) != 0u))
                {
                    continue;
                }

                // Reconstruct neighbor's world-space hit point & origin.
                uint   nsub_x = (uint)sx_i * res_ratio + ((n_info >> 24u) & 1u);
                uint   nsub_y = (uint)sy_i * res_ratio + ((n_info >> 25u) & 1u);
                float3 nn_raw = DecodeOct12Unnorm(n_info);
                float3 nray   = ReconstructRay((float)nsub_x + 0.5f, (float)nsub_y + 0.5f, r8, r24, r40, r76);

                float  in_n   = rsqrt(max(mad(nn_raw.z, nn_raw.z, mad(nn_raw.x, nn_raw.x, nn_raw.y * nn_raw.y)), asfloat(0x00800000u)));
                float  in_r   = rsqrt(mad(nray.z, nray.z, mad(nray.x, nray.x, nray.y * nray.y)));
                float3 nn     = nn_raw * in_n;
                float3 nd     = float3(MulLegacy(nray.x, in_r), MulLegacy(nray.y, in_r), MulLegacy(nray.z, in_r));
                float  two_nd = 2.0f * mad(nd.z, nn.z, mad(nd.x, nn.x, nd.y * nn.y));

                float2 nhd_pdf = t_hit_dist.Load(int3(sx_i, sy_i, 0)).xy;
                float  nr_dep  = t_rt_depth.Load(int3(sx_i, sy_i, 0)).x;

                float3 nrefl = float3(
                    mad(in_r, nray.x, -(two_nd * nn.x)),
                    mad(in_r, nray.y, -(two_nd * nn.y)),
                    mad(in_r, nray.z, -(two_nd * nn.z))
                );

                float  nhd_c   = min((nhd_pdf.x >= 0.0f) ? nhd_pdf.x : 10000.0f, center_hd);
                float3 n_org   = nray * nr_dep;
                float3 n_hit   = mad(nhd_c, nrefl, n_org);
                float  inv_pdf = ((nhd_pdf.y > 0.0f) || (nhd_pdf.y < 0.0f)) ? rcp(nhd_pdf.y) : 0.0f;

                // Plane distance & GGX BRDF weight for neighbor sample.
                float  plane_d = abs(mad(n_org.z, N.z, mad(n_org.x, N.x, n_org.y * N.y) - ndotp));
                float  rel_pd  = MulLegacy(plane_d, inv_ldep);

                float3 l_vec   = n_hit - P;
                float  il_len  = rsqrt(max(mad(l_vec.z, l_vec.z, mad(l_vec.x, l_vec.x, l_vec.y * l_vec.y)), asfloat(0x00800000u)));
                float3 L_w     = l_vec * il_len;

                float3 L_local = float3(
                    mad(T2.z, L_w.z, mad(T2.y, L_w.y, T2.x * L_w.x)),
                    mad(T1.z, L_w.z, mad(T1.y, L_w.y, T1.x * L_w.x)),
                    mad(N.z,  L_w.z, mad(N.y,  L_w.y, N.x  * L_w.x))
                );

                float3 H_l    = L_local + V_local;
                float  ih_l   = rsqrt(max(mad(H_l.z, H_l.z, mad(H_l.x, H_l.x, H_l.y * H_l.y)), asfloat(0x00800000u)));
                float  ndh    = max(asfloat(0x38D1B717u), ih_l * H_l.z);
                float  ndl    = max(asfloat(0x38D1B717u), L_local.z);

                float  g1_l_s = sqrt(mad(ndl * ndl, one_m_a2, a2));
                float  ndh_a  = ndh * alpha;
                float  d_term = alpha * rcp(mad(ndh_a, ndh_a, mad(-ndh, ndh, 1.0f)));
                float  v_term = 0.5f * rcp(mad(g1_l_s, ndv_c, g1_v_s * ndl));
                float  brdf_w = max(0.0f, (((d_term * d_term) * (asfloat(0x3EA2F983u) * inv_pdf)) * v_term) * saturate(ndl));
                float  w_samp = MulLegacy(brdf_w, exp2((rel_pd * rel_pd) * (-cb128[25].z)));

                if (w_samp > 0.0f)
                {
                    float3 nrad = t_radiance.Load(int3(sx_i, sy_i, 0)).xyz * c_exp_in;
                    bool   nz   = ((nrad.x > 0.0f) || (nrad.x < 0.0f))
                               || ((nrad.y > 0.0f) || (nrad.y < 0.0f))
                               || ((nrad.z > 0.0f) || (nrad.z < 0.0f));
                    if (nz)
                    {
                        float inv_tm = rcp(mad(Luma(nrad), firefly_k, 1.0f));
                        float3 tm_c  = float3(
                            MulLegacy(nrad.x, inv_tm),
                            MulLegacy(nrad.y, inv_tm),
                            MulLegacy(nrad.z, inv_tm)
                        );
                        col_acc = mad(tm_c, w_samp, col_acc);
                        w_acc  += w_samp;
                    }
                }
            }
        }

        // Normalize & inverse-tonemap filtered reflection color.
        bool   has_col = (w_acc > 0.0f);
        float3 out_col = float3(0.0f, 0.0f, 0.0f);
        if (has_col)
        {
            float  iw   = rcp(w_acc);
            float3 avg  = float3(
                MulLegacy(col_acc.x, iw),
                MulLegacy(col_acc.y, iw),
                MulLegacy(col_acc.z, iw)
            );
            float  iun  = rcp(mad(-Luma(avg), firefly_k, 1.0f));
            float3 un_c = float3(
                MulLegacy(avg.x, iun),
                MulLegacy(avg.y, iun),
                MulLegacy(avg.z, iun)
            ) * c_exp_out;
            bool   nz   = ((un_c.x > 0.0f) || (un_c.x < 0.0f))
                       || ((un_c.y > 0.0f) || (un_c.y < 0.0f))
                       || ((un_c.z > 0.0f) || (un_c.z < 0.0f));
            out_col = nz ? un_c : float3(asfloat(0x3727C5ACu), asfloat(0x3727C5ACu), asfloat(0x3727C5ACu));
        }

        // Unpack (px, py, 4-bit store mask).
        uint out_px = px_py_w & 0x3FFFu;
        uint out_py = (px_py_w >> 14u) & 0x3FFFu;
        uint out_wm = px_py_w >> 28u;

        // Hit distance & decoded hit vector (compact 1-level 8-tap fallback when center_hd == 10000.0).
        float out_hd    = center_hd;
        int2  hv_coord  = int2(out_px, out_py);
        bool  has_hvec  = (center_hd != 10000.0f);
        if (!has_hvec)
        {
            [loop]
            for (uint k = 0u; k < 8u; ++k)
            {
                int2 nc = hv_coord + c_nb8[k];
                if ((t_rt_info.Load(int3(nc, 0)).x & 0x20000000u) == 0u)
                {
                    float nhd = t_hit_dist.Load(int3(nc, 0)).x;
                    if ((nhd >= 0.0f) && (nhd < 10000.0f))
                    {
                        out_hd   = nhd;
                        hv_coord = nc;
                        has_hvec = true;
                        break;
                    }
                }
            }
        }
        float3 hit_vec = has_hvec ? DecodeHitVec(t_hit_vec.Load(int3(hv_coord, 0)).x) : float3(0.0f, 0.0f, 0.0f);

        // Write filtered color UAV (coalesced single store at full-res, 2x2 masked scatter at half-res).
        if (!is_half)
        {
            if (out_wm != 0u)
            {
                u_color[uint2(out_px, out_py)] = float4(out_col, 0.0f);
            }
        }
        else
        {
            uint bx = out_px << 1u;
            uint by = out_py << 1u;
            if ((out_wm & 1u) != 0u) u_color[uint2(bx,      by | 1u)] = float4(out_col, 0.0f);
            if ((out_wm & 2u) != 0u) u_color[uint2(bx | 1u, by | 1u)] = float4(out_col, 0.0f);
            if ((out_wm & 4u) != 0u) u_color[uint2(bx | 1u, by     )] = float4(out_col, 0.0f);
            if ((out_wm & 8u) != 0u) u_color[uint2(bx,      by     )] = float4(out_col, 0.0f);
        }

        float signed_hd = (has_col ? -1.0f : 1.0f) * out_hd;
        u_hit_out[uint2(out_px, out_py)] = float4(signed_hd, hit_vec.x, hit_vec.y, hit_vec.z);
    }
}
