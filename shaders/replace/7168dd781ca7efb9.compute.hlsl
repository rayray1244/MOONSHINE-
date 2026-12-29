// 7168dd781ca7efb9 — CS_RayPrePass_Opaque_SSR_a80bdf75
// Native [WaveSize(32)] [numthreads(8, 8, 1)] promoted replacement.
//
// Lossless optimizations over translated Wave64-on-Wave32 DXIL:
//  - Eliminates Wave64-on-Wave32 emulation (27 barriers + 540 B LDS -> 1 barrier + 8 B LDS).
//  - Promotes all 4 CBVs (b128..b131), 2 root SRVs (t128..t129), 25 table SRVs (t0..t24
//    including slot 1 entry 8 -> ZERO t252/t245/ResourceDescriptorHeap), and 8 table UAVs
//    (u0..u7) into 1-DWORD bundles (26 root dwords total).
//  - Structured Wave32 control flow (restores real wave-coherent skips for invalid pixels,
//    rare material branches, mirror roughness, behind-camera rays, and raymarch early-out).
//  - Collapses the 28-branch material-ID LUT + dead flag tree to 3 direct material-ID checks,
//    deferring GBuffer extra/normal2/PBR loads exclusively to the rare materials that read them.
//  - Reuses the center depth sample in the 9-tap geometric normal cross (8 neighbor loads) and
//    skips motion/prev-depth reprojection samples when hit_weight == 0.
//  - Preserves 100% exact 64-lane group tile-weight reduction (2xWave32 -> 1 barrier -> thread 0
//    InterlockedAdd) and exact wave-aggregated global ray counter atomics.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[3];
};

cbuffer Cb128 : register(b128, space1) { uint4 cb128[4096]; };
cbuffer Cb129 : register(b129, space1) { uint4 cb129[178];  };
cbuffer Cb130 : register(b130, space1) { uint4 cb130[26];   };
cbuffer Cb131 : register(b131, space1) { uint4 cb131[6];    };

ByteAddressBuffer t128 : register(t128, space1); // (0, 28) shift bits [1:0]
ByteAddressBuffer t129 : register(t129, space1); // (1,  2) shift bits [3:2]

ByteAddressBuffer t_car_frame         : register(t0,  space2); // (0,  36) raw, stride 32, shift [31:30]
ByteAddressBuffer t_pixel_mask        : register(t1,  space2); // (0,  44) raw, stride 4,  shift [29:28]
Texture2D<float4> t_depth             : register(t2,  space2); // (0,  94)
Texture2D<float4> t_depth_alt         : register(t3,  space2); // (0, 101)
Texture2D<float4> t_motion            : register(t4,  space2); // (0,  66)
Texture2D<float4> t_hiz_depth         : register(t5,  space2); // (1,   5)
Buffer<float4>    t_blue_noise        : register(t6,  space2); // (0,  45)
Texture2D<float4> t_prev_depth        : register(t7,  space2); // (0, 117)
Texture2D<float4> t_water_depth2      : register(t8,  space2); // (0,  76)
Texture2D<float4> t_water_depth1      : register(t9,  space2); // (0, 125)
Buffer<float4>    t_wet_mask_buf      : register(t10, space2); // (0,  12)
Texture2D<float4> t_flake_noise       : register(t11, space2); // (0,  50)
Texture2D<uint4>  t_gbuf_flags        : register(t12, space2); // (0,  56)
Texture2D<uint4>  t_water_mask        : register(t13, space2); // (0,  60)
Texture2D<float4> t_gbuf_matid        : register(t14, space2); // (0,  71)
Texture2D<float4> t_gbuf_extra        : register(t15, space2); // (0,  83)
Texture2D<float4> t_gbuf_normal2      : register(t16, space2); // (0,  93)
Texture2D<float4> t_gbuf_coat         : register(t17, space2); // (0, 102)
Texture2D<uint4>  t_water_mask2       : register(t18, space2); // (0, 103)
Texture2D<float4> t_gbuf_normal1      : register(t19, space2); // (0, 115)
Texture2D<float4> t_gbuf_pbr          : register(t20, space2); // (0, 121)
Buffer<float4>    t_tile_list         : register(t21, space2); // (1,   0)
Texture2D<uint4>  t_mat_class         : register(t22, space2); // (1,   6)
Texture2D<float4> t_prev_lin_depth    : register(t23, space2); // (1,   7)
Texture2D<float4> t_spec_normal_rough : register(t24, space2); // (1,   8)

RWByteAddressBuffer u_ray_counters : register(u0, space2); // (1, 12) raw, shift [27:26]
RWByteAddressBuffer u_tile_weights : register(u1, space2); // (1, 11) raw, shift [25:24]
RWBuffer<float4>    u_ray_buf      : register(u2, space2); // (1, 10)
RWTexture2D<float4> u_hit_pos_rgbe : register(u3, space2); // (1, 13)
RWTexture2D<float4> u_out_u4       : register(u4, space2); // (1, 16)
RWTexture2D<float4> u_out_u5       : register(u5, space2); // (1, 17)
RWTexture2D<float4> u_out_depth    : register(u6, space2); // (1, 14)
RWTexture2D<float4> u_out_dist_pdf : register(u7, space2); // (1, 15)

SamplerState samp_linear_wrap : register(s0, space0);
SamplerState samp_point_clamp : register(s1, space0);

groupshared uint g_wave_weight[2];

float3 OctDecode12x2(float3 rgb)
{
    uint b0 = (uint)(rgb.x * 255.0f);
    uint b1 = (uint)(rgb.y * 255.0f);
    uint b2 = (uint)(rgb.z * 255.0f);
    uint packed24 = b0 | (b1 << 8u) | (b2 << 16u);
    float ox = (float)(packed24 & 0xFFFu) * asfloat(0x39800801u) * 2.0f - 1.0f;
    float oy = (float)((packed24 >> 12u) & 0xFFFu) * asfloat(0x39800801u) * 2.0f - 1.0f;
    float oz = (1.0f - abs(ox)) - abs(oy);
    float t  = saturate(-oz);
    ox += (ox >= 0.0f) ? -t : t;
    oy += (oy >= 0.0f) ? -t : t;
    float inv_len = rsqrt(oy * oy + ox * ox + oz * oz);
    return float3(ox * inv_len, oy * inv_len, oz * inv_len);
}

uint Mad24(uint a, uint b, uint c)
{
    return (a & 0xFFFFFFu) * (b & 0xFFFFFFu) + c;
}

float MulLegacy(float a, float b)
{
    return (a == 0.0f) ? 0.0f : (a * b);
}

uint PackSigned9e5(float3 v)
{
    float3 a = clamp(abs(v), 0.0f, asfloat(0x477F8000u));
    uint sgn = ((!(0.0f <= v.x)) ? 1u : 0u)
             | ((!(0.0f <= v.y)) ? 0x200u : 0u)
             | ((!(0.0f <= v.z)) ? 0x40000u : 0u);
    float m = max(max(asfloat(0x37800000u), a.x), max(a.y, a.z));
    uint exp_u = (asuint(m) + 0x07804000u) & 0x7F800000u;
    float exp_f = asfloat(exp_u);
    uint fx = asuint(exp_f + a.x);
    uint fy = asuint(exp_f + a.y);
    uint fz = asuint(exp_f + a.z);
    uint exp_field = (exp_u << 4u) + 0x10000000u;
    return sgn | (fx & 0x1FEu) | (((fz << 18u) | exp_field | (fy << 9u)) & 0xFFFBFC00u);
}

[WaveSize(32)]
[numthreads(8, 8, 1)]
void main(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID, uint gi : SV_GroupIndex)
{
    uint group_x = gid.x + ud[2].z;
    uint root_c0 = ud[1].z;
    uint shifts  = ud[2].w;

    float4 out_dims = asfloat(cb128[0]);
    float2 full_dims = asfloat(cb128[3].xy);
    float out_w = out_dims.x;
    float out_h = out_dims.y;
    float full_w = full_dims.x;
    float full_h = full_dims.y;

    bool half_res = (out_w < full_w);
    uint tile_idx_in = half_res ? group_x : (group_x >> 2u);
    uint sub_tile    = half_res ? 0u : (group_x & 3u);

    uint tile_packed = asuint(t_tile_list[min(tile_idx_in, 0x07FFFFFFu)].x);
    uint base_x = (tile_packed & 0xFFFFu) + ((sub_tile & (half_res ? 0u : 1u)) << 3u);
    uint base_y = (tile_packed >> 16u) + ((sub_tile >> (half_res ? 0u : 1u)) << 3u);

    // Uniform group-level bounds reject: if thread (0,0) is out of bounds, all 64 threads are.
    if ((out_w <= (float)base_x) | (out_h <= (float)base_y))
    {
        return;
    }

    uint out_x = base_x + gtid.x;
    uint out_y = base_y + gtid.y;
    bool in_bounds = (!(out_w <= (float)out_x)) & (!(out_h <= (float)out_y));

    uint tile_weight = 0u;

    if (in_bounds)
    {
        uint shift_t128 = (shifts & 3u) << 2u;
        uint shift_t129 = shifts & 12u;

        // Compute full-res source pixel (src_x, src_y) with temporal jitter when half-res.
        uint src_x = out_x;
        uint src_y = out_y;
        bool same_res = (out_w == full_w);
        if (!same_res)
        {
            uint scale_y = (uint)round(full_h * out_dims.w);
            uint scale_x = (uint)round(out_dims.z * full_w);
            uint bx = scale_x * out_x;
            uint by = scale_y * out_y;
            uint2 seed = cb128[32].xy;

            const uint K = 0x0019660Du;
            const uint C = 0x3C6EF35Fu;
            uint h9  = by * K + C;
            uint h10 = (h9 + bx) * K + C;
            h9  = h10 * K + h9;
            h9  = (h9 >> 16u) ^ h9;
            h10 = ((h10 >> 16u) ^ h10) + h9 * K;
            h9  = h10 * K + h9;
            uint jx = ((h10 >> 16u) ^ h10) + seed.x;
            uint jy = ((h9  >> 16u) ^ h9)  + seed.y;
            src_x = bx + (jx & 1u);
            src_y = by + (jy & 1u);
        }

        uint mat_class = t_mat_class.Load(int3(src_x, src_y, 0)).y;
        bool valid_px = (mat_class != 0u) & ((mat_class & 4u) == 0u);

        if (!valid_px)
        {
            u_out_u5[uint2(out_x, out_y)] = asfloat(uint4(0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu));
            u_out_u4[uint2(out_x, out_y)] = asfloat(uint4(0x0000FFFFu, 0x0000FFFFu, 0x0000FFFFu, 0x0000FFFFu));
        }
        else
        {
            // Camera ray parameters from t129 (slot 1, entry 2).
            float4 r0 = asfloat(t129.Load4(8u  + shift_t129));
            float4 r1 = asfloat(t129.Load4(24u + shift_t129));
            float3 r2 = asfloat(t129.Load3(40u + shift_t129));
            float4 r3 = asfloat(t129.Load4(68u + shift_t129));

            float proj_z_x  = r0.x;
            float proj_z_y  = r0.y;
            float3 ray_dx   = float3(r0.z, r1.y, r2.x);
            float3 ray_dy   = float3(r0.w, r1.z, r2.y);
            float3 ray_orig = float3(r1.x, r1.w, r2.z);
            float full_w_f  = r3.x;
            float full_h_f  = r3.y;
            float rcp_fw    = r3.z;
            float rcp_fh    = r3.w;

            uint4 cb24 = cb128[24];
            uint frame_idx = cb24.x;
            bool use_alt_depth = (cb24.z != 0u);

            float f_src_x = (float)src_x;
            float f_src_y = (float)src_y;
            float cx = f_src_x + 0.5f;
            float cy = f_src_y + 0.5f;

            float ndc_x_fma = mad(cx + cx, rcp_fw, -1.0f);
            float ndc_y_fma = mad(-(cy + cy), rcp_fh, 1.0f);
            float ray_z_fma = mad(ray_dx.z, ndc_x_fma, mad(ray_dy.z, ndc_y_fma, ray_orig.z));

            float ndc_x = (cx * rcp_fw) * 2.0f - 1.0f;
            float ndc_y = (cy * rcp_fh) * -2.0f + 1.0f;
            float3 cam_ray = ray_orig + ray_dy * ndc_y + ray_dx * ndc_x;

            float d_center;
            if (use_alt_depth)
            {
                d_center = asfloat(asuint(t_depth_alt.Load(int3(src_x, src_y, 0)).x) & 0x7FFFFFFFu);
            }
            else
            {
                d_center = t_depth.Load(int3(src_x, src_y, 0)).x;
            }

            uint2 wm_dim = t128.Load2(900u + shift_t128);
            uint wm_x = min(src_x, wm_dim.x - 1u);
            uint wm_y = min(src_y >> 4u, wm_dim.y - 1u);
            uint wm_bit = 1u << (src_y & 15u);

            float3 g_n1_raw  = t_gbuf_normal1.Load(int3(src_x, src_y, 0)).yzw;
            float  g_matid_f = t_gbuf_matid.Load(int3(src_x, src_y, 0)).w;
            uint   g_flags   = t_gbuf_flags.Load(int3(src_x, src_y, 0)).y;
            uint   g_wm1     = t_water_mask.Load(int3(wm_x, wm_y, 0)).x;

            float3 N1 = OctDecode12x2(g_n1_raw);
            bool flag_bit3 = ((g_flags >> 3u) & 1u) == 1u;
            bool has_water_mask = (g_wm1 & wm_bit) != 0u;
            uint mat_id = ((uint)(g_matid_f * 255.0f)) & 31u;

            float z_bias = proj_z_y + 1.0f;
            float lin_depth = proj_z_x * rcp(z_bias - d_center);
            float3 pos = cam_ray * lin_depth;

            // Underwater depth calculation (0x0930..0x0a58).
            float water_depth = 0.0f;
            if (has_water_mask)
            {
                float w_h0 = asfloat(cb129[147].x);
                float cam_z = asfloat(cb130[12].z);
                float w_height = (w_h0 < -1.0f || w_h0 > -1.0f) ? w_h0 : asfloat(cb129[116].w);
                float wd1 = t_water_depth1.Load(int3(src_x, src_y, 0)).x;
                float wd2 = t_water_depth2.Load(int3(src_x, src_y, 0)).x;
                float w_override = -1000.0f;
                if ((wd1 > 0.0f) | (wd2 > 0.0f))
                {
                    if (wd2 > wd1)
                    {
                        w_override = asfloat(t128.Load(880u + shift_t128));
                    }
                    else
                    {
                        float lin_wd1 = MulLegacy(proj_z_x, rcp(z_bias - wd1));
                        w_override = mad(lin_wd1, cam_ray.z, -cam_z);
                    }
                }
                if (w_override < -1000.0f || w_override > -1000.0f)
                {
                    w_height = w_override;
                }
                water_depth = max(max((cam_z - pos.z) + w_height, 0.0f), asfloat(0x38D1B717u));
            }

            // 9-tap cross depth stencil -> geometric normal geo_n (0x0a5c..0x0ff8).
            // Center tap reuses d_center (identical texture and coordinate).
            int max_x = (int)(full_w_f - 1.0f);
            int max_y = (int)(full_h_f - 1.0f);
            int ix = (int)src_x;
            int iy = (int)src_y;
            int cx_cl = clamp(ix, 0, max_x);
            int cy_cl = clamp(iy, 0, max_y);
            int xL2 = clamp(ix - 2, 0, max_x);
            int xL1 = clamp(ix - 1, 0, max_x);
            int xR1 = clamp(ix + 1, 0, max_x);
            int xR2 = clamp(ix + 2, 0, max_x);
            int yU2 = clamp(iy - 2, 0, max_y);
            int yU1 = clamp(iy - 1, 0, max_y);
            int yD1 = clamp(iy + 1, 0, max_y);
            int yD2 = clamp(iy + 2, 0, max_y);

            float dL2, dL1, dR1, dR2, dU2, dU1, dD1, dD2;
            if (use_alt_depth)
            {
                dL2 = asfloat(asuint(t_depth_alt.Load(int3(xL2, cy_cl, 0)).x) & 0x7FFFFFFFu);
                dL1 = asfloat(asuint(t_depth_alt.Load(int3(xL1, cy_cl, 0)).x) & 0x7FFFFFFFu);
                dR1 = asfloat(asuint(t_depth_alt.Load(int3(xR1, cy_cl, 0)).x) & 0x7FFFFFFFu);
                dR2 = asfloat(asuint(t_depth_alt.Load(int3(xR2, cy_cl, 0)).x) & 0x7FFFFFFFu);
                dU2 = asfloat(asuint(t_depth_alt.Load(int3(cx_cl, yU2, 0)).x) & 0x7FFFFFFFu);
                dU1 = asfloat(asuint(t_depth_alt.Load(int3(cx_cl, yU1, 0)).x) & 0x7FFFFFFFu);
                dD1 = asfloat(asuint(t_depth_alt.Load(int3(cx_cl, yD1, 0)).x) & 0x7FFFFFFFu);
                dD2 = asfloat(asuint(t_depth_alt.Load(int3(cx_cl, yD2, 0)).x) & 0x7FFFFFFFu);
            }
            else
            {
                dL2 = t_depth.Load(int3(xL2, cy_cl, 0)).x;
                dL1 = t_depth.Load(int3(xL1, cy_cl, 0)).x;
                dR1 = t_depth.Load(int3(xR1, cy_cl, 0)).x;
                dR2 = t_depth.Load(int3(xR2, cy_cl, 0)).x;
                dU2 = t_depth.Load(int3(cx_cl, yU2, 0)).x;
                dU1 = t_depth.Load(int3(cx_cl, yU1, 0)).x;
                dD1 = t_depth.Load(int3(cx_cl, yD1, 0)).x;
                dD2 = t_depth.Load(int3(cx_cl, yD2, 0)).x;
            }

            float errL = (dL2 * dL1) * rcp(dL2 * 2.0f - dL1) - d_center;
            float errR = (dR1 * dR2) * rcp(dR2 * 2.0f - dR1) - d_center;
            float errU = (dU2 * dU1) * rcp(dU2 * 2.0f - dU1) - d_center;
            float errD = (dD1 * dD2) * rcp(dD2 * 2.0f - dD1) - d_center;

            float3 dPdx;
            if (abs(errL) < abs(errR))
            {
                float nxL = (((float)(ix - 1) + 0.5f) * rcp_fw) * 2.0f - 1.0f;
                float3 pL = (ray_orig + ray_dy * ndc_y + ray_dx * nxL) * (proj_z_x * rcp(z_bias - dL1));
                dPdx = pos - pL;
            }
            else
            {
                float nxR = (((float)(ix + 1) + 0.5f) * rcp_fw) * 2.0f - 1.0f;
                float3 pR = (ray_orig + ray_dy * ndc_y + ray_dx * nxR) * (proj_z_x * rcp(z_bias - dR1));
                dPdx = pR - pos;
            }

            float3 dPdy;
            if (abs(errU) < abs(errD))
            {
                float nyU = (((float)(iy - 1) + 0.5f) * rcp_fh) * -2.0f + 1.0f;
                float3 pU = (ray_orig + ray_dx * ndc_x + ray_dy * nyU) * (proj_z_x * rcp(z_bias - dU1));
                dPdy = pos - pU;
            }
            else
            {
                float nyD = (((float)(iy + 1) + 0.5f) * rcp_fh) * -2.0f + 1.0f;
                float3 pD = (ray_orig + ray_dx * ndc_x + ray_dy * nyD) * (proj_z_x * rcp(z_bias - dD1));
                dPdy = pD - pos;
            }

            float3 geo_n = -normalize(cross(dPdx, dPdy));

            // Material-specific base normal override (0x0ffc..0x176c).
            // Proven via SSA dataflow: only mat_id in {6, 21, 22, 29} modify N_base;
            // all other 28 material IDs keep N1 directly without loading t15/t16/t20.
            float3 N_base = N1;
            if (mat_id == 6u)
            {
                if ((g_flags & 7u) != 5u)
                {
                    float4 g_pbr = t_gbuf_pbr.Load(int3(src_x, src_y, 0));
                    float ox = g_pbr.z * 2.0f - 1.0f;
                    float oy = g_pbr.w * 2.0f - 1.0f;
                    float oz = (1.0f - abs(ox)) - abs(oy);
                    float t  = saturate(-oz);
                    ox += (ox >= 0.0f) ? -t : t;
                    oy += (oy >= 0.0f) ? -t : t;
                    N_base = normalize(float3(ox, oy, oz));
                }
            }
            else if ((mat_id == 21u) | (mat_id == 22u))
            {
                float4 g_pbr    = t_gbuf_pbr.Load(int3(src_x, src_y, 0));
                float4 g_n2_raw = t_gbuf_normal2.Load(int3(src_x, src_y, 0));
                float3 N2 = OctDecode12x2(g_n2_raw.xyz);
                float coat_w = 1.0f - g_n2_raw.w;

                float coat_tex = t_gbuf_coat.Load(int3(src_x, src_y, 0)).x;
                uint coat_bit6 = ((uint)(coat_tex * 255.0f) >> 6u) & 1u;

                uint pbr_x_u = (uint)(g_pbr.x * 255.0f);
                uint pbr_y_u = (uint)(g_pbr.y * 255.0f);
                uint car_idx = ((pbr_y_u << 8u) & 0x700u) | pbr_x_u;
                float blend_k = ((pbr_y_u & 8u) == 0u) ? g_pbr.z : 0.0f;

                float3 N_flake = N1;
                float3 vecB = float3(0.0f, 0.0f, 1.0f);
                float3 T = float3(0.0f, 0.0f, 0.0f);
                float3 U = float3(0.0f, 0.0f, 0.0f);
                float2 g_uv = float2(0.0f, 0.0f);
                bool need_uv = (car_idx != 0x7FFu) & ((g_pbr.z < 1.0f) | (blend_k > asfloat(0x3CA0A0A1u)));

                if (car_idx != 0x7FFu)
                {
                    uint shift_t0 = (shifts >> 28u) & 12u;
                    uint base_off = car_idx << 5u;
                    float3 vecA = asfloat(t_car_frame.Load3(min(base_off + shift_t0, 0x7FFFFFC0u)));
                    vecB        = asfloat(t_car_frame.Load3(min(base_off + 12u + shift_t0, 0x7FFFFFC0u)));
                    float dAB = dot(vecA, vecB);
                    T = normalize(vecA - vecB * dAB);
                    U = normalize(cross(vecA, vecB));
                    if (need_uv)
                    {
                        g_uv = t_gbuf_extra.Load(int3(src_x, src_y, 0)).yz;
                    }
                    if (g_pbr.z < 1.0f)
                    {
                        float2 cb_flake = asfloat(cb131[3].zw);
                        float2 fn = t_flake_noise.SampleLevel(samp_linear_wrap, g_uv * cb_flake.y, 0.0f).xy;
                        float2 fd = (fn * 2.0f - 1.0f) * cb_flake.x;
                        N_flake = normalize(N1 + (1.0f - g_pbr.z) * (T * fd.x + U * fd.y));
                    }
                }

                N2 = normalize(lerp(N_flake, N2, coat_w));

                float3 N_out = N1;
                if ((blend_k > asfloat(0x3CA0A0A1u)) & (car_idx != 0x7FFu))
                {
                    float3 cb_dome = asfloat(cb131[5].xyz);
                    float2 d_uv = g_uv * 2.0f - 1.0f;
                    float3 dir_n = normalize(T * d_uv.x + U * d_uv.y);
                    float w_exp = exp2(log2(saturate(length(d_uv) * cb_dome.x)) * cb_dome.z);
                    float3 mid = lerp(vecB, -dir_n, cb_dome.y);
                    float3 tilted = lerp(mid, vecB, w_exp);
                    N_out = normalize(lerp(N1, normalize(tilted), blend_k));
                }

                if (coat_bit6 != 0u)
                {
                    N_base = normalize(lerp(N_out, N2, coat_w));
                }
                else
                {
                    N_base = N_out;
                }
            }
            else if (mat_id == 29u)
            {
                uint lin_px = (uint)mad(full_w_f, f_src_y, f_src_x);
                uint wet_word = asuint(t_wet_mask_buf[lin_px >> 5u].x);
                bool is_wet_px = (wet_word & (1u << (lin_px & 31u))) != 0u;
                if (is_wet_px)
                {
                    float coat_tex = t_gbuf_coat.Load(int3(src_x, src_y, 0)).x;
                    uint coat_bit6 = ((uint)(coat_tex * 255.0f) >> 6u) & 1u;
                    if (coat_bit6 != 0u)
                    {
                        float4 g_n2_raw = t_gbuf_normal2.Load(int3(src_x, src_y, 0));
                        float3 N2 = OctDecode12x2(g_n2_raw.xyz);
                        float coat_w = 1.0f - g_n2_raw.w;
                        N2 = normalize(lerp(N1, N2, coat_w));
                        N_base = normalize(lerp(N1, N2, coat_w));
                    }
                }
            }

            // Specular normal + roughness from promoted t24 (0x171c..0x1924).
            uint mat_sub = (mat_class >> 4u) & 7u;
            bool mat_bit7 = ((mat_class >> 7u) & 1u) == 1u;
            bool has_water_depth = (water_depth > 0.0f);

            float4 spec_tex = t_spec_normal_rough.Load(int3(src_x, src_y, 0));
            float3 N_spec = OctDecode12x2(spec_tex.xyz);
            float roughness = spec_tex.w;

            float3 N_bent = (dot(N_spec, N_base) < 0.25f) ? N_spec : geo_n;
            float3 V_in = normalize(cam_ray);

            float alpha = max(asfloat(0x3A83126Fu), roughness * roughness);

            bool water_flag = false;
            if (has_water_depth)
            {
                float cb129_b14 = asfloat(cb129[177].y);
                water_flag = (cb129_b14 < -1.0f || cb129_b14 > -1.0f);
            }

            uint steps_word = cb128[23].z;
            bool steps_neg = (steps_word & 0x80000000u) != 0u;

            // GGX VNDF importance sampling OR mirror reflection (0x191c..0x1de4).
            float3 H_world;
            float3 R_dir;
            float pdf;
            bool failed_ray = false;

            if (!(asfloat(0x3A83126Fu) >= alpha))
            {
                // Duff et al. branchless ONB around N_spec.
                float sgn = (N_spec.z >= 0.0f) ? 1.0f : -1.0f;
                float a_onb = rcp(sgn + N_spec.z);
                float ny_a = N_spec.y * a_onb;
                float b_onb = N_spec.x * ny_a;
                float3 onb_T = float3(mad(a_onb, N_spec.x * (N_spec.x * sgn), -1.0f), sgn * b_onb, N_spec.x * sgn);
                float3 onb_B = float3(b_onb, mad(N_spec.y, ny_a, -sgn), N_spec.y);

                float r8 = saturate(roughness * 8.0f);
                uint bn_xy = ((((uint)cy) & 0x7Fu) << 7u) | (((uint)cx) & 0x7Fu);

                float3 Vo = float3(dot(-V_in, onb_T), dot(-V_in, onb_B), dot(-V_in, N_spec));
                float alpha_sat = saturate(alpha);
                float alpha2 = alpha_sat * alpha_sat;

                int2 bn_range = asint(cb128[8].xy);
                float one_minus_bias = 1.0f - asfloat(cb128[31].x);
                uint bn_count = (uint)(int)mad(r8, (float)bn_range.y - (float)bn_range.x, (float)bn_range.x);
                uint bn_frame = frame_idx % bn_count;

                float len_xy_p1 = 1.0f + sqrt(Vo.y * Vo.y + Vo.x * Vo.x);
                float v53 = len_xy_p1 * len_xy_p1;
                float v55 = v53 - alpha2 * v53;
                float k_cap = v55 * rcp(Vo.z * (Vo.z * alpha2) + v53);

                float vx = alpha * Vo.x;
                float vy = alpha * Vo.y;
                float v56 = vy * vy + vx * vx;
                float inv_vh = rsqrt(Vo.z * Vo.z + v56);
                float3 Vh = float3(vx * inv_vh, vy * inv_vh, Vo.z * inv_vh);
                float cap_scale = mad(-Vh.z, k_cap, -1.0f);

                float3 H_local = float3(0.0f, 0.0f, 1.0f);
                H_world = N_spec;
                R_dir = V_in;
                bool sample_ok = false;

                [loop]
                for (uint attempt = 0u; attempt < 4u; ++attempt)
                {
                    uint slice = (bn_frame - attempt) & 7u;
                    uint bn_raw = asuint(t_blue_noise[(slice << 14u) | bn_xy].x);
                    float u0 = ((float)(bn_raw & 0xFFu) + 0.5f) * asfloat(0x3B800000u);
                    float u1 = ((float)((bn_raw >> 8u) & 0xFFu) + 0.5f) * asfloat(0x3B800000u);
                    float phi = u1 * asfloat(0x40C90FDBu);
                    float z_cap = mad(u0 * one_minus_bias, cap_scale, 1.0f);
                    float sin_t = sqrt(saturate(mad(-z_cap, z_cap, 1.0f)));
                    float s_phi, c_phi;
                    sincos(phi, s_phi, c_phi);

                    float3 c_vec = float3(mad(sin_t, c_phi, Vh.x), mad(sin_t, s_phi, Vh.y), max(0.0f, Vh.z + z_cap));
                    H_local = normalize(float3(alpha * c_vec.x, alpha * c_vec.y, c_vec.z));
                    H_world = H_local.x * onb_T + H_local.y * onb_B + H_local.z * N_spec;
                    float vh2 = dot(V_in, H_world) * 2.0f;
                    R_dir = V_in - vh2 * H_world;

                    if ((dot(N_spec, R_dir) >= 0.0f) & (dot(N_bent, R_dir) >= 0.0f))
                    {
                        sample_ok = true;
                        break;
                    }
                }

                // GGX VNDF PDF (0x1c2c..0x1cbc).
                float a2 = alpha * alpha;
                float a_hx = H_local.x * alpha;
                float a_hy = H_local.y * alpha;
                float a_hz = H_local.z * a2;
                float q_sum = a_hy * a_hy + a_hx * a_hx + a_hz * a_hz;
                float vo_z_sat = saturate(Vo.z);
                float denom_s = sqrt(v56 + vo_z_sat * vo_z_sat);
                float k_pdf = v55 * rcp(v53 + (Vo.z * Vo.z) * alpha2);
                float pdf_denom1 = mad(k_pdf, vo_z_sat, denom_s) * 4.0f;
                float v_dot_h = saturate(dot(-V_in, H_world));
                float vo_dot_h = dot(Vo, H_local);
                float t_q = MulLegacy(a2, rcp(q_sum));
                float pdf_num = (t_q * t_q) * ((asfloat(0x3F22F983u) * a2) * vo_dot_h);
                pdf = MulLegacy(pdf_num, rcp(pdf_denom1 * v_dot_h));

                if (!sample_ok)
                {
                    if (cb128[43].x != 0u)
                    {
                        R_dir = V_in;
                        failed_ray = true;
                    }
                    else
                    {
                        R_dir = V_in - (2.0f * dot(V_in, N_bent)) * N_bent;
                        failed_ray = false;
                    }
                    pdf = 0.15915494f;
                }
            }
            else
            {
                H_world = N_spec;
                R_dir = V_in - (2.0f * dot(V_in, N_spec)) * N_spec;
                pdf = asfloat(cb128[30].w);
            }

            float4 cb_cam_pdf = asfloat(cb128[30]);
            pdf = min(cb_cam_pdf.w, pdf);

            bool force_skip_trace = false;
            if (failed_ray)
            {
                force_skip_trace = (cb128[39].y != 0u);
            }

            // 24-bit integer hash jitter rand_u (0x1de8..0x1e78).
            uint h_seed = ((frame_idx & 7u) * 0x00C083C5u) + 0x3C6EF35Fu;
            uint h_x = Mad24(0x00C083C5u, src_x, 0x3C6EF35Fu);
            uint h_y = Mad24(0x00C083C5u, src_y, 0x3C6EF35Fu);
            h_x = Mad24(h_y, h_seed, h_x);
            h_y = Mad24(h_x, h_seed, h_y);
            uint t_x = (h_x >> 12u) ^ h_x;
            uint t_y = (h_y >> 12u) ^ h_y;
            uint h_z = Mad24(h_x, h_y, h_seed);
            uint t_z = (h_z >> 12u) ^ h_z;
            float rand_u = (float)(Mad24(t_y, t_z, t_x) & 0x00FFFFFFu) * asfloat(0x33800000u);

            float hit_dist = -1.0f;
            float hit_conf = 0.0f;
            uint  hit_flag = 0u;

            if (force_skip_trace)
            {
                hit_dist = 0.0f;
                hit_conf = 1.0f;
                hit_flag = 0u;
                u_hit_pos_rgbe[uint2(out_x, out_y)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
            }
            else
            {
                // Adaptive raymarch step count (0x1f28..0x1fb8).
                float facing = saturate(dot(R_dir, -V_in) * 2.0f);
                if (mat_sub == 3u)
                {
                    facing = max(facing, saturate((roughness + asfloat(0xBC23D70Au)) * 100.0f) * 0.5f);
                }
                int num_steps = (int)((float)(steps_word & 0x3FFFFFFFu) * mad(-0.75f, facing, 1.0f));
                bool check_prev_depth = steps_neg & (cb128[39].y != 0u);

                // Project ray start and end via cb130[22..25] (0x1fbc..0x20f4).
                float3 pos_end = pos + lin_depth * R_dir;
                float4 m_row0 = asfloat(cb130[22]);
                float4 m_row1 = asfloat(cb130[23]);
                float4 m_row2 = asfloat(cb130[24]);
                float4 m_row3 = asfloat(cb130[25]);

                float4 clip0 = pos.x * m_row0 + pos.y * m_row1 + pos.z * m_row2 + m_row3;
                float4 clip1 = pos_end.x * m_row0 + pos_end.y * m_row1 + pos_end.z * m_row2 + m_row3;

                float rcp_w0 = rcp(clip0.w);
                float rcp_w1 = rcp(clip1.w);
                float2 ndc0 = clip0.xy * rcp_w0;
                float2 ndc1 = clip1.xy * rcp_w1;
                float2 d_ndc = ndc1 - ndc0;
                float len_ndc = sqrt(d_ndc.x * d_ndc.x + d_ndc.y * d_ndc.y);
                float half_len = 0.5f * len_ndc;

                float tx = mad(-max(0.0f, abs(mad(ndc0.x, half_len, d_ndc.x)) - half_len),
                               rcp(max(asfloat(0x38D1B717u), abs(d_ndc.x))), 1.0f);
                float ty = mad(-max(0.0f, abs(mad(ndc0.y, half_len, d_ndc.y)) - half_len),
                               rcp(max(asfloat(0x38D1B717u), abs(d_ndc.y))), 1.0f);
                float t_clip = min(tx, ty);

                if (!(t_clip < asfloat(0x3CCCCCCDu)))
                {
                    uint shift_t1 = (shifts >> 26u) & 12u;
                    uint w_u = (uint)full_w_f;
                    uint px_lin = w_u * src_y + src_x;
                    uint t1_start = t_pixel_mask.Load(((px_lin >> 5u) << 2u) + shift_t1);
                    bool start_masked = (t1_start & (1u << (px_lin & 31u))) != 0u;

                    float z0 = clip0.z * rcp_w0;
                    float z1 = clip1.z * rcp_w1;
                    float scale_clip = t_clip * rcp(half_len);
                    float2 d_ndc_c = d_ndc * scale_clip;
                    float dz_c = (z1 - z0) * scale_clip;

                    float len_c = max(asfloat(0x38D1B717u), sqrt(d_ndc_c.x * d_ndc_c.x + d_ndc_c.y * d_ndc_c.y));
                    float clamp_scale = min(asfloat(cb128[48].x), len_c) * rcp(len_c);
                    float dz = dz_c * clamp_scale;
                    float2 uv0 = float2(mad(ndc0.x, 0.5f, 0.5f), mad(-ndc0.y, 0.5f, 0.5f));
                    float2 duv = float2(0.5f * (d_ndc_c.x * clamp_scale), -0.5f * (d_ndc_c.y * clamp_scale));

                    float inv_steps = rcp((float)num_steps);
                    float thickness = asfloat(cb128[23].y) * abs(dz) * inv_steps;

                    float t_ray = 1.0f;
                    float step_conf = 0.0f;
                    uint  hit_prev = 0u;

                    if (num_steps > 1)
                    {
                        float2 prev_dim = asfloat(cb128[6].xy);
                        t_ray = rand_u * inv_steps;
                        float prev_diff = 0.0f;
                        float cur_diff = 0.0f;
                        bool hit = false;
                        int max_iter = num_steps - 1;

                        for (int step = 0; step < max_iter; ++step)
                        {
                            t_ray += inv_steps;
                            float2 uv = mad(duv, t_ray, uv0);
                            float ray_z = mad(dz, t_ray, z0);

                            float scene_z = t_hiz_depth.SampleLevel(samp_point_clamp, uv, 0.0f).x;
                            scene_z = (scene_z != 1.0f) ? scene_z : 0.0f;

                            if (check_prev_depth)
                            {
                                float2 mv = t_motion.SampleLevel(samp_point_clamp, uv, 0.0f).xy;
                                float2 p_uv = uv + mv * float2(rcp_fw, rcp_fh);
                                float prev_z = 0.0f;
                                if ((p_uv.x > 0.0f) & (p_uv.y > 0.0f) & (p_uv.x < 1.0f) & (p_uv.y < 1.0f))
                                {
                                    uint2 p_px = (uint2)(p_uv * prev_dim);
                                    prev_z = t_prev_depth.Load(int3(p_px, 0)).y;
                                    float4 z_remap = asfloat(t128.Load4(1312u + shift_t128));
                                    if (asuint(z_remap.w) != asuint(1.0f))
                                    {
                                        prev_z = (prev_z > z_remap.w)
                                            ? mad(prev_z, z_remap.y, z_remap.z)
                                            : (prev_z * z_remap.x);
                                    }
                                }
                                if (prev_z > scene_z)
                                {
                                    scene_z = prev_z;
                                    hit_prev = 1u;
                                }
                            }

                            cur_diff = ray_z - scene_z;
                            if (cur_diff < 0.0f)
                            {
                                hit = true;
                                break;
                            }
                            prev_diff = cur_diff;
                        }

                        if (hit)
                        {
                            float denom = max(asfloat(0x38D1B717u), prev_diff - cur_diff);
                            float frac = saturate((-cur_diff) * rcp(denom));
                            t_ray = mad(frac, -inv_steps, t_ray);
                            step_conf = ((-cur_diff) < thickness) ? 1.0f : 0.0f;
                        }
                        else
                        {
                            step_conf = 0.0f;
                            t_ray = 1.0f;
                        }
                    }

                    t_ray = saturate(t_ray);
                    float2 hit_uv = mad(duv, t_ray, uv0);
                    float hit_z = mad(dz, t_ray, z0);

                    if (t_ray < 1.0f)
                    {
                        float4 gz = t_hiz_depth.GatherRed(samp_point_clamp, hit_uv);
                        float min_gz = min(min(gz.x, gz.y), min(gz.z, gz.w));
                        float gz_ok = (abs(min_gz - hit_z) < thickness) ? 1.0f : 0.0f;
                        step_conf = min(step_conf, gz_ok);
                        hit_z = min_gz;
                    }

                    float border = asfloat(cb128[root_c0 + 3u].z);
                    uint z_remap_w_u = t128.Load(1324u + shift_t128);

                    float edge_max = max(abs(mad(hit_uv.x, 2.0f, -1.0f)), abs(mad(hit_uv.y, 2.0f, -1.0f)));
                    float edge_thresh = mad(asfloat(0xBDCCCCCDu), rand_u, mad(border, -2.0f, 1.0f));
                    float2 uv_diff = hit_uv - (uv0 + duv);
                    float dist_to_end = sqrt(uv_diff.x * uv_diff.x + uv_diff.y * uv_diff.y);

                    float edge_ok = (edge_max < edge_thresh) ? 1.0f : 0.0f;
                    float end_ok  = (saturate(10.0f * dist_to_end) > rand_u) ? 1.0f : 0.0f;
                    float hit_weight = end_ok * (step_conf * edge_ok);

                    if ((!start_masked) & (z_remap_w_u != asuint(1.0f)))
                    {
                        uint2 h_px = (uint2)(hit_uv * float2(full_w_f, full_h_f));
                        uint h_lin = h_px.y * w_u + h_px.x;
                        uint t1_hit = t_pixel_mask.Load(((h_lin >> 5u) << 2u) + shift_t1);
                        if ((t1_hit & (1u << (h_lin & 31u))) != 0u)
                        {
                            hit_weight = 0.0f;
                        }
                    }

                    hit_flag = (hit_prev != 0u) ? 1u : 0u;

                    // Compute hit_pos if needed for hit_dist (hit_z > 0) OR RGBE output (hit_weight > 0).
                    if ((hit_z > 0.0f) | (hit_weight > 0.0f))
                    {
                        float hit_ndc_x = mad(hit_uv.x, 2.0f, -1.0f);
                        float hit_ndc_y = mad(1.0f - hit_uv.y, 2.0f, -1.0f);
                        float3 hit_ray = float3(
                            mad(ray_dx.x, hit_ndc_x, mad(ray_dy.x, hit_ndc_y, ray_orig.x)),
                            mad(ray_dx.y, hit_ndc_x, mad(ray_dy.y, hit_ndc_y, ray_orig.y)),
                            mad(ray_dx.z, hit_ndc_x, mad(ray_dy.z, hit_ndc_y, ray_orig.z)));
                        float hit_lin_z = proj_z_x * rcp(z_bias - hit_z);
                        float3 hit_pos = float3(
                            MulLegacy(hit_ray.x, hit_lin_z),
                            MulLegacy(hit_ray.y, hit_lin_z),
                            MulLegacy(hit_ray.z, hit_lin_z));

                        if (hit_weight > 0.0f)
                        {
                            float2 mv_hit = t_motion.SampleLevel(samp_point_clamp, hit_uv, 0.0f).xy;
                            float2 reproj_uv = hit_uv + mv_hit * float2(rcp_fw, rcp_fh);
                            bool disocc_ok = false;

                            if ((saturate(reproj_uv.x) == reproj_uv.x) & (saturate(reproj_uv.y) == reproj_uv.y))
                            {
                                float4 prev_lz = t_prev_lin_depth.GatherRed(samp_point_clamp, reproj_uv);
                                float depth_bias = asfloat(cb128[48].y);
                                float4 p = abs(prev_lz) + depth_bias;
                                float4 rel = abs(p - hit_lin_z) * rcp(max(asfloat(0x3727C5ACu), p));
                                float min_rel = min(min(rel.x, rel.y), min(rel.z, rel.w));
                                disocc_ok = !(min_rel > 0.125f);
                            }

                            if (!disocc_ok)
                            {
                                hit_weight = 0.0f;
                            }

                            float prob_thresh = asfloat(cb128[47].w);
                            hit_conf = hit_weight * ((rand_u < prob_thresh) ? 1.0f : 0.0f);

                            if (hit_conf > 0.0f)
                            {
                                float4 rm0 = asfloat(cb128[27]);
                                float4 rm1 = asfloat(cb128[28]);
                                float4 rm2 = asfloat(cb128[29]);
                                float depth_bias = asfloat(cb128[48].y);

                                float2 r_ndc = float2(mad(reproj_uv.x, 2.0f, -1.0f), mad(reproj_uv.y, -2.0f, 1.0f));
                                float3 r_dir = float3(
                                    mad(rm0.x, r_ndc.x, mad(rm0.y, r_ndc.y, rm0.z)),
                                    mad(rm1.x, r_ndc.x, mad(rm1.y, r_ndc.y, rm1.z)),
                                    mad(rm2.x, r_ndc.x, mad(rm2.y, r_ndc.y, rm2.z)));
                                float hit_ray_dist = MulLegacy(hit_lin_z - depth_bias, length(hit_ray));
                                float3 r_scaled = r_dir * hit_ray_dist;
                                float r_inv = rsqrt(dot(r_dir, r_dir));
                                float3 world_delta = (hit_pos - r_scaled * r_inv) + cb_cam_pdf.xyz;
                                if (hit_z == 0.0f)
                                {
                                    world_delta = float3(0.0f, 0.0f, 0.0f);
                                }
                                uint packed_rgbe = PackSigned9e5(world_delta);
                                u_hit_pos_rgbe[uint2(out_x, out_y)] = asfloat(uint4(packed_rgbe, packed_rgbe, packed_rgbe, packed_rgbe));
                            }
                        }

                        if (hit_z > 0.0f)
                        {
                            float3 dp = pos - hit_pos;
                            hit_dist = sqrt(dp.x * dp.x + dp.y * dp.y + dp.z * dp.z);
                        }
                    }
                }
            }

            // Ray classification (0x29ac..0x2a7c).
            bool rough_reject = false;
            if (mat_bit7)
            {
                rough_reject = saturate((roughness + asfloat(0xBCCCCCCDu)) * 40.0f) < rand_u;
            }

            bool use_ssr_hit = (cb128[38].w & 1u) == 1u;
            float r_thresh = (root_c0 == 0u) ? asfloat(0x3D99999Au) : asfloat(0x3C23D70Au);
            bool is_low_rough = (roughness <= r_thresh);

            uint ray_cls;
            if (use_ssr_hit & (hit_conf < 1.0f))
            {
                ray_cls = ((mat_sub != 3u) & rough_reject) ? 3u : 2u;
            }
            else
            {
                ray_cls = ((!use_ssr_hit) & (hit_conf == 0.0f)) ? 1u : 0u;
            }

            // Pack 32-bit u_out_u5 (0x2a80..0x2bac).
            uint sub_bits = 0u;
            if (!same_res)
            {
                uint dx_sub = src_x - (out_x << 1u);
                uint dy_sub = (src_y - (out_y << 1u)) << 1u;
                sub_bits = (dx_sub + dy_sub) << 24u;
            }

            float inv_l1 = rcp(abs(H_world.y) + abs(H_world.x) + abs(H_world.z));
            float ox = MulLegacy(H_world.x, inv_l1);
            float oy = MulLegacy(H_world.y, inv_l1);
            float neg_oz = saturate(MulLegacy(H_world.z, -inv_l1));
            float ex = ox + ((ox >= 0.0f) ? neg_oz : -neg_oz);
            float ey = oy + ((oy >= 0.0f) ? neg_oz : -neg_oz);
            uint qx = (uint)mad(asfloat(0x44FFF000u), ex, asfloat(0x44FFF000u));
            uint qy = (uint)mad(asfloat(0x44FFF000u), ey, asfloat(0x44FFF000u));

            uint packed_u5 = qx | sub_bits | (qy << 12u);
            packed_u5 = (packed_u5 & 0xFBFFFFFFu) | (water_flag ? 0x04000000u : 0u);
            packed_u5 = (packed_u5 & 0xF7FFFFFFu) | (is_low_rough ? 0x08000000u : 0u);
            packed_u5 = (packed_u5 & 0xEFFFFFFFu) | (flag_bit3 ? 0x10000000u : 0u);
            packed_u5 = (packed_u5 & 0xDFFFFFFFu) | ((mat_bit7 & (((ray_cls >> 1u) & 1u) == 1u)) ? 0x20000000u : 0u);
            packed_u5 = (ray_cls << 30u) | packed_u5;
            u_out_u5[uint2(out_x, out_y)] = asfloat(uint4(packed_u5, packed_u5, packed_u5, packed_u5));

            uint out_u4_val;

            if ((ray_cls & 2u) == 0u)
            {
                // SSR hit / non-RT path: water height + ray buffer store + global counters (0x2bbc..0x2ee4).
                float w_out = -1000.0f;
                float wd1 = t_water_depth1.Load(int3(src_x, src_y, 0)).x;
                float wd2 = t_water_depth2.Load(int3(src_x, src_y, 0)).x;
                if ((wd1 > 0.0f) | (wd2 > 0.0f))
                {
                    if (wd2 > wd1)
                    {
                        w_out = asfloat(t128.Load(880u + shift_t128));
                    }
                    else
                    {
                        float lin_wd1 = MulLegacy(proj_z_x, rcp(z_bias - wd1));
                        float cam_z = asfloat(cb130[12].z);
                        w_out = mad(lin_wd1, ray_z_fma, -cam_z);
                    }
                }
                if ((w_out == -1000.0f) & has_water_depth)
                {
                    float cam_z = asfloat(cb130[12].z);
                    w_out = (water_depth + pos.z) - cam_z;
                }
                if (w_out == -1000.0f)
                {
                    float cb129_b14 = asfloat(cb129[177].y);
                    if (cb129_b14 != -1.0f)
                    {
                        w_out = asfloat(cb129[147].x);
                    }
                }

                uint buf_idx = (uint)(3.0f * mad(out_w, (float)out_y, (float)out_x));
                u_ray_buf[min(buf_idx, 0x07FFFFFFu)] = float4(w_out, w_out, w_out, w_out);

                uint shift_u0 = (shifts >> 24u) & 12u;
                bool is_hit_entry = force_skip_trace | (hit_dist >= 0.0f);
                if (is_hit_entry)
                {
                    u_ray_buf[min(buf_idx + 1u, 0x07FFFFFFu)] = asfloat(uint4(hit_flag, hit_flag, hit_flag, hit_flag));
                    uint cnt_idx = cb128[47].x;
                    uint wave_cnt = WaveActiveCountBits(true);
                    if (WaveIsFirstLane())
                    {
                        uint bo = min(cnt_idx << 2u, 0x7FFFFFC0u - shift_u0) + shift_u0;
                        u_ray_counters.InterlockedAdd(bo, wave_cnt);
                    }
                    out_u4_val = cnt_idx;
                }
                else
                {
                    u_ray_buf[min(buf_idx + 1u, 0x07FFFFFFu)] = asfloat(uint4(0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu, 0xFFFFFFFFu));
                    uint cnt_idx = cb128[39].x;
                    uint wave_cnt = WaveActiveCountBits(true);
                    if (WaveIsFirstLane())
                    {
                        uint bo = min(cnt_idx << 2u, 0x7FFFFFC0u - shift_u0) + shift_u0;
                        u_ray_counters.InterlockedAdd(bo, wave_cnt);
                    }
                    out_u4_val = cnt_idx;
                }
            }
            else
            {
                // Needs RT ray fallback: compute tile weight contribution (0x2ee8..0x2f64).
                uint2 cb_w = cb128[43].zw;
                uint w = 1u;
                if (cb_w.x == 0u)
                {
                    uint wm2 = t_water_mask2.Load(int3(wm_x, wm_y, 0)).x;
                    bool has_wm2 = (wm2 & wm_bit) != 0u;
                    if (has_water_depth != has_wm2)
                    {
                        w = 8u;
                    }
                }
                if (mat_sub == 3u)
                {
                    w = max(cb_w.y, w);
                }
                tile_weight = w;
                out_u4_val = 0x0000FFFFu;
            }

            // Final per-pixel outputs (0x2f68..0x2fb4).
            u_out_dist_pdf[uint2(out_x, out_y)] = float4(hit_dist, pdf, 0.0f, 0.0f);
            u_out_depth[uint2(out_x, out_y)]    = float4(lin_depth, 0.0f, 0.0f, 0.0f);
            u_out_u4[uint2(out_x, out_y)]       = asfloat(uint4(out_u4_val, out_u4_val, out_u4_val, out_u4_val));
        }
    }

    // Group-wide 64-lane tile weight sum across both Wave32s with 1 single barrier (0x3018..0x3054).
    uint wave_w = WaveActiveSum(tile_weight);
    if (WaveIsFirstLane())
    {
        g_wave_weight[gi >> 5u] = wave_w;
    }
    GroupMemoryBarrierWithGroupSync();

    if (gi == 0u)
    {
        uint total_w = g_wave_weight[0] + g_wave_weight[1];
        if (total_w != 0u)
        {
            uint tile_size   = cb128[11].y;
            uint tile_stride = cb128[49].x;
            uint tile_idx    = (out_y / tile_size) * tile_stride + (out_x / tile_size);
            uint shift_u1    = (shifts >> 22u) & 12u;
            uint byte_off    = min(tile_idx << 2u, 0x7FFFFFC0u - shift_u1) + shift_u1;
            u_tile_weights.InterlockedAdd(byte_off, total_w);
        }
    }
}
