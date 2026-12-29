// 71883e40620a567a, compute: CS_TemporalResolve2_Opaque_FrameStatistics
// Screen-space / ray-traced opaque reflection temporal resolve, 5x5 YCoCg spatial moments,
// curved-surface virtual / MV / planar parallax history reprojection, variance & worklist append.
//
// Interface (100% promoted, ZERO t252 / t253 / t245 / ResourceDescriptorHeap, 24 root dwords):
// - b0, space0: UserData (12 dwords = uint4[3]):
//     ud[2].z = USER_GROUP_BASE (Other(260))
//     ud[2].w = USER_PROMOTED_SRV_SHIFTS (shift 11):
//               bits [1:0]=t128, [3:2]=t129, [5:4]=t130, [31:30]=u0 (raw table UAV, base=0)
// - b128, b129, space1: 2 native root CBVs (.cbvs)
// - t128..t130, space1: 3 native root raw SRVs (.srvs)
// - t0..t13, space2: 14 descriptor-table SRVs in 1-DWORD promoted_bundle (.tsrvs)
// - u0..u4, space2: 5 descriptor-table UAVs in 1-DWORD promoted_uav_bundle (.tuavs)
//
// Lossless optimizations vs translated Wave64->Wave32 DXIL:
// - Native [WaveSize(32)] [numthreads(64, 1, 1)] (2 Wave32s per 8x8 tile, exact 2x2 quad layout
//   for QuadReadAcrossX/Y/Diagonal; eliminates Wave64->Wave32 atomic wave-id init and 4 of 6
//   GroupMemoryBarrierWithGroupSync barriers -> only 2 barriers total).
// - Dynamic LDS tile fill: fills ONLY 8x8 = 64 entries (1 pass) when reflScale != 1 (half-res)
//   and ONLY 12x12 = 144 entries (3 passes, i < 144) when reflScale == 1 (full-res / ultra),
//   eliminating the 48 wasted columns 12..15 loads/writes per group of the patched binary
//   (6.22M fewer 4K texel loads/frame) and halving LDS from 4,620 B to 2,308 B.
// - Packs FP16 sample positions into a single 32-bit uint per LDS entry (1 load/store per tap).
// - Splits the shared packed/unpacked output store so both entry 16 (u3) and entry 18 (u4)
//   promote into the 1-DWORD UAV bundle, eliminating t252/t245/ResourceDescriptorHeap completely.
// - Deduplicates identical candidate coordinates among (cand0, cand1, cand2), folds all 3
//   evaluations into a single compact loop, and reuses winning prevDepth/prevNormal/prevRough
//   without re-fetching t3/t4.
// - Collapses thread-0-only worklist append from 60-inst Wave64 ballot/mbcnt emulation to a
//   single thread-0 InterlockedAdd + BufferStore, and wave-coalesces g_tileFlag writes.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[3];
};

cbuffer CbMain : register(b128, space1)
{
    uint4 cb0[49];
};

cbuffer CbView : register(b129, space1)
{
    uint4 cb1[30];
};

ByteAddressBuffer expBuf     : register(t128, space1); // slot 0 entry 22 (16 B)
ByteAddressBuffer camBuf     : register(t129, space1); // slot 1 entry 1  (84 B)
ByteAddressBuffer prevExpBuf : register(t130, space1); // slot 0 entry 34 (16 B)

Texture2D<float4> reflColorTex     : register(t0,  space2); // slot 1 entry 13 (0x1a0)
Texture2D<float4> depthTex         : register(t1,  space2); // slot 0 entry 94 (0xbc0)
Texture2D<float4> reflMetaTex      : register(t2,  space2); // slot 1 entry 6  (0x0c0)
Texture2D<float4> prevDepthTex     : register(t3,  space2); // slot 1 entry 9  (0x120)
Texture2D<float4> prevNormRoughTex : register(t4,  space2); // slot 1 entry 10 (0x140)
Texture2D<uint4>  gbufMatTex       : register(t5,  space2); // slot 0 entry 56 (0x700)
Texture2D<float4> mvTex            : register(t6,  space2); // slot 0 entry 66 (0x840)
Texture2D<float4> expLutTex        : register(t7,  space2); // slot 0 entry 86 (0xac0)
Buffer<float4>    tileListBuf      : register(t8,  space2); // slot 1 entry 0  (0x000)
Texture2D<float4> reflHitTex       : register(t9,  space2); // slot 1 entry 2  (0x040)
Texture2D<uint4>  prevStatsTex     : register(t10, space2); // slot 1 entry 5  (0x0a0)
Texture2D<uint4>  reflClassTex     : register(t11, space2); // slot 1 entry 7  (0x0e0)
Texture2D<float4> prevColorTex     : register(t12, space2); // slot 1 entry 8  (0x100)
Texture2D<float4> curNormRoughTex  : register(t13, space2); // slot 1 entry 11 (0x160)

RWByteAddressBuffer outCounterBuf    : register(u0, space2); // slot 1 entry 14 (0x1c0)
RWBuffer<float4>    outWorklistBuf   : register(u1, space2); // slot 1 entry 15 (0x1e0)
RWTexture2D<float4> outStatsTex      : register(u2, space2); // slot 1 entry 17 (0x220)
RWTexture2D<float4> outColorUnpacked : register(u3, space2); // slot 1 entry 16 (0x200)
RWTexture2D<float4> outColorPacked   : register(u4, space2); // slot 1 entry 18 (0x240)

static const uint  BUF_MAX_INDEX = 134217727u;
static const float LUMA_R        = 0.212500006f;  // 0x3e59999a
static const float LUMA_G        = 0.715399981f;  // 0x3f372474
static const float LUMA_B        = 0.0720999986f; // 0x3d93a92a

// 12x12 max LDS cache (2,308 B total vs 4,620 B in translated DXIL):
//   half-res (reflScale != 1): fills 8x8 at cy*12 + cx (cx, cy in 0..7)
//   full-res (reflScale == 1): fills 12x12 at cy*12 + cx (cx, cy in 0..11)
groupshared float g_cacheY[144];
groupshared float g_cacheCo[144];
groupshared float g_cacheCg[144];
groupshared uint  g_cachePos[144]; // packed f16(posX) | (f16(posY) << 16)
groupshared uint  g_tileFlag;

uint srv_bias(uint idx)
{
    return ((ud[2].w >> (idx << 1u)) & 3u) << 2u;
}

uint uav_bias(uint idx)
{
    return ((ud[2].w >> (30u - (idx << 1u))) & 3u) << 2u;
}

// Matches GFX10 v_cmp_lg_f32 0.0, x (false for +-0 and NaN, true otherwise).
bool is_nonzero(float x)
{
    return abs(x) > 0.0f;
}

bool is_nonzero3(float3 v)
{
    return (abs(v.x) > 0.0f) | (abs(v.y) > 0.0f) | (abs(v.z) > 0.0f);
}

// Matches GFX10 v_mul_legacy_f32(a, b): branchless select, 0 * inf/NaN -> 0.
float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float3 rgb_to_tonemapped_ycocg(float3 col, float expFwd, float tonemapScale)
{
    float r           = col.x * expFwd;
    float g           = col.y * expFwd;
    float b           = col.z * expFwd;
    float rPlusB      = (col.z + col.x) * expFwd;
    float halfRMinusB = ((col.x - col.z) * 0.5f) * expFwd;

    float luma   = mad(LUMA_B, b, mad(LUMA_R, r, LUMA_G * g));
    float invDen = rcp(mad(luma, tonemapScale, 1.0f));

    float rT  = legacy_mul(r, invDen);
    float gT  = legacy_mul(g, invDen);
    float bT  = legacy_mul(b, invDen);
    float rbT = legacy_mul(rPlusB, invDen);
    float co  = legacy_mul(halfRMinusB, invDen);

    float y  = mad(0.25f, rbT, 0.5f * gT);
    float cg = mad(-0.25f, bT, mad(gT, 0.5f, -(0.25f * rT)));
    return float3(y, co, cg);
}

float3 decode_oct24(float3 rgb, bool clampMinLen)
{
    uint3 n8  = uint3(255.0f * rgb);
    uint  n24 = n8.x | (n8.y << 8u) | (n8.z << 16u);
    float2 e  = mad(0.000488400517f, float2(n24 & 4095u, (n24 >> 12u) & 4095u), -1.0f);
    float  nz = (1.0f - abs(e.x)) - abs(e.y);
    float  t  = saturate(-nz);
    float  nx = e.x + select(e.x >= 0.0f, -t, t);
    float  ny = e.y + select(e.y >= 0.0f, -t, t);
    float  l2 = mad(nz, nz, mad(nx, nx, ny * ny));
    if (clampMinLen)
    {
        l2 = max(l2, 1.17549435e-38f);
    }
    float rlen = rsqrt(l2);
    return float3(legacy_mul(nx, rlen), legacy_mul(ny, rlen), legacy_mul(nz, rlen));
}

uint pack_rgb9e5(float3 rgb)
{
    float3 c    = min(max(rgb, 0.0f), 65408.0f);
    float  maxC = max(1.52587891e-05f, max(c.x, max(c.y, c.z)));
    uint   e    = (asuint(maxC) + 125845504u) & 2139095040u;
    float  bias = asfloat(e);
    uint   r    = asuint(bias + c.x) & 511u;
    uint   g    = asuint(bias + c.y);
    uint   b    = asuint(bias + c.z);
    return ((e << 4u) + 268435456u) | (b << 18u) | (g << 9u) | r;
}

bool project_prev_vp(
    float3 p,
    float4 vp0, float4 vp1, float4 vp2, float4 vp3,
    float2 screenRes,
    out int2 outCand)
{
    float clipW = vp3.w + mad(vp2.w, p.z, mad(vp1.w, p.y, vp0.w * p.x));
    float clipX = vp3.x + mad(vp2.x, p.z, mad(vp1.x, p.y, vp0.x * p.x));
    float clipY = vp3.y + mad(vp2.y, p.z, mad(vp1.y, p.y, vp0.y * p.x));

    float invW = rcp(clipW);
    float ndcX = legacy_mul(clipX, invW);
    float ndcY = legacy_mul(clipY, invW);

    float2 uvP = float2(mad(ndcX, 0.5f, 0.5f), mad(ndcY, -0.5f, 0.5f));
    outCand    = int2(round(mad(uvP, screenRes, -0.5f)));

    return ((outCand.x | outCand.y) >= 0)
         & ((float)outCand.x < screenRes.x)
         & ((float)outCand.y < screenRes.y);
}

[WaveSize(32)]
[numthreads(64, 1, 1)]
void main(uint3 gid : SV_GroupID, uint tid : SV_GroupIndex)
{
    const uint groupId   = gid.x + ud[2].z;
    const bool isThread0 = (tid == 0u);

    // 1. Tile coordinate decode (exact console 2x2 quad-swizzled 8x8 layout:
    //    lanes 4q..4q+3 form a 2x2 pixel quad for QuadReadAcrossX/Y/Diagonal).
    uint tileWord  = WaveReadLaneFirst(asuint(tileListBuf[min(groupId >> 2u, BUF_MAX_INDEX)].x));
    uint tileBaseX = (tileWord & 65535u) + ((groupId << 3u) & 8u);
    uint tileBaseY = (tileWord >> 16u)   + ((groupId << 2u) & 8u);

    uint localX = (((tid >> 2u) & 3u) << 1u) | (tid & 1u);
    uint localY = ((tid >> 4u) << 1u)        | ((tid >> 1u) & 1u);
    const uint2 pix = uint2(tileBaseX + localX, tileBaseY + localY);

    const float2 reflRes      = asfloat(cb0[0].xy);
    const float4 screenInfo   = asfloat(cb0[3]);
    const float2 screenRes    = screenInfo.xy;
    const float2 invScreenRes = screenInfo.zw;

    const float2 uv        = (float2(int2(pix)) + 0.5f) * invScreenRes;
    const int2   reflCoord = int2(reflRes * uv);

    if (isThread0)
    {
        g_tileFlag = 0u;
    }

    const float  tonemapScale = WaveReadLaneFirst(asfloat(cb0[9].x) * expLutTex.Load(int3(0, 0, 0)).x);
    const uint   reflScale    = WaveReadLaneFirst(
        select(screenRes.x == 0.0f, 0u, (uint)round(screenRes.x / reflRes.x)));
    const bool   isScale1  = (reflScale == 1u);
    const uint2  origin8   = pix & ~7u;
    const uint2  baseDiv   = isScale1 ? origin8 : ((reflScale == 2u) ? (origin8 >> 1u) : (origin8 / reflScale));
    const int2   cacheBase = int2(baseDiv) - 2;
    const float2 reflMax   = reflRes - 1.0f;
    const float  expFwd    = asfloat(expBuf.Load(srv_bias(0u)));

    // 2. Unified dynamic LDS reflection tile fill (ZERO wasted columns):
    //    - half-res (reflScale != 1): 8x8 = 64 entries in 1 pass
    //    - full-res (reflScale == 1): 12x12 = 144 entries in 3 passes (i < 144)
    const uint fillLimit = select(isScale1, 144u, 64u);
    [loop]
    for (uint i = tid; i < fillLimit; i += 64u)
    {
        uint cy  = select(isScale1, (i * 2731u) >> 15u, i >> 3u);
        uint cx  = select(isScale1, i - cy * 12u,       i & 7u);
        uint idx = select(isScale1, i,                  cy * 12u + cx);

        int2 sc       = int2(clamp(float2(int2((int)cx, (int)cy) + cacheBase), 0.0f, reflMax));
        int2 fullBase = sc * (int)reflScale;

        uint   sampleMeta = asuint(reflMetaTex.Load(int3(sc, 0)).x);
        float3 col        = 0.0f;
        uint2  subOff     = uint2(0u, 0u);

        if (sampleMeta == 0xFFFFFFFFu)
        {
            float d = depthTex.Load(int3(fullBase, 0)).x;
            if (is_nonzero(d))
            {
                col = reflColorTex.Load(int3(fullBase, 0)).xyz;
            }
        }
        else
        {
            subOff = uint2((sampleMeta >> 24u) & 1u, (sampleMeta >> 25u) & 1u);
            col    = reflColorTex.Load(int3(fullBase + int2(subOff), 0)).xyz;
        }

        uint2  posU  = asuint(fullBase) + subOff;
        float3 ycocg = rgb_to_tonemapped_ycocg(col, expFwd, tonemapScale);

        g_cacheY[idx]   = ycocg.x;
        g_cacheCo[idx]  = ycocg.y;
        g_cacheCg[idx]  = ycocg.z;
        g_cachePos[idx] = (uint)asuint16(float16_t((float)posU.x))
                        | ((uint)asuint16(float16_t((float)posU.y)) << 16u);
    }

    GroupMemoryBarrierWithGroupSync();

    // 3. Classification mask & 2x2 quad validity exchange (all lanes active for QuadReadAcross*).
    uint classWord = reflClassTex.Load(int3(pix, 0)).y;
    bool oob       = ((int)pix.x >= (int)screenRes.x) | ((int)pix.y >= (int)screenRes.y);
    bool bit2      = ((classWord >> 2u) & 1u) != 0u;
    bool zeroClass = (classWord == 0u);
    bool valid     = !(oob | bit2 | zeroClass);

    uint validU  = select(valid, 1u, 0u);
    uint qValidX = QuadReadAcrossX(validU);
    uint qValidY = QuadReadAcrossY(validU);
    uint qValidD = QuadReadAcrossDiagonal(validU);

    // Console keeps thread 0 active through main body so it can evaluate g_tileFlag/worklist.
    const bool enterMain = valid | isThread0;

    // State carried across the wave-uniform QuadReadAcross curvature block.
    float3 N          = 0.0f;
    float3 viewPos    = 0.0f;
    float3 ray        = 0.0f;
    float3 mean       = 0.0f;
    float3 stdDev     = 0.0f;
    float3 curYCoCg   = 0.0f;
    float4 hitInfo    = 0.0f;
    float  linearZ    = 0.0f;
    float  hitDepthD  = 0.0f;
    float  roughness  = 0.0f;
    uint   matClass   = 0u;
    bool   ownNonZero = false;

    if (enterMain)
    {
        const uint camBias = srv_bias(1u);
        float  depth  = depthTex.Load(int3(pix, 0)).x;
        hitInfo       = reflHitTex.Load(int3(reflCoord, 0));
        float4 cam8   = asfloat(camBuf.Load4(camBias + 8u));
        float4 cam24  = asfloat(camBuf.Load4(camBias + 24u));
        float3 cam40  = asfloat(camBuf.Load3(camBias + 40u));
        float3 dProj  = asfloat(cb1[10].xyz);

        // Linear depth & hit depth delta.
        linearZ   = legacy_mul(cam8.x, rcp((cam8.y + 1.0f) - depth));
        hitDepthD = mad(dProj.z, hitInfo.w, mad(dProj.x, hitInfo.y, dProj.y * hitInfo.z));

        // Own sample read from LDS (all pixels at full-res; 1 hashed pixel per 2x2 block at half-res).
        bool isFullRes = (screenRes.x == reflRes.x);
        bool hasOwn    = isFullRes;
        if (!isFullRes)
        {
            uint2 jitter = cb0[32].xy;
            uint  bx     = pix.x & ~1u;
            uint  by     = pix.y & ~1u;
            uint  h0     = by * 1664525u + 1013904223u;
            uint  t0     = (h0 + bx) * 1664525u + 1013904223u;
            uint  h1     = t0 * 1664525u + h0;
            h1           = (h1 >> 16u) ^ h1;
            uint  t1     = ((t0 >> 16u) ^ t0) + h1 * 1664525u;
            uint  hx     = ((t1 >> 16u) ^ t1) + jitter.x;
            uint  h2     = t1 * 1664525u + h1;
            uint  hy     = ((h2 >> 16u) ^ h2) + jitter.y;
            hasOwn       = (pix.x == (bx | (hx & 1u))) & (pix.y == (by | (hy & 1u)));
        }

        int2   rel      = reflCoord - cacheBase;
        float3 ownYCoCg = 0.0f;
        if (hasOwn)
        {
            uint ownIdx = (uint)rel.y * 12u + (uint)rel.x;
            ownYCoCg    = float3(g_cacheY[ownIdx], g_cacheCo[ownIdx], g_cacheCg[ownIdx]);
        }
        ownNonZero = is_nonzero3(ownYCoCg);

        // Camera ray, view position, current normal & roughness.
        float ndcX = mad(uv.x, 2.0f, -1.0f);
        float ndcY = mad(1.0f - uv.y, 2.0f, -1.0f);
        ray = float3(
            mad(cam8.z,  ndcX, mad(ndcY, cam8.w,  cam24.x)),
            mad(cam24.y, ndcX, mad(ndcY, cam24.z, cam24.w)),
            mad(cam40.x, ndcX, mad(ndcY, cam40.y, cam40.z)));
        viewPos = ray * linearZ;

        float4 curNR = curNormRoughTex.Load(int3(pix, 0));
        roughness    = curNR.w;
        N            = decode_oct24(curNR.xyz, false);

        // 4. 5x5 spatial neighborhood moments in LDS (exact console dx=-2..2 outer, dy=-2..2 inner order).
        float3    m1        = 0.0f;
        float3    m2        = 0.0f;
        float16_t wSum      = float16_t(0.0);
        float16_t2 pixPos16 = float16_t2((float)(int)pix.x, (float)(int)pix.y);
        uint      yBase     = (uint)(rel.y - 2) * 12u;

        [loop]
        for (int dx = -2; dx <= 2; ++dx)
        {
            uint colBase = yBase + (uint)(rel.x + dx);
            [unroll]
            for (uint ky = 0u; ky < 5u; ++ky)
            {
                uint   idx = colBase + ky * 12u;
                float3 c   = float3(g_cacheY[idx], g_cacheCo[idx], g_cacheCg[idx]);
                if (is_nonzero3(c))
                {
                    uint       pPacked = g_cachePos[idx];
                    float16_t2 pos16   = float16_t2(
                        asfloat16((uint16_t)pPacked),
                        asfloat16((uint16_t)(pPacked >> 16u)));
                    float16_t2 d  = pos16 - pixPos16;
                    float16_t  d2 = d.x * d.x + d.y * d.y;
                    float16_t  w  = float16_t(1.0) / mad(d2, float16_t(5.0), float16_t(1.0));
                    float      wf = (float)w;
                    m1    = mad(wf, c, m1);
                    m2    = mad(c * c, wf, m2);
                    wSum += w;
                }
            }
        }

        float invW = select(wSum > float16_t(0.0), rcp((float)wSum), 0.0f);
        mean       = m1 * invW;
        stdDev     = sqrt(abs(mad(invW, m2, -(mean * mean))));

        bool useMean = (wSum > float16_t(0.0)) & !ownNonZero;
        curYCoCg     = select(useMean, mean, ownYCoCg);

        matClass = gbufMatTex.Load(int3(pix, 0)).y & 7u;
    }

    // 5. Quad-wide surface curvature estimation (executed with all lanes active for valid QuadReadAcross*).
    float curv   = 0.0f;
    bool  doCurv = enterMain & (qValidX != 0u) & (qValidY != 0u) & (qValidD != 0u);
    if (WaveActiveAnyTrue(doCurv))
    {
        float3 dNx = N - QuadReadAcrossX(N);
        float3 dPx = viewPos - QuadReadAcrossX(viewPos);
        float3 dNy = N - QuadReadAcrossY(N);
        float3 dPy = viewPos - QuadReadAcrossY(viewPos);
        float3 dNd = N - QuadReadAcrossDiagonal(N);
        float3 dPd = viewPos - QuadReadAcrossDiagonal(viewPos);
        if (doCurv)
        {
            float c0 = length(dNx) * rcp(max(0.000199999995f, length(dPx)));
            float c1 = length(dNy) * rcp(max(0.000199999995f, length(dPy)));
            float c2 = length(dNd) * rcp(max(0.000199999995f, length(dPd)));
            curv = (c0 + c1 + c2) * 0.333333343f;
        }
    }

    // 6. History reprojection (3 candidates), temporal resolve, output stores & tile-flag evaluation.
    bool needTile = false;
    if (enterMain)
    {
        // Compute all 3 candidate coordinates upfront so projection geometry dies before the loop.
        float  sgn  = select(N.z >= 0.0f, 1.0f, -1.0f);
        float  a    = rcp(N.z + sgn);
        float  nxA  = legacy_mul(N.x, a);
        float  nyA  = legacy_mul(N.y, a);
        float  nxS  = N.x * sgn;
        float  nxyA = nyA * N.x;

        float3 T1 = float3(mad(nxA, nxS, -1.0f), nxyA * sgn, nxS);
        float3 T2 = float3(nxyA, legacy_mul(nyA, N.y) - sgn, N.y);

        float3 camDelta  = asfloat(cb0[30].xyz);
        float3 hitOffset = hitInfo.yzw;
        float  hitDist   = abs(hitInfo.x);

        float  rlenRay = rsqrt(dot(ray, ray));
        float3 V       = float3(
            legacy_mul(ray.x, rlenRay),
            legacy_mul(ray.y, rlenRay),
            legacy_mul(ray.z, rlenRay));
        float  twoVN   = 2.0f * (V.y * N.y + V.x * N.x + V.z * N.z);
        float3 R       = mad(rlenRay, ray, -(twoVN * N));

        float  twoHN   = 2.0f * (hitOffset.y * N.y + hitOffset.x * N.x + hitOffset.z * N.z);
        float3 reflOff = mad(-twoHN, N, hitOffset);

        // Reference hit point in previous-frame camera space.
        float3 pHit = mad(R, hitDist, (viewPos - hitOffset) + camDelta);

        // Candidate 0: curved-surface virtual reflection position.
        float3 rLen   = R * hitDist;
        float  projN  = dot(rLen, N);
        float  projT1 = dot(rLen, T1);
        float  projT2 = dot(rLen, T2);
        float  invC   = rcp(mad(curv + curv, projN, 1.0f));
        float  k1     = legacy_mul(projT1, invC);
        float  k2     = legacy_mul(projT2, invC);
        float  kN     = legacy_mul(projN,  invC);
        float3 pVirt  = (viewPos + (k1 * T1 + k2 * T2 - kN * N)) - reflOff;

        float4 vp0 = asfloat(cb1[26]);
        float4 vp1 = asfloat(cb1[27]);
        float4 vp2 = asfloat(cb1[28]);
        float4 vp3 = asfloat(cb1[29]);

        int2 cand0;
        bool inB0 = project_prev_vp(pVirt, vp0, vp1, vp2, vp3, screenRes, cand0);

        // Candidate 1: motion-vector surface reprojection.
        float2 mv      = mvTex.Load(int3(pix, 0)).xy;
        float2 mvScale = asfloat(camBuf.Load2(srv_bias(1u) + 76u));
        float2 prevUv1 = mad(mvScale, mv, uv);
        int2   cand1   = int2(round(mad(prevUv1, screenRes, -0.5f)));
        bool   inB1    = ((cand1.x | cand1.y) >= 0)
                       & ((float)cand1.x < screenRes.x)
                       & ((float)cand1.y < screenRes.y);
        inB1 = inB1 & !(inB0 & (cand1.x == cand0.x) & (cand1.y == cand0.y));

        // Candidate 2: planar parallax reprojection along view ray (linearZ + hitDist).
        float3 pPlanar = ray * (hitDist + linearZ);
        int2   cand2;
        bool   inB2 = project_prev_vp(pPlanar, vp0, vp1, vp2, vp3, screenRes, cand2);
        inB2 = inB2
             & !(inB0 & (cand2.x == cand0.x) & (cand2.y == cand0.y))
             & !(inB1 & (cand2.x == cand1.x) & (cand2.y == cand1.y));

        // Evaluate unique in-bounds candidates in a single compact loop.
        float  bestErr      = 3.40282347e+38f;
        int    bestX        = -1;
        int    bestY        = -1;
        float  winPrevDepth = 0.0f;
        float3 winPrevN     = 0.0f;
        float  winPrevRough = 0.0f;

        if (inB0 | inB1 | inB2)
        {
            float3 prevRayX = asfloat(cb0[27].xyz);
            float3 prevRayY = asfloat(cb0[28].xyz);
            float3 prevRayZ = asfloat(cb0[29].xyz);

            [loop]
            for (uint ci = 0u; ci < 3u; ++ci)
            {
                bool activeCand = select(ci == 0u, inB0, select(ci == 1u, inB1, inB2));
                if (activeCand)
                {
                    int2 cand = select(ci == 0u, cand0, select(ci == 1u, cand1, cand2));

                    float4 pNR    = prevNormRoughTex.Load(int3(cand, 0));
                    float  pDepth = prevDepthTex.Load(int3(cand, 0)).x;
                    float3 prevN  = decode_oct24(pNR.xyz, true);

                    float pNdcX = mad(((float)cand.x + 0.5f) *  2.0f, invScreenRes.x, -1.0f);
                    float pNdcY = mad(((float)cand.y + 0.5f) * -2.0f, invScreenRes.y,  1.0f);

                    float3 prevRay = float3(
                        mad(prevRayX.x, pNdcX, mad(prevRayX.y, pNdcY, prevRayX.z)),
                        mad(prevRayY.x, pNdcX, mad(prevRayY.y, pNdcY, prevRayY.z)),
                        mad(prevRayZ.x, pNdcX, mad(prevRayZ.y, pNdcY, prevRayZ.z)));

                    float  pRlenRay = rsqrt(dot(prevRay, prevRay));
                    float3 prevV    = float3(
                        legacy_mul(prevRay.x, pRlenRay),
                        legacy_mul(prevRay.y, pRlenRay),
                        legacy_mul(prevRay.z, pRlenRay));
                    float  pTwoVN   = 2.0f * (prevV.y * prevN.y + prevV.x * prevN.x + prevV.z * prevN.z);
                    float3 prevR    = mad(pRlenRay, prevRay, -(pTwoVN * prevN));

                    float  absD   = abs(pDepth);
                    float3 toHit  = mad(absD, -prevRay, pHit);
                    float  distSq = dot(toHit, toHit);
                    float  dist   = sqrt(distSq);
                    float  align  = dot(prevR, toHit);
                    float  err    = abs(mad(-dist, align, distSq));

                    bool isFirst = (ci == 0u);
                    bool better  = isFirst | (err < bestErr);
                    bestErr      = select(isFirst, err, min(err, bestErr));
                    if (better)
                    {
                        bestX        = cand.x;
                        bestY        = select(isFirst, cand.y, -cand.y);
                        winPrevDepth = pDepth;
                        winPrevN     = prevN;
                        winPrevRough = pNR.w;
                    }
                }
            }
        }

        // 7. History color fetch, disocclusion validation, and confidence weight.
        int2      histCoord     = int2(max(bestX, -bestX), max(bestY, -bestY));
        float16_t confidence    = float16_t(1.0);
        uint      prevStats     = 0u;
        uint      prevDepthSign = 0u;
        bool      histValid     = false;
        float3    histYCoCg     = 0.0f;

        if (bestX != -1)
        {
            float3 prevRgb = prevColorTex.Load(int3(histCoord, 0)).xyz;
            if (is_nonzero3(prevRgb))
            {
                float prevExpFwd = asfloat(prevExpBuf.Load(srv_bias(2u)));
                prevStats        = prevStatsTex.Load(int3(histCoord, 0)).x;
                histYCoCg        = rgb_to_tonemapped_ycocg(prevRgb, prevExpFwd, tonemapScale);

                float depthThresh  = 0.150000006f * max(9.99999975e-06f, linearZ);
                float depthBias    = asfloat(cb0[48].y);
                float absPrevD     = abs(winPrevDepth);
                float dDiff1       = abs(absPrevD - linearZ);
                float dDiff2       = abs(depthBias + ((-linearZ - hitDepthD) + absPrevD));
                float minDepthDiff = min(dDiff1, dDiff2);

                prevDepthSign     = select(winPrevDepth < 0.0f, 1u, 0u);
                uint prevMatClass = (prevStats >> 13u) & 7u;
                histValid         = (minDepthDiff < depthThresh) & (matClass == prevMatClass);

                if (bestY >= 0)
                {
                    float ndot   = mad(N.z, winPrevN.z, mad(N.x, winPrevN.x, N.y * winPrevN.y));
                    float rDiff  = abs(roughness - winPrevRough);
                    float cRough = saturate(-50.0f * (rDiff + (-0.0199999996f)));
                    float cNorm  = saturate(100.000099f * (ndot + (-0.99000001f)));
                    confidence   = float16_t(cRough * cNorm);

                    if (is_nonzero(hitDist - 10000.0f))
                    {
                        float     rTerm = saturate(5.0f * roughness);
                        float     eTerm = bestErr + (-0.0500000007f);
                        float16_t boost = float16_t(saturate((eTerm + rTerm) * 1.05263162f));
                        confidence      = mad(boost, float16_t(1.0) - confidence, confidence);
                    }
                }
            }
        }

        // 8. Temporal variance update, neighborhood clamp & temporal accumulation.
        float  variance       = tonemapScale * stdDev.x;
        int    histCount      = 1;
        float3 outYCoCg       = mean;
        uint   enableTemporal = cb0[39].y;

        if (!histValid | (enableTemporal == 0u))
        {
            float floor1 = asfloat(cb0[25].y);
            float floor2 = asfloat(cb0[40].y);
            variance     = max(floor1, max(floor2, max(variance, 0.400000006f)));
        }
        else
        {
            int   maxHist = min(asint(cb0[8].x), 31);
            float prevVar = 0.0f;
            int   baseCnt = maxHist;
            if (prevDepthSign == 0u)
            {
                uint prevCnt = (prevStats >> 10u) & 7u;
                prevVar      = (float)(prevStats & 127u) * 0.00787401572f;
                baseCnt      = select(prevCnt == 0u, maxHist, (int)prevCnt);
            }
            histCount = min(maxHist, baseCnt + 1);
            variance  = mad(0.899999976f, prevVar - variance, variance);

            float16_t loK = mad(confidence, float16_t(1.0), float16_t(1.0));
            float16_t hiK = mad(confidence, float16_t(2.0), float16_t(2.0));
            float     num = mad(-(float)loK, stdDev.x, abs(histYCoCg.x - mean.x));
            float     den = ((float)hiK - (float)loK) * stdDev.x;
            float     cfR = legacy_mul(-num, rcp(den));
            float     cfW = saturate(cfR + 1.0f);

            int   effFrames = min(maxHist, (int)(1u << ((uint)(histCount - 1) & 31u)));
            float baseAlpha = select(ownNonZero, 1.0f - rcp((float)effFrames), 0.980000019f);
            float blendW    = max(0.25f, cfW * baseAlpha);

            if (cb0[10].x != 0u)
            {
                float2 clampRange = asfloat(cb0[8].zw);
                float2 histUv     = (float2(histCoord) + 0.5f) * invScreenRes;
                float  uvDist     = length(histUv - uv);
                float  boxScale   = mad(clampRange.y - clampRange.x, saturate(variance + variance), clampRange.x);
                float3 boxMin     = mad(-boxScale, stdDev, mean);
                float3 boxMax     = mad( boxScale, stdDev, mean);
                float3 clamped    = clamp(histYCoCg, boxMin, boxMax);
                float  unclampW   = saturate(mad(-50.0f, uvDist, 1.0f)) * cfW;
                histYCoCg         = mad(histYCoCg - clamped, unclampW, clamped);
            }

            outYCoCg = mad(histYCoCg - curYCoCg, blendW, curYCoCg);
        }

        // 9. Inverse YCoCg, inverse tonemap, inverse exposure & UAV stores.
        if (!zeroClass & !bit2)
        {
            float r = (outYCoCg.y + outYCoCg.x) - outYCoCg.z;
            float g = outYCoCg.z + outYCoCg.x;
            float b = (outYCoCg.x - outYCoCg.y) - outYCoCg.z;

            float  luma   = mad(LUMA_B, b, mad(LUMA_R, r, LUMA_G * g));
            float  invDen = rcp(mad(-luma, tonemapScale, 1.0f));
            float  expInv = asfloat(expBuf.Load(srv_bias(0u) + 4u));
            float3 rgbOut = float3(
                legacy_mul(r, invDen),
                legacy_mul(g, invDen),
                legacy_mul(b, invDen)) * expInv;

            if (cb0[42].x != 0u)
            {
                outColorPacked[pix] = asfloat(pack_rgb9e5(rgbOut)).xxxx;
            }
            else
            {
                outColorUnpacked[pix] = float4(rgbOut, 0.0f);
            }

            uint packedVar = (uint)(127.0f * saturate(variance));
            uint packedCnt = min(7u, (uint)histCount);
            uint statsWord = (matClass << 13u) | (packedCnt << 10u) | packedVar;
            outStatsTex[pix] = asfloat(statsWord).xxxx;
        }

        // 10. Per-pixel variance threshold test for 8x8 tile flag.
        if (!bit2)
        {
            float score = saturate(200.0f * (roughness + (-0.00999999978f))) * variance;
            needTile    = (score > asfloat(cb0[40].y));
        }
    }

    // Coalesce wave flag into groupshared g_tileFlag (at most 1 LDS write per wave).
    if (WaveActiveAnyTrue(needTile) && WaveIsFirstLane())
    {
        g_tileFlag = 1u;
    }

    GroupMemoryBarrierWithGroupSync();

    // Thread 0 appends this 8x8 tile to the worklist unless skipped by cb0[40].z with flag == 0.
    if (isThread0)
    {
        uint flag = g_tileFlag;
        if ((cb0[40].z == 0u) | (flag != 0u))
        {
            uint baseIdx;
            outCounterBuf.InterlockedAdd(uav_bias(0u), 1u, baseIdx);
            uint tilesPerRow = (uint)(0.125f * screenRes.x);
            uint tileIdx     = (pix.y >> 3u) * tilesPerRow + (pix.x >> 3u);
            uint packedTile  = (flag << 24u) | tileIdx;
            outWorklistBuf[min(baseIdx, BUF_MAX_INDEX)] = asfloat(packedTile).xxxx;
        }
    }
}
