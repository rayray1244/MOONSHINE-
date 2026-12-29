// 940c2635dc1312f4, compute: Screen-Space Radiance Probe GI sampling — SSS/translucent tile pass
// (tile list 1: reservoir resampling, L2 SH irradiance with bent-normal cone clamping,
//  material/SSS translucency decode + back-lit RGB9E5 probe radiance, distant sky fallback,
//  and octahedral specular probes).
// #1 non-replaced every-frame compute shader (0.243 ms avg / 0.458 ms max, 28/33 windows).
//
// Interface (matches translation 1:1):
// - b0, space0: UserData (8 dwords): ud[1].x = tab0, ud[1].y = tab1, ud[1].z = USER_GROUP_BASE (Other(260))
// - t252, space1: descriptor table slot lists
// - t253, space1: per-slot raw buffer view byte shifts
// - s0, s1, space0: immediate static samplers
// - ResourceDescriptorHeap: CBVs, raw SRVs, Buffer<float4>, Texture2D<float4>
// - u0.., space2: RWTexture2D<float4> outputs as descriptor-table UAVs (.tuavs)
//
// Optimizations vs translated DXIL (3,889 IR insts, 124 raw loads, 51 tex ops, 215 selects, 300 branches):
// - Native [WaveSize(32)] [numthreads(8, 4, 1)] (1 exact Ampere wave per thread group).
// - Collapses 27-branch matId flag switch + 50-block SSS decode tree (~950 IR insts) into 2 bitmask checks
//   + lazy matId==19 profile fetch; eliminates dead matId 21/22/29 path (tab0+384 bitmask buffer, env+1500,
//   and 4 dead SSS profile loads).
// - Collapses 3x duplicated probe-grid reservoir loops (~900 IR insts) into a single unified 6-pass loop
//   with loop-invariant grid/depth/shift terms hoisted outside.
// - Collapses 3x duplicated 27-FMad L2 SH evaluators (~600 IR insts) into a single unified [loop] evaluator.
// - Collapses 5x unrolled translucent RGB9E5 probe fetches into one compact [loop] (skipped if transTint==0).
// - Collapses 2x duplicated octahedral specular probe atlas samplers into one [loop] sharing the probe
//   tangent basis, tile coordinates, and atlas metadata.
// - Coalesces tab1/tab0 descriptor table loads and buffer loads (camBuf, giBuf, envBuf, cbMain, probeBuf).

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer CbMain : register(b128, space1)
{
    uint4 cbMain_d[32];
};

cbuffer CbTile : register(b129, space1)
{
    uint4 cbTile_d[181];
};

cbuffer CbCam : register(b130, space1)
{
    uint4 cbCam_d[13];
};

ByteAddressBuffer camBuf : register(t128, space1);
ByteAddressBuffer giBuf  : register(t129, space1);
ByteAddressBuffer envBuf : register(t130, space1);
ByteAddressBuffer expBuf : register(t131, space1);

ByteAddressBuffer probeBuf         : register(t0,  space2);
ByteAddressBuffer shBuf            : register(t1,  space2);
ByteAddressBuffer sssBuf           : register(t2,  space2);
Buffer<float4>    tileListBuf      : register(t3,  space2);
Texture2D<float4> depthTex         : register(t4,  space2);
Texture2D<float4> tileMaskTex      : register(t5,  space2);
Texture2D<float4> altDepthTex      : register(t6,  space2);
Texture2D<float4> gbufMatTex       : register(t7,  space2);
Texture2D<float4> gbufCTex         : register(t8,  space2);
Texture2D<float4> gbufDTex         : register(t9,  space2);
Texture2D<float4> gbufExtraTex     : register(t10, space2);
Texture2D<float4> gbufETex         : register(t11, space2);
Texture2D<float4> gbufNormRoughTex : register(t12, space2);
Texture2D<float4> hfTexA           : register(t13, space2);
Texture2D<float4> hfTexB           : register(t14, space2);
Buffer<float4>    noiseBuf         : register(t15, space2);
Texture2D<float4> bentNormTex      : register(t16, space2);
Buffer<float4>    transProbeBuf    : register(t17, space2);
Texture2D<float4> skyMapTex        : register(t18, space2);
Buffer<float4>    probeAgeBuf      : register(t19, space2);
Texture2D<float4> giFlagsTex       : register(t20, space2);
Texture2D<float4> probeAtlasTex    : register(t21, space2);
Texture2D<float4> gbufSpecNormTex  : register(t22, space2);
Buffer<float4>    probeColorBuf    : register(t23, space2);

// Output textures: descriptor-table UAVs (`.tuavs`, space2), one per tab1 entry the
// program stores to (uavTab1_<byte offset of the entry>). The host binds the view the
// title's table names there, or a null UAV of the dimension when it holds none.
RWTexture2D<float4> uavTab1_352 : register(u0, space2);
RWTexture2D<float4> uavTab1_384 : register(u1, space2);
RWTexture2D<float4> uavTab1_416 : register(u2, space2);
RWTexture2D<float4> uavTab1_448 : register(u3, space2);
RWTexture2D<float4> uavTab1_480 : register(u4, space2);
RWTexture2D<float4> uavTab1_512 : register(u5, space2);

ByteAddressBuffer t_tables : register(t252, space1);

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

static const uint NULL_VIEW_SLOT = 999999u;
static const uint RAW_MAX_OFFSET = 2147483584u;
static const uint BUF_MAX_INDEX  = 134217727u;

static const float INV_PI      = 0.318309873f;
static const float THREE_BY_PI = 0.954929531f;

uint srv_bias(uint idx)
{
    return ((ud[1].w >> (idx << 1u)) & 3u) << 2u;
}

uint tsrv_bias(uint idx)
{
    return ((ud[1].w >> (30u - (idx << 1u))) & 3u) << 2u;
}

uint table_word_at(uint table_dw_base, uint entry_byte_off)
{
    return t_tables.Load(table_dw_base + (entry_byte_off >> 3u));
}

uint raw_off(uint base_off, uint off)
{
    uint sum = base_off + off;
    return min(select(sum < base_off, off, sum), RAW_MAX_OFFSET);
}

float3 decode_oct24(float3 rgb)
{
    uint3 n8 = uint3(255.0f * rgb);
    uint n24 = n8.x | (n8.y << 8u) | (n8.z << 16u);
    float2 e = mad(0.000488400517f, float2(n24 & 4095u, (n24 >> 12u) & 4095u), -1.0f);
    float nz = 1.0f - abs(e.x) - abs(e.y);
    float t  = saturate(-nz);
    float2 xy = e + select(e >= 0.0f, -t, t);
    return normalize(float3(xy, nz));
}

float3 decode_norm8x3(uint w)
{
    float3 n = mad(0.00784313772f, float3(w & 255u, (w >> 8u) & 255u, (w >> 16u) & 255u), -1.0f);
    return normalize(n);
}

float3 reconstruct_ray(float2 ndc, float4 cam8, float4 cam24, float3 cam40)
{
    return float3(
        mad(cam8.z,  ndc.x, mad(cam8.w,  ndc.y, cam24.x)),
        mad(cam24.y, ndc.x, mad(cam24.z, ndc.y, cam24.w)),
        mad(cam40.x, ndc.x, mad(cam40.y, ndc.y, cam40.z)));
}

uint pack_rgb9e5(float3 rgb)
{
    float3 c = min(max(rgb, 0.0f), 65408.0f);
    float maxC = max(1.52587891e-05f, max(c.x, max(c.y, c.z)));
    uint e = (asuint(maxC) + 125845504u) & 2139095040u;
    float bias = asfloat(e);
    uint r = asuint(bias + c.x) & 511u;
    uint g = asuint(bias + c.y);
    uint b = asuint(bias + c.z);
    return ((e << 4u) + 268435456u) | (b << 18u) | (g << 9u) | r;
}

float3 unpack_rgb9e5(uint w)
{
    float scale = exp2((float)((int)(w >> 27u) - 24));
    return float3(w & 511u, (w >> 9u) & 511u, (w >> 18u) & 511u) * scale;
}

float hash24_to_unit(uint seed)
{
    uint h = seed & 16777215u;
    h = h * 12616645u + 1013904223u;
    h ^= (h >> 12u);
    h = (h & 16777215u) * 12616645u + 1289706101u;
    h ^= (h >> 12u);
    h = (h & 16777215u) * 12616645u + 1640531513u;
    h = (h & 16777215u) ^ (h >> 12u);
    return (float)h * 5.96046448e-08f;
}

struct SHBasis
{
    float b0, b1, b2, b3, b4, b5, b6, b7, b8;
};

float3 eval_probe_sh(uint shBase, int probeIdx, SHBasis b)
{
    uint shOff = raw_off(shBase, asuint(probeIdx) * 56u);

    // Chunked 16B load -> unpack -> FMA in exact 0..8 order on all 3 channels (0 ULP exact, -3 peak VGPRs).
    uint4 u0 = shBuf.Load4(shOff);
    float3 acc = float3(f16tof32(u0.x), f16tof32(u0.x >> 16u), f16tof32(u0.y)) * b.b0;
    acc.xy = mad(float2(f16tof32(u0.y >> 16u), f16tof32(u0.w >> 16u)), b.b1, acc.xy);
    acc.xy = mad(float2(f16tof32(u0.z), f16tof32(u0.z >> 16u)), b.b2, acc.xy);
    float b2z = f16tof32(u0.w);

    uint4 u1 = shBuf.Load4(min(shOff + 16u, RAW_MAX_OFFSET));
    acc.z = mad(f16tof32(u1.y >> 16u), b.b1, acc.z);
    acc.z = mad(b2z, b.b2, acc.z);
    acc = mad(float3(f16tof32(u1.x), f16tof32(u1.x >> 16u), f16tof32(u1.y)), b.b3, acc);
    acc = mad(float3(f16tof32(u1.z), f16tof32(u1.z >> 16u), f16tof32(u1.w)), b.b4, acc);
    float r7x = f16tof32(u1.w >> 16u);

    uint4 u2 = shBuf.Load4(min(shOff + 32u, RAW_MAX_OFFSET));
    acc = mad(float3(f16tof32(u2.x), f16tof32(u2.x >> 16u), f16tof32(u2.y)), b.b5, acc);
    acc = mad(float3(f16tof32(u2.z), f16tof32(u2.z >> 16u), f16tof32(u2.w)), b.b6, acc);
    acc = mad(float3(r7x, f16tof32(u2.y >> 16u), f16tof32(u2.w >> 16u)), b.b7, acc);

    uint2 u3 = shBuf.Load2(min(shOff + 48u, RAW_MAX_OFFSET));
    acc = mad(float3(f16tof32(u3.x), f16tof32(u3.x >> 16u), f16tof32(u3.y)), b.b8, acc);
    return max(0.0f, acc);
}

[WaveSize(32)]
[numthreads(8, 4, 1)]
void main(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID)
{
    const uint groupId = gid.x + ud[1].z;

    // 1. Load main CBV, full-res viewport dimensions, and resolve tile list 1 pixel coordinate.
    const uint camBias = srv_bias(0u);
    float4 cam68 = asfloat(camBuf.Load4(camBias + 68u));

    const uint checkerboardMode = cbMain_d[31].z;

    uint tilesW = ((uint)cam68.x + 15u) >> 4u;
    uint tilesH = ((uint)cam68.y + 15u) >> 4u;
    uint shiftAmt = select(checkerboardMode != 0u, 2u, 3u);
    uint maskAmt  = select(checkerboardMode != 0u, 2u, 6u);
    uint tileIdx  = tilesW * tilesH + (groupId >> shiftAmt);

    uint tileWord = WaveReadLaneFirst(asuint(tileListBuf[min(tileIdx, BUF_MAX_INDEX)].x));

    uint localX = ((groupId << 3u) & 8u) + gtid.x;
    uint localY = ((groupId & maskAmt) << 1u) + gtid.y;
    uint pixX   = (tileWord & 65535u) + localX;
    uint pixY   = (tileWord >> 16u) + select(checkerboardMode != 0u, ((tileWord + localX) & 1u) + (localY << 1u), localY);
    const uint2 pix = uint2(pixX, pixY);

    float4 screenParams = asfloat(cbMain_d[1]);
    if (((float)pixX > screenParams.x - 1.0f) | ((float)pixY > screenParams.y - 1.0f))
    {
        return;
    }

    // 2. Optional 16x16 tile skip mask (1 uniform load/wave) or depth == 0 -> unified early clear.
    bool doClear = false;
    uint2 tileEnable = cbTile_d[157].zw; // +2512 .zw
    if ((tileEnable.x != 0u) & (tileEnable.y != 0u))
    {
        // tileWord is a wave-uniform 16x16 tile origin; load the mask once per wave before touching depthTex.
        doClear = (WaveReadLaneFirst(asuint(tileMaskTex.Load(int3((tileWord & 65535u) >> 4u, tileWord >> 20u, 0)).x)) != 0u);
    }

    float depth = 0.0f;
    if (!doClear)
    {
        depth = depthTex.Load(int3(pix, 0)).x;
        doClear = (depth == 0.0f);
    }

    if (doClear)
    {
        if (cbMain_d[2].w != 0u)
        {
            RWTexture2D<float4> outDiffP = uavTab1_480;
            outDiffP[pix] = 0.0f;
        }
        else
        {
            RWTexture2D<float4> outDiffU = uavTab1_448;
            outDiffU[pix] = 0.0f;
        }
        return;
    }

    // 3. Reconstruct camera ray, full-res depth, normal, blue noise, and jittered probe grid pos.
    //    (Defer fullPix, rayDir, roughSq, invLinearZ, SSS/translucency decode, heightfield tint,
    //    worldPos, and viewDir past the reservoir & SH loops to minimize peak VGPRs.)
    const float2 uv = saturate((float2(pix) + 0.5f) * screenParams.zw);

    float4 cam8  = asfloat(camBuf.Load4(camBias + 8u));
    float4 cam24 = asfloat(camBuf.Load4(camBias + 24u));
    float3 cam40 = asfloat(camBuf.Load3(camBias + 40u));

    float2 fullPixF = cam68.xy * uv;
    uint2  fullPix  = uint2(fullPixF);
    float2 fullNdc  = float2(
        mad(cam68.z + cam68.z, (float)fullPix.x + 0.5f, -1.0f),
        mad(-(cam68.w + cam68.w), (float)fullPix.y + 0.5f, 1.0f));
    float3 initRayDir = reconstruct_ray(fullNdc, cam8, cam24, cam40);

    bool useAltDepth = (cbMain_d[20].y & 1u) != 0u;
    float fullDepth = depth;
    if (useAltDepth)
    {
        fullDepth = abs(altDepthTex.Load(int3(fullPix, 0)).x);
    }
    else if (!WaveActiveAllTrue((fullPix.x == pix.x) & (fullPix.y == pix.y)))
    {
        fullDepth = depthTex.Load(int3(fullPix, 0)).x;
    }

    float linearZ        = cam8.x / ((cam8.y + 1.0f) - fullDepth);
    float initInvLinearZ = 1.0f / linearZ;

    float3 N = decode_oct24(gbufNormRoughTex.Load(int3(pix, 0)).xyz);

    const uint giBias = srv_bias(1u);
    uint3 gridMeta = giBuf.Load3(giBias + 1796u); // gridW, gridH, cellSize
    const uint  gridW     = gridMeta.x;
    const uint  gridH     = gridMeta.y;
    const float cellSizeF = (float)gridMeta.z;

    const uint frameIndex = cbMain_d[2].z;
    uint noiseIdx  = (pixX & 127u) | ((pixY << 7u) & 16256u) | ((frameIndex << 14u) & 114688u);
    uint noiseWord = asuint(noiseBuf[noiseIdx].x);
    float2 bnXY    = ((float2(noiseWord & 255u, (noiseWord >> 8u) & 255u) + 0.5f) * 0.00390625f) * 2.0f - 1.0f;
    uint   bnZBits = asuint(((float)((noiseWord >> 16u) & 255u) + 0.5f) * 0.00390625f);

    float  jitterScale = asfloat(cbMain_d[6].z); // +96 .z
    float2 jitterDir   = bnXY * jitterScale;
    uint2  jitPix      = uint2(mad(cellSizeF, jitterDir, fullPixF));
    float2 jitNdc      = float2(
        mad(cam68.z + cam68.z, (float)jitPix.x + 0.5f, -1.0f),
        mad(-(cam68.w + cam68.w), (float)jitPix.y + 0.5f, 1.0f));
    float3 jitRay   = reconstruct_ray(jitNdc, cam8, cam24, cam40);
    float  jitDepth = useAltDepth
        ? abs(altDepthTex.Load(int3(jitPix, 0)).x)
        : depthTex.Load(int3(jitPix, 0)).x;
    float  jitZ     = cam8.x / ((cam8.y + 1.0f) - jitDepth);

    // negPlaneD_invZ = -dot(initRayDir * linearZ, N) * initInvLinearZ = -dot(initRayDir, N)
    float negPlaneD_invZ = -dot(initRayDir, N);
    float relPlaneD = abs(mad(dot(jitRay, N), jitZ * initInvLinearZ, negPlaneD_invZ));
    float jitAtten  = mad(exp2(-10000.0f * (relPlaneD * relPlaneD)), 0.75f, 0.25f);
    float2 gridPos  = mad(jitAtten, jitterDir, fullPixF * (1.0f / cellSizeF));

    // 4. Unified 6-pass probe-grid reservoir sampling (2x2 footprint + 2 fallback neighbors).
    const uint probeBase = tsrv_bias(0u);
    const int  maxLayers = asint(cbMain_d[31].y);

    int4   topIdx    = int4(-1, -1, -1, -1);
    float4 topWeight = 0.0f;
    int    bestFallbackIdx   = -1;
    float  bestFallbackScore = 0.0f;
    int    risIdx            = -1;
    float  risWeightSum      = 0.0f;

    if (maxLayers > 0)
    {
        const int    maxGridX        = (int)gridW - 1;
        const int    maxGridY        = (int)gridH - 1;
        const uint   gridStride      = gridW * gridH;
        const float2 gridScale       = float2((float)gridW, (float)gridH) * cam68.zw;
        const float  invSafeZ        = 1.0f / max(9.99999975e-06f, linearZ);
        const float  neg4_3_invSafeZ = -1.33333337f * invSafeZ;
        const int    layerCap        = min(maxLayers, 4096);

        // Hoist linear ray-dot-N projection in pixel coordinates (eliminates reconstruct_ray + *pZ + dot + *cam68.zw per probe).
        const float  dotXN      = dot(float3(cam8.z, cam24.y, cam40.x), N);
        const float  dotYN      = dot(float3(cam8.w, cam24.z, cam40.y), N);
        const float  dotZN      = dot(float3(cam24.x, cam24.w, cam40.z), N);
        const float3 rayDotN_px = float3(
            (2.0f * dotXN) * cam68.z,
            (-2.0f * dotYN) * cam68.w,
            (dotZN - dotXN) + dotYN) * initInvLinearZ;

        [loop]
        for (uint pass = 0u; pass < 6u; ++pass)
        {
            if ((pass >= 4u) & (risWeightSum != 0.0f))
            {
                break;
            }

            // Compute outer-pass cell coords from gridPos (avoids holding 6 live int VGPRs across inner layer loop).
            int cx, cy;
            if (pass < 4u)
            {
                int2 baseCell = int2(gridPos - 0.5f);
                cx = baseCell.x + (int)(pass >> 1u);
                cy = baseCell.y + (int)(pass & 1u);
            }
            else
            {
                int2   curCell  = int2(gridPos);
                float2 cellDiff = (0.5f - gridPos) + floor(gridPos);
                int    stepX    = select(cellDiff.x < 0.0f, -1, select(cellDiff.x > 0.0f, 1, 0));
                int    stepY    = select(cellDiff.y < 0.0f, -1, select(cellDiff.y > 0.0f, 1, 0));
                cx = select(pass == 4u, curCell.x + stepX, curCell.x);
                cy = select(pass == 4u, curCell.y,         curCell.y + stepY);
            }
            uint probeIdx = (uint)clamp(cy, 0, maxGridY) * gridW + (uint)clamp(cx, 0, maxGridX);

            [loop]
            for (int layer = 0; layer < layerCap; ++layer)
            {
                uint3 pRaw = probeBuf.Load3(raw_off(probeBase, probeIdx * 12u));
                float pZ = asfloat(pRaw.y);
                if (pZ < 0.0f)
                {
                    break;
                }

                uint   pWord0 = pRaw.x;
                float3 pRawN  = float3(pRaw.z & 255u, (pRaw.z >> 8u) & 255u, (pRaw.z >> 16u) & 255u) - 127.5f;
                float  ndot   = max(0.0f, dot(pRawN, N) * rsqrt(dot(pRawN, pRawN)));
                float  absDz  = abs(pZ - linearZ);

                // bestFallbackIdx is only used when risIdx == -1; skip FDIV once any valid RIS probe is found.
                if (risIdx == -1)
                {
                    float fbNum = max(0.5f, ndot);
                    float fbDen = absDz + 1.0f;
                    if (fbNum > bestFallbackScore * fbDen)
                    {
                        bestFallbackScore = fbNum / fbDen;
                        bestFallbackIdx   = (int)probeIdx;
                    }
                }

                float wDepth = saturate(mad(neg4_3_invSafeZ, absDz, 1.0f));
                if ((ndot > 0.0f) & (wDepth > 0.0f))
                {
                    float2 pCoord05 = float2(pWord0 & 8191u, (pWord0 >> 13u) & 8191u) + 0.5f;
                    float2 dGrid    = mad(gridScale, pCoord05, -gridPos);
                    float  pPlaneD  = mad(pZ, mad(rayDotN_px.x, pCoord05.x, mad(rayDotN_px.y, pCoord05.y, rayDotN_px.z)), negPlaneD_invZ);
                    // exp2(A) * exp2(B) = exp2(A + B) (both exponents <= 0): halves SFU exp2 throughput cost.
                    float  wExp     = exp2(mad(-500000.0f, pPlaneD * pPlaneD, -2.88539004f * dot(dGrid, dGrid)));
                    float  w        = ((ndot * ndot) * wDepth) * wExp;

                    if (w > 0.0f)
                    {
                        risWeightSum += w;
                        float u = hash24_to_unit(probeIdx + bnZBits);
                        if (u * risWeightSum < w)
                        {
                            risIdx = (int)probeIdx;
                        }

                        uint  minSlot = 0u;
                        float minW    = topWeight.x;
                        if (topWeight.y < minW) { minSlot = 1u; minW = topWeight.y; }
                        if (topWeight.z < minW) { minSlot = 2u; minW = topWeight.z; }
                        if (topWeight.w < minW) { minSlot = 3u; minW = topWeight.w; }

                        // Exact zero-extra-VGPR log-space equivalence of exp2(log2(u) / w) > minW (w > 0):
                        // eliminates fdiv + exp2 SFUs without holding a duplicate float4 topLogW across the loop.
                        if (log2(u) > w * max(log2(minW), -126.0f))
                        {
                            topIdx    = select(uint4(0u, 1u, 2u, 3u) == minSlot, (int)probeIdx, topIdx);
                            topWeight = select(uint4(0u, 1u, 2u, 3u) == minSlot, w,             topWeight);
                        }
                    }
                }

                if ((pWord0 & 0x80000000u) == 0u)
                {
                    break;
                }
                probeIdx += gridStride;
            }
        }
    }

    const bool noProbeFound  = (risWeightSum == 0.0f);
    const int  selectedProbe = select(risIdx != -1, risIdx, bestFallbackIdx);

    // 5. Compact material/SSS translucency decode (recompute fullPix post-reservoir to save 2 VGPRs).
    const uint envBias = srv_bias(2u);
    float2 sssInvWh = asfloat(cbMain_d[1].zw);
    float2 sssCamXY = asfloat(camBuf.Load2(camBias + 68u));
    uint2  sssFullPix = uint2(sssCamXY * saturate(mad(float2((int2)pix), sssInvWh, 0.5f * sssInvWh)));

    uint gbufMatY  = asuint(gbufMatTex.Load(int3(sssFullPix, 0)).y);
    bool isFoliage = ((gbufMatY >> 3u) & 1u) != 0u;

    bool   hasTrans  = false;
    bool   isSub3    = false;
    float  sssThick  = 0.0f;
    float3 transTint = 0.0f;

    if (((gbufMatY & 3u) != 1u) & ((gbufMatY & 7u) != 4u))
    {
        uint  matId  = ((uint)(255.0f * gbufCTex.Load(int3(sssFullPix, 0)).w)) & 31u;
        float gbufDw = gbufDTex.Load(int3(sssFullPix, 0)).w;

        [branch]
        if (matId == 19u)
        {
            hasTrans = true;
            sssThick = gbufDw;
            float2 extraZW = gbufExtraTex.Load(int3(sssFullPix, 0)).zw;
            uint val16 = ((uint)(255.0f * extraZW.y) << 8u) + (uint)(255.0f * extraZW.x);
            uint profIdx = envBuf.Load(envBias + select(val16 > 32767u, 1504u, 1508u));

            uint sssBase = tsrv_bias(2u);
            uint profOff = profIdx * 48u;
            float3 sssRGB = asfloat(sssBuf.Load3(raw_off(sssBase, profOff + 16u))) * 0.00100000005f;
            if (any(sssRGB > 0.0f))
            {
                float3 p36 = asfloat(sssBuf.Load3(raw_off(sssBase, profOff + 36u)));
                float d = lerp(p36.y, p36.z, exp2(p36.x * log2(1.0f - sssThick)));
                float3 e = exp2((-0.48089835f * d) / max(9.99999975e-05f, sssRGB));
                transTint = (0.25f * e * mad(e, e, 3.0f)) * THREE_BY_PI;
            }
        }
        else
        {
            uint matBit = 1u << matId;
            bool alwaysTrans = (matBit & 0x181400A0u) != 0u; // matId in {5, 7, 18, 20, 27, 28}
            bool condTrans   = ((matBit & 0x0000181Cu) != 0u) & (gbufDw > 0.0f); // matId in {2, 3, 4, 11, 12}
            hasTrans = alwaysTrans | condTrans;
            if (hasTrans)
            {
                bool doScalar = (matId == 5u) | (matId == 27u) | (gbufDw > 0.0f);
                if (doScalar)
                {
                    float oneMinusEy = 1.0f - gbufETex.Load(int3(sssFullPix, 0)).y;
                    float thickIn = select(
                        matId == 27u,
                        (float)(((uint)(255.0f * gbufDw) >> 4u) & 15u) * 0.0666666701f,
                        gbufDw);
                    sssThick = saturate(oneMinusEy * thickIn);
                    float s = 0.200000003f * sssThick;
                    if (s > 0.0f)
                    {
                        float a = saturate(sssThick + sssThick);
                        float e = exp2(mad(a * a, 0.0913706869f, -0.0961796716f) / max(9.99999975e-05f, s));
                        float v = (0.25f * e * mad(e, e, 3.0f)) * THREE_BY_PI;
                        transTint = v.xxx;
                    }
                }
            }
        }
        isSub3 = hasTrans & ((gbufMatY & 7u) == 3u);
    }

    // 6. 5-tap bent-normal cross filter via coalesced 24-lane halo load + WaveReadLaneAt (0 ULP exact)
    //    and cone-clamped L2 SH basis. Cuts bentNormTex loads 160->56/warp (-65%, 5->2 TEX) & sqrt -65%.
    float3 bnC  = mad(bentNormTex.Load(int3(pixX, pixY, 0)).xyz, 2.0f, -1.0f);
    float  lenC = length(bnC);

    uint lane  = WaveGetLaneIndex();
    uint lx    = lane & 7u;
    uint ly    = lane >> 3u;
    uint baseX = WaveReadLaneFirst(pixX);
    uint baseY = WaveReadLaneFirst(pixY);
    bool canWaveShuffleBN = (WaveActiveCountBits(true) == 32u)
        & WaveActiveAllTrue((pixX == baseX + lx) & (pixY == baseY + ly));

    float3 bnSum    = bnC;
    float  bnLenSum = lenC;
    float  bnWSum   = 1.0f;

    if (canWaveShuffleBN)
    {
        float3 bnH  = 0.0f;
        float  lenH = 0.0f;
        if (lane < 24u)
        {
            uint hx = select(lane < 16u, baseX + lx, select(lane < 20u, baseX - 1u, baseX + 8u));
            uint hy = select(lane < 8u,  baseY - 1u, select(lane < 16u, baseY + 4u, baseY + (lane & 3u)));
            bnH  = mad(bentNormTex.Load(int3(hx, hy, 0)).xyz, 2.0f, -1.0f);
            lenH = length(bnH);
        }

        uint   rLane  = min(lane + 1u, 31u);
        uint   rHalo  = 20u + ly;
        float3 bnR    = select(lx < 7u, WaveReadLaneAt(bnC,  rLane), WaveReadLaneAt(bnH,  rHalo));
        float  lenR   = select(lx < 7u, WaveReadLaneAt(lenC, rLane), WaveReadLaneAt(lenH, rHalo));
        float  wR     = select(dot(bnR, N) > 0.0f, 0.800000012f, 0.0f);
        bnSum    = mad(bnR,  wR, bnSum);
        bnLenSum = mad(lenR, wR, bnLenSum);
        bnWSum  += wR;

        uint   lLane  = lane - select(lx > 0u, 1u, 0u);
        uint   lHalo  = 16u + ly;
        float3 bnL    = select(lx > 0u, WaveReadLaneAt(bnC,  lLane), WaveReadLaneAt(bnH,  lHalo));
        float  lenL   = select(lx > 0u, WaveReadLaneAt(lenC, lLane), WaveReadLaneAt(lenH, lHalo));
        float  wL     = select(dot(bnL, N) > 0.0f, 0.800000012f, 0.0f);
        bnSum    = mad(bnL,  wL, bnSum);
        bnLenSum = mad(lenL, wL, bnLenSum);
        bnWSum  += wL;

        uint   dLane  = min(lane + 8u, 31u);
        uint   dHalo  = 8u + lx;
        float3 bnD    = select(ly < 3u, WaveReadLaneAt(bnC,  dLane), WaveReadLaneAt(bnH,  dHalo));
        float  lenD   = select(ly < 3u, WaveReadLaneAt(lenC, dLane), WaveReadLaneAt(lenH, dHalo));
        float  wD     = select(dot(bnD, N) > 0.0f, 0.800000012f, 0.0f);
        bnSum    = mad(bnD,  wD, bnSum);
        bnLenSum = mad(lenD, wD, bnLenSum);
        bnWSum  += wD;

        uint   uLane  = lane - select(ly > 0u, 8u, 0u);
        float3 bnU    = select(ly > 0u, WaveReadLaneAt(bnC,  uLane), bnH);
        float  lenU   = select(ly > 0u, WaveReadLaneAt(lenC, uLane), lenH);
        float  wU     = select(dot(bnU, N) > 0.0f, 0.800000012f, 0.0f);
        bnSum    = mad(bnU,  wU, bnSum);
        bnLenSum = mad(lenU, wU, bnLenSum);
        bnWSum  += wU;
    }
    else
    {
        float3 bnR = mad(bentNormTex.Load(int3(pixX + 1u, pixY,      0)).xyz, 2.0f, -1.0f);
        float3 bnL = mad(bentNormTex.Load(int3(pixX - 1u, pixY,      0)).xyz, 2.0f, -1.0f);
        float3 bnD = mad(bentNormTex.Load(int3(pixX,      pixY + 1u, 0)).xyz, 2.0f, -1.0f);
        float3 bnU = mad(bentNormTex.Load(int3(pixX,      pixY - 1u, 0)).xyz, 2.0f, -1.0f);

        float wR = select(dot(bnR, N) > 0.0f, 0.800000012f, 0.0f);
        float wL = select(dot(bnL, N) > 0.0f, 0.800000012f, 0.0f);
        float wD = select(dot(bnD, N) > 0.0f, 0.800000012f, 0.0f);
        float wU = select(dot(bnU, N) > 0.0f, 0.800000012f, 0.0f);

        bnSum    = mad(bnU, wU, mad(bnD, wD, mad(bnL, wL, mad(bnR, wR, bnC))));
        bnLenSum = mad(length(bnU), wU, mad(length(bnD), wD, mad(length(bnL), wL, mad(length(bnR), wR, lenC))));
        bnWSum   = 1.0f + wR + wL + wD + wU;
    }

    float  invBnW   = 1.0f / bnWSum;
    float  bentLen  = bnLenSum * invBnW;
    float3 bnDir    = normalize(bnSum);

    float3 shDir   = N;
    float  aoFinal = bentLen;
    float  coneCos = -1.0f;
    if (bentLen < 1.0f)
    {
        float2 cbMain224xy = asfloat(cbMain_d[14].xy);
        float  bentPowDef  = asfloat(cbMain_d[31].w);
        float  camScale    = asfloat(cbCam_d[5].y); // +80 .y
        float  cam68y      = asfloat(camBuf.Load(camBias + 72u));
        float  distT       = saturate((0.0500000007f * camScale * cam68y) / linearZ);
        float  pExp        = lerp(cbMain224xy.x, select(isFoliage, cbMain224xy.y, bentPowDef), distT);
        aoFinal            = exp2(pExp * log2(bentLen));

        float aoWeight = asfloat(cbMain_d[13].w); // +208 .w
        if (hasTrans)
        {
            float aoWeightTrans = asfloat(cbMain_d[15].z); // +240 .z
            aoWeight = lerp(aoWeight, aoWeightTrans, saturate(sssThick + sssThick));
        }
        float aoBlend = mad(aoWeight, aoFinal - 1.0f, 1.0f);
        coneCos       = saturate(1.0f - aoBlend);
        if (aoBlend > 0.0f)
        {
            float3 bentUnit = bnDir * (bentLen / aoFinal);
            shDir = normalize(lerp(bentUnit, N, aoBlend));
        }
    }

    // Precompute bentDotN before SH loop so shDir (3 VGPRs) and bentLen (1 VGPR) die before eval_probe_sh.
    const float bentDotN = saturate((1.17647052f * bentLen) * dot(shDir, N));

    float c2 = coneCos * coneCos;
    float oneMinusC2 = 1.0f - c2;
    float k1 = 1.02332675f * mad(-c2, coneCos, 1.0f); // 2.09439516f * 0.488602519f
    float z2 = mad(3.0f, mad(-c2, c2, 1.0f), -2.0f * oneMinusC2);
    float k2 = 0.858085513f * z2;

    SHBasis shB;
    shB.b0 = 0.886227012f * oneMinusC2;
    shB.b1 = shDir.x * k1;
    shB.b2 = shDir.y * k1;
    shB.b3 = shDir.z * k1;
    shB.b4 = (shDir.x * shDir.z) * k2;
    shB.b5 = (shDir.y * shDir.z) * k2;
    shB.b6 = (shDir.x * shDir.y) * k2;
    shB.b7 = (shDir.x * shDir.x - shDir.y * shDir.y) * (0.5f * k2);
    shB.b8 = mad(shDir.z * shDir.z, 0.743123889f, -0.247707963f) * z2;

    // 7. Unified L2 SH evaluation across top-4 probes (plus single-probe fallback if sum == 0).
    //    shAcc doubles as fallbackSh when shWSum == 0 (mutually exclusive -> -3 VGPRs).
    const uint shBase = tsrv_bias(1u);

    float3 shAcc  = 0.0f;
    float  shWSum = 0.0f;

    [loop]
    for (uint k = 0u; k < 5u; ++k)
    {
        bool isFallback = (k == 4u);
        int pid = select(k == 0u, topIdx.x,
                  select(k == 1u, topIdx.y,
                  select(k == 2u, topIdx.z,
                  select(k == 3u, topIdx.w, selectedProbe))));
        float pw = select(k == 0u, topWeight.x,
                   select(k == 1u, topWeight.y,
                   select(k == 2u, topWeight.z,
                   select(k == 3u, topWeight.w, 0.0f))));
        bool active = select(isFallback, shWSum == 0.0f, (pw > 0.0f) & (pid != -1));
        if (active)
        {
            float3 rgb = eval_probe_sh(shBase, pid, shB);
            if (isFallback)
            {
                shAcc = rgb;
            }
            else
            {
                float3 comp = select(rgb > 1.0f, sqrt(rgb), rgb);
                shAcc  = mad(comp, pw, shAcc);
                shWSum += pw;
            }
        }
    }

    float2 expCur = asfloat(expBuf.Load2(srv_bias(3u)));

    float3 diffIrr;
    if (shWSum > 0.0f)
    {
        float3 avg = shAcc / shWSum;
        float3 expanded = select(avg > 1.0f, avg * avg, avg);
        diffIrr = (expanded * INV_PI) * expCur.x;
    }
    else
    {
        diffIrr = (shAcc * INV_PI) * expCur.x;
    }

    // 8. Translucent back-lit RGB9E5 probe radiance (non-zero transTint implies hasTrans, letting hasTrans die before SH).
    [branch]
    if (any(transTint > 0.0f))
    {
        float3 transAcc  = 0.0f;
        float  transWSum = 0.0f;

        [loop]
        for (uint k = 0u; k < 5u; ++k)
        {
            bool isFb = (k == 4u);
            int pid = select(k == 0u, topIdx.x,
                      select(k == 1u, topIdx.y,
                      select(k == 2u, topIdx.z,
                      select(k == 3u, topIdx.w, selectedProbe))));
            float pw = select(k == 0u, topWeight.x,
                       select(k == 1u, topWeight.y,
                       select(k == 2u, topWeight.z,
                       select(k == 3u, topWeight.w, 0.0f))));
            bool active = select(isFb, transWSum == 0.0f, pw > 0.0f);
            if (active)
            {
                float3 rgb = unpack_rgb9e5(asuint(transProbeBuf[min(asuint(pid), BUF_MAX_INDEX)].x));
                if (isFb)
                {
                    transAcc = rgb;
                }
                else
                {
                    transAcc  = mad(rgb, pw, transAcc);
                    transWSum += pw;
                }
            }
        }

        float3 transIrr = (transWSum > 0.0f) ? (transAcc / transWSum) : transAcc;
        diffIrr = mad(transIrr * transTint, expCur.x, diffIrr);
    }

    // 9. Distant ambient tint, sky fallback, and heightfield tint (reconstruct rayDir post-SH to save 3 VGPRs).
    float4 postCam8  = asfloat(camBuf.Load4(camBias + 8u));
    float4 postCam24 = asfloat(camBuf.Load4(camBias + 24u));
    float3 postCam40 = asfloat(camBuf.Load3(camBias + 40u));
    float4 postCam68 = asfloat(camBuf.Load4(camBias + 68u));
    float2 postInvWh = asfloat(cbMain_d[1].zw);
    float2 postUv    = saturate(mad(float2(pix & 65535u), postInvWh, 0.5f * postInvWh));
    uint2  postFullP = uint2(postCam68.xy * postUv);
    float2 postNdc   = float2(
        mad(postCam68.z + postCam68.z, (float)postFullP.x + 0.5f, -1.0f),
        mad(-(postCam68.w + postCam68.w), (float)postFullP.y + 0.5f, 1.0f));
    const float3 rayDir      = reconstruct_ray(postNdc, postCam8, postCam24, postCam40);
    const float  foliageMask = select(isFoliage, 1.0f, 0.0f);
    const float3 worldPos    = mad(rayDir, linearZ, -asfloat(cbCam_d[12].xyz));

    float4 cbMain416  = asfloat(cbMain_d[26]);
    float  cbMain464z = asfloat(cbMain_d[29].z); // +464 .z
    float  distFade   = lerp(
        saturate(mad(linearZ, cbMain416.x, cbMain416.y)),
        saturate(mad(linearZ, cbMain416.z, cbMain416.w)),
        cbMain464z);

    float3 ambientTint = asfloat(giBuf.Load3(giBias + 2016u));
    diffIrr = mad(ambientTint, distFade * foliageMask, diffIrr);

    float skyWeight = asfloat(giBuf.Load(giBias + 1860u));
    if (skyWeight > 0.0f)
    {
        float2 cbMain432  = asfloat(cbMain_d[27].xy);
        float  skyExp     = asfloat(giBuf.Load(giBias + 1868u));
        float  skyLodMax  = asfloat(cbTile_d[138].w); // +2208 .w
        float4 skyUVXform = asfloat(cbTile_d[139]);
        float3 envSkyTint = asfloat(envBuf.Load3(envBias + 1276u));

        float hTerm  = exp2(skyExp * log2(saturate(mad(worldPos.z, cbMain432.x, cbMain432.y))));
        float skyLod = skyLodMax * saturate(1.0f - hTerm);
        float2 skyUV = mad(skyUVXform.zw, worldPos.xy, skyUVXform.xy);

        float3 skySample = skyMapTex.SampleLevel(s1, skyUV, skyLod).xyz;

        float4 skyCircle = asfloat(cbTile_d[141]);
        float3 skyAdd    = asfloat(cbTile_d[180].yzw); // +2880 .yzw

        float skyGain  = skyWeight * (distFade * aoFinal);
        float nzBias   = 0.100000001f - N.z;
        float nzWeight = mad(saturate(1.0f - nzBias), hTerm, saturate(nzBias));
        float3 skyContrib = (mad(skySample, skyGain, skyAdd) * envSkyTint) * nzWeight;

        float radialFade = 1.0f;
        if (skyCircle.z != -1.0f)
        {
            float dist2D = length(worldPos.xy - skyCircle.xy);
            float t = saturate(mad(skyCircle.z, dist2D, -skyCircle.w) / (1.0f - skyCircle.w));
            radialFade = mad(t * t, mad(-2.0f, t, 3.0f), 9.99999975e-05f);
        }
        diffIrr = mad(skyContrib, radialFade, diffIrr);
    }

    float  hfMinZ = asfloat(envBuf.Load(envBias + 1744u));
    float3 hfP0   = asfloat(envBuf.Load3(envBias + 1756u)); // maxZ, scaleX, scaleY
    float2 hfBias = asfloat(envBuf.Load2(envBias + 1772u));
    float4 gi1944 = asfloat(giBuf.Load4(giBias + 1944u)); // fogSlope, fogBias, hfFadeRange, hfStrength
    float4 gi1960 = asfloat(giBuf.Load4(giBias + 1960u)); // tintA.rgb, tintB.r
    float4 gi1976 = asfloat(giBuf.Load4(giBias + 1976u)); // tintB.g, tintB.b, unused, hfHeightBias

    float2 hfUV = mad(hfP0.yz, worldPos.xy, hfBias);
    float hfTex0 = hfTexA.SampleLevel(s0, hfUV, 0.0f).x;
    float hfTex1 = hfTexB.SampleLevel(s0, hfUV, 0.0f).x;

    float invHfRange = 1.0f / gi1944.z;
    invHfRange = select(isinf(invHfRange), abs(invHfRange), invHfRange);
    float hfDelta = mad(-(hfP0.x - hfMinZ), hfTex0, worldPos.z - hfMinZ) - gi1976.w;
    float tHeight = saturate(mad(-gi1944.z, hfTex1, hfDelta) * invHfRange);
    float tDist   = max(0.0f, (1.0f - foliageMask) - saturate(mad(linearZ, gi1944.x, gi1944.y)));
    float3 tintC  = lerp(gi1960.xyz, float3(gi1960.w, gi1976.xy), tDist);
    float  tMask  = saturate(hfTex1 * gi1944.w);
    float3 hfTint = lerp(1.0f, tintC, tMask * (1.0f - tHeight));

    float3 diffFinal = (diffIrr * hfTint) * expCur.y;
    if (cbMain_d[2].w != 0u)
    {
        RWTexture2D<float4> outDiffP = uavTab1_480;
        outDiffP[pix] = asfloat(pack_rgb9e5(diffFinal)).xxxx;
    }
    else
    {
        RWTexture2D<float4> outDiffU = uavTab1_448;
        outDiffU[pix] = float4(diffFinal, 0.0f);
    }

    // 10. Store GI roughness/probe-age metadata.
    const uint probeMetaIdx = min(asuint(selectedProbe), BUF_MAX_INDEX);
    uint  ageByte = asuint(probeAgeBuf[probeMetaIdx].y);
    float agePow  = asfloat(cbMain_d[8].x);
    float ageVal  = exp2(agePow * log2(mad(-0.00392156886f, (float)ageByte, 1.0f)));

    uint  metaWord = select(noProbeFound, 128u, 0u) | ((uint)(7.0f * bentDotN) << 4u) | (uint)(15.0f * ageVal);
    RWTexture2D<float4> outMetaTex = uavTab1_352;
    outMetaTex[pix] = float4(asfloat(metaWord), 0.0f, 0.0f, 0.0f);

    // 11. Specular octahedral probe atlas lookups (unified [loop] sharing tangent basis & probe header).
    uint giFlags = asuint(giFlagsTex.Load(int3(pix, 0)).y);
    const bool doSpec1   = (giFlags & 4u) != 0u;
    const bool doSpec2   = ((giFlags >> 3u) & 1u) != 0u;
    const bool isEvenPix = ((pixX | pixY) & 1u) == 0u;

    RWTexture2D<float4> outSpec1Tex = uavTab1_384;
    if (!doSpec1)
    {
        outSpec1Tex[pix] = 0.0f;
    }

    uint3 selProbeRaw = 0u;
    if (doSpec1 | doSpec2 | isEvenPix)
    {
        selProbeRaw = probeBuf.Load3(raw_off(probeBase, asuint(selectedProbe) * 12u));
    }

    if (doSpec1 | doSpec2)
    {
        float3 viewDir      = normalize(rayDir);
        float2 invAtlasSize = asfloat(giBuf.Load2(giBias + 1812u));
        float  mipScale     = asfloat(cbMain_d[16].y); // +256 .y
        float3 pN           = decode_norm8x3(selProbeRaw.z);

        // Shared Frisvad/Duff tangent basis and atlas tile origin for both specular lobes.
        float s        = select(pN.z >= 0.0f, 1.0f, -1.0f);
        float invDenom = 1.0f / (pN.z + s);
        float a        = pN.y * invDenom;
        float b        = pN.x * invDenom;
        float ab       = a * pN.x;
        float3 basisX  = float3(mad(b, s * pN.x, -1.0f), s * ab, s * pN.x);
        float3 basisY  = float3(ab, mad(a, pN.y, -s), pN.y);
        float2 tileXY  = float2((float)((asuint(selectedProbe) << 3u) & 2040u), (float)((asuint(selectedProbe) >> 5u) & 134217720u));

        [loop]
        for (uint sp = 0u; sp < 2u; ++sp)
        {
            if (select(sp == 0u, !doSpec1, !doSpec2))
            {
                continue;
            }

            float3 surfN = N;
            float  rSq;
            if (sp == 0u)
            {
                float4 specNR = gbufSpecNormTex.Load(int3(pix, 0));
                surfN = decode_oct24(specNR.xyz);
                rSq   = max(0.00100000005f, specNR.w * specNR.w);
            }
            else
            {
                float roughW   = gbufNormRoughTex.Load(int3(pix, 0)).w;
                float roughLin = (float)(((uint)(255.0f * roughW)) & 127u) * 0.00787401572f;
                rSq            = max(0.00100000005f, roughLin * roughLin);
            }

            float3 R  = mad(surfN, -2.0f * dot(viewDir, surfN), viewDir);
            float  lx = dot(R, basisX);
            float  ly = dot(R, basisY);
            float  lz = dot(R, pN);

            float ax = abs(lx);
            float ay = abs(ly);
            float t  = min(ax, ay) / (max(ax, ay) + 5.42101086e-20f);
            float poly = mad(t, -0.0251390971f, 0.0419038832f);
            poly = mad(poly, t, 0.08817707f);
            poly = mad(poly, t, -0.247333735f);
            poly = mad(poly, t, 0.00615720171f);
            poly = mad(poly, t, 0.636226535f);
            float phi = select(ax < ay, mad(-poly, t, 0.999995947f), mad(poly, t, 4.06758545e-06f));

            float r  = sqrt(1.0f - abs(lz));
            float v  = r * phi;
            float u  = mad(r, -phi, r);
            float eu = asfloat(asuint(select(lz < 0.0f, 1.0f - v, u)) ^ (asuint(lx) & 0x80000000u));
            float ev = asfloat(asuint(select(lz < 0.0f, 1.0f - u, v)) ^ (asuint(ly) & 0x80000000u));
            float2 octUV = mad(float2(eu + ev, eu - ev), 0.5f, 0.5f);

            float mipF    = min(2.0f, log2(mad(8.0f, max(0.0f, mad(mipScale, rSq, -0.125f)), 1.0f)));
            uint  mip0u   = min(3u, (uint)floor(mipF));
            float mip0    = (float)mip0u;
            float mipFrac = frac(mipF);

            float  res0    = (float)(8u >> mip0u);
            float2 uv0     = mad(clamp(octUV * res0, 0.5f, res0 - 0.5f), (float)(1u << mip0u), tileXY) * invAtlasSize;
            float3 specRGB = probeAtlasTex.SampleLevel(s0, uv0, mip0).xyz;

            if (mipFrac > 0.0f)
            {
                uint   mip1u = min(3u, mip0u + 1u);
                float  res1  = (float)(8u >> mip1u);
                float2 uv1   = mad(clamp(octUV * res1, 0.5f, res1 - 0.5f), (float)(1u << mip1u), tileXY) * invAtlasSize;
                float3 s1rgb = probeAtlasTex.SampleLevel(s0, uv1, (float)mip1u).xyz;
                specRGB = lerp(specRGB, s1rgb, mipFrac);
            }
            if (sp == 0u)
            {
                float x   = min(10.0f, 0.0199999996f * linearZ);
                float e2  = exp2(-2.88539004f * x);
                float th  = saturate((1.0f - e2) / (1.0f + e2));
                float2 specAo = isSub3
                    ? asfloat(cbMain_d[15].xy)
                    : asfloat(cbMain_d[14].zw);
                float aoExp   = max(specAo.x, specAo.y * (th * th));
                float aoScale = exp2(log2(saturate(bentDotN)) * aoExp);
                outSpec1Tex[pix] = float4(specRGB * aoScale, 0.0f);
            }
            else
            {
                RWTexture2D<float4> outSpec2Tex = uavTab1_416;
                outSpec2Tex[pix] = float4(specRGB, 0.0f);
            }
        }
    }

    // 12. Half-resolution 6-5-5 probe depth-offset output (even pixels only).
    if (isEvenPix)
    {
        float2 pNdc = float2(
            mad(postCam68.z + postCam68.z, (float)(selProbeRaw.x & 8191u) + 0.5f, -1.0f),
            mad(-(postCam68.w + postCam68.w), (float)((selProbeRaw.x >> 13u) & 8191u) + 0.5f, 1.0f));
        float pRayZ = mad(postCam40.x, pNdc.x, mad(postCam40.y, pNdc.y, postCam40.z));
        float dz    = mad(-pRayZ, asfloat(selProbeRaw.y), rayDir.z * linearZ);

        float invRange = asfloat(cbTile_d[172].w); // +2752 .w
        uint p16 = asuint(probeColorBuf[probeMetaIdx].x);

        float c0 = saturate((float)(p16 & 63u) * 0.0158730168f);
        float c1 = saturate((float)((p16 >> 6u) & 31u) * 0.0322580636f);
        float c2 = saturate((float)((p16 >> 11u) & 31u) * 0.0322580636f);
        c0 = saturate(mad(invRange, c0, dz) / invRange);

        uint packed16 = (uint)(63.0f * c0) | ((uint)(31.0f * c1) << 6u) | ((uint)(31.0f * c2) << 11u);
        RWTexture2D<float4> outHalfTex = uavTab1_512;
        outHalfTex[pix >> 1u] = asfloat(packed16).xxxx;
    }
}
