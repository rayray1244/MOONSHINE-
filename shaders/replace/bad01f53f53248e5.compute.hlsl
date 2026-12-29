// bad01f53f53248e5, compute: CS_MaterialTilesInitial_62659891
// Classifies each 16x16 pixel tile (64 threads x 2x2 quad) for material bitmask, wetness/water flags,
// conditional GBuffer/mask overwrite, indirect tile list compaction, and 4x4 subtile depth-bin masks.
//
// Interface (100% promoted; 10 contiguous .tsrvs bundled into 1-DW promoted_bundle):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS, 6 DW; compute, no USER_ZERO)
//   - b128..b133, space1: 6 promoted root CBVs (.cbvs, 12 DW)
//   - t128..t131, space1: 4 promoted root raw SRVs (.srvs, 8 DW): env, cam, mat, sun
//   - t0..t9,     space2: 10 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - u0..u7,     space2: 8 descriptor-table UAVs (.tuavs, 8 DW; u0 raw shift in bits [31:30] of ud[0].x)
//   - s0,         space0: 1 static point-clamp sampler (0 DW)
//   - Total root signature: 35 DW (saves 10 DW vs original 45 DW).
//
// Key 100% lossless optimizations vs translated GFX10->DXIL (3,146 lines IR, 34 barriers, 135-dw LDS):
//   1. Native [WaveSize(32)] [numthreads(64, 1, 1)] with 4x4-subtile-contiguous lane mapping:
//      Wave 0 lanes 0..15 = subtile (0,0), 16..31 = subtile (0,1);
//      Wave 1 lanes 0..15 = subtile (1,0), 16..31 = subtile (1,1).
//      - 4x4 subtile OR/UMIN/UMAX (u3, u5, u6) run via 4 intra-wave butterfly WaveReadLaneAt shuffles
//        with ZERO LDS and ZERO barriers (replaces 192 LDS atomics + 7 barriers).
//      - 8x8 tile OR/SUM (u4, u7, u0, u2) run via WaveActiveBitOr/WaveActiveSum + 8-dw groupshared
//        cross-wave combine with ONE single GroupMemoryBarrierWithGroupSync (34 barriers -> 1 barrier,
//        135-dw LDS -> 8-dw LDS, 448+ LDS atomics -> 0 LDS atomics!).
//   2. Replaces 4x duplicated 27-branch matId switches with a single 32-entry MAT_FLAGS LUT.
//   3. Eliminates the provably unsatisfiable ((matFlags & 4096) == 0 && (matFlags & 135168) == 135168)
//      dead cb128 lookup block in all 4 pixels, and defers scaledLinZ + envDepth + cb128 + tex9 loads
//      to the rare (!envRain && (matFlags & 4096) != 0) materials (matId 8, 17, 26, 27).
//   4. Hoists all dispatch-uniform loads (cam, env, mat wetRcp, envRain, sun/env flag) once per thread
//      instead of reloading 4-10x, halves tex1 water-mask loads (4 -> 2, shared per column), and
//      replaces 36-instruction software u32 division with native integer division.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[1];
};

cbuffer Cb128 : register(b128, space1)
{
    uint4 cb128[4096];
};

cbuffer Cb129 : register(b129, space1)
{
    uint4 cb129[6];
};

cbuffer Cb130 : register(b130, space1)
{
    uint4 cb130[158];
};

cbuffer Cb131 : register(b131, space1)
{
    uint4 cb131[14];
};

cbuffer Cb132 : register(b132, space1)
{
    uint4 cb132[9];
};

cbuffer Cb133 : register(b133, space1)
{
    uint4 cb133[18];
};

ByteAddressBuffer bufEnv : register(t128, space1); // (0, 24) 1652 B, shift [1:0]
ByteAddressBuffer bufCam : register(t129, space1); // (1,  1)   84 B, shift [3:2]
ByteAddressBuffer bufMat : register(t130, space1); // (0, 22)  508 B, shift [5:4]
ByteAddressBuffer bufSun : register(t131, space1); // (1,  0)  316 B, shift [7:6]

Buffer<float4>    buf0 : register(t0, space2); // (0,  12) depth-bin LUT + [1024] fp16 maxDepth
Texture2D<uint4>  tex1 : register(t1, space2); // (0,  61) water row-bitmask
Buffer<float4>    buf2 : register(t2, space2); // (0,   4) tile mask buffer
Texture2D<uint4>  tex3 : register(t3, space2); // (0,  52) tile skip mask
Texture2D<float4> tex4 : register(t4, space2); // (0,  73) GBuffer matId (.a)
Texture2D<float4> tex5 : register(t5, space2); // (0,  94) GBuffer spec/profile (.a)
Texture2D<float4> tex6 : register(t6, space2); // (0,  96) coarse depth (.g)
Texture2D<float4> tex7 : register(t7, space2); // (0, 109) GBuffer wetness (.a)
Texture2D<float4> tex8 : register(t8, space2); // (0, 124) depth (.r)
Texture2D<uint4>  tex9 : register(t9, space2); // (1,   2) coarse mask

RWByteAddressBuffer uav0 : register(u0, space2); // (1,  3) raw atomic counter, shift [31:30]
RWTexture2D<float4> uav1 : register(u1, space2); // (1,  5) per-pixel material/wetness override
RWBuffer<float4>    uav2 : register(u2, space2); // (1,  4) compacted 16x16 tile coords
RWTexture2D<float4> uav3 : register(u3, space2); // (1,  6) 4x4 subtile depth-slice bitmask
RWTexture2D<float4> uav4 : register(u4, space2); // (1,  7) 8x8 tile material bitmask
RWTexture2D<float4> uav5 : register(u5, space2); // (1,  8) 4x4 subtile min depth bin
RWTexture2D<float4> uav6 : register(u6, space2); // (1,  9) 4x4 subtile max depth bin
RWTexture2D<float4> uav7 : register(u7, space2); // (1, 10) 8x8 tile wet/water/rain flags

SamplerState s0 : register(s0, space0); // static point-clamp

static const uint MAT_FLAGS[32] = {
    0u,      //  0
    1u,      //  1
    4u,      //  2
    2u,      //  3
    64u,     //  4
    16u,     //  5
    128u,    //  6
    8u,      //  7
    4096u,   //  8
    512u,    //  9
    16384u,  // 10
    32768u,  // 11
    98304u,  // 12
    5u,      // 13
    32769u,  // 14
    98305u,  // 15
    3u,      // 16
    4097u,   // 17
    12u,     // 18
    44u,     // 19
    10u,     // 20
    1058u,   // 21
    1570u,   // 22
    576u,    // 23
    32832u,  // 24
    33280u,  // 25
    135168u, // 26
    135184u, // 27
    262144u, // 28
    8224u,   // 29
    0u,      // 30
    0u       // 31
};

static const float K_SUN_EPS     = asfloat(0x38d1b717u); // 1e-4f
static const float K_WET_BASE    = asfloat(0x3f010101u); // 128.0f / 255.0f
static const float K_ENV_MAX     = asfloat(0x3f7fbe77u); // 0.999f
static const float K_ENV_MIN     = asfloat(0x3a83126fu); // 0.001f
static const float K_WET_THRESH  = asfloat(0x3e99999au); // 0.3f
static const float K_RCP_65535   = asfloat(0x37800080u); // 1.0f / 65535.0f

groupshared uint sWave[2][4];

void process_pixel(
    uint pixX,
    uint pixY,
    float depthAbs,
    float gMatA,
    float gWetA,
    float gSpecA,
    uint waterWord,
    float wetRcp,
    bool envRain,
    float envDepthMin,
    float envDepthMax,
    float vpH,
    float cb129_5y,
    float camNear,
    float camDiff,
    float camNearFar,
    bool cond212,
    uint coarseX,
    uint coarseY,
    inout uint matMask,
    inout uint wetCount,
    inout uint waterCount,
    inout uint specialFlag)
{
    uint matId    = uint(255.0f * gMatA) & 31u;
    uint matFlags = MAT_FLAGS[matId];

    float oneMinusWet = 1.0f - gWetA;
    float wet = saturate(oneMinusWet == 0.0f ? 0.0f : (wetRcp * oneMinusWet));

    bool isWater = (waterWord & (1u << (pixY & 15u))) != 0u;

    uint baseCode;
    if (isWater)
    {
        waterCount += 1u;
        baseCode = 60u;
    }
    else if (((matFlags & 1024u) != 0u) || (wet > 0.0f))
    {
        wetCount += 1u;
        baseCode = 30u;
    }
    else
    {
        baseCode = envRain ? 90u : 0u;
    }

    bool shouldWriteU1 = envRain;
    if (!shouldWriteU1 && ((matFlags & 4096u) != 0u))
    {
        float denomZ = mad(camDiff, depthAbs, camNear);
        float t1     = vpH * denomZ;
        float t2     = (cb129_5y == 0.0f || t1 == 0.0f) ? 0.0f : (cb129_5y * t1);
        float rcpT2  = 1.0f / t2;
        float scaledLinZ = (camNearFar == 0.0f || rcpT2 == 0.0f) ? 0.0f : (camNearFar * rcpT2);

        bool inDepthRange = (envDepthMin <= scaledLinZ) && (scaledLinZ <= envDepthMax);
        if (!inDepthRange)
        {
            shouldWriteU1 = true;
        }
        else if ((matFlags & 135168u) == 135168u)
        {
            if (isWater)
            {
                shouldWriteU1 = true;
            }
            else
            {
                bool cbMatch = false;
                if (wet > K_WET_THRESH)
                {
                    uint rawIdx = uint(255.0f * gSpecA);
                    uint idx    = ((matFlags & 16u) == 0u) ? rawIdx : (rawIdx & 15u);
                    cbMatch     = (cb128[3u * idx + 2u].y == 1u);
                }
                if (cbMatch)
                {
                    shouldWriteU1 = true;
                }
                else if (cond212)
                {
                    uint tex9Val = tex9.Load(int3(coarseX, coarseY, 0)).x;
                    shouldWriteU1 = (tex9Val == 0u);
                }
            }
        }
    }

    uint overrideId = ((matFlags & 16u) != 0u) ? 5u : 0u;
    uint finalMatId = shouldWriteU1 ? overrideId : matId;

    if (shouldWriteU1)
    {
        float v = float(baseCode + overrideId) * K_RCP_65535;
        uav1[uint2(pixX, pixY)] = float4(v, v, v, v);
    }

    matMask |= (1u << (finalMatId & 31u));

    if ((finalMatId != 0u) && ((matFlags & 262168u) != 0u) && ((matFlags & 9216u) == 0u))
    {
        specialFlag = 1u;
    }
}

[WaveSize(32)]
[numthreads(64, 1, 1)]
void main(uint3 groupId : SV_GroupID, uint tid : SV_GroupIndex)
{
    uint lane = WaveGetLaneIndex();

    // 4x4-subtile-contiguous thread mapping within 8x8 thread group:
    //   wave 0 (tid  0..31): lx = 0..3, ly = 0..7 (lanes 0..15 = subtile 0, lanes 16..31 = subtile 1)
    //   wave 1 (tid 32..63): lx = 4..7, ly = 0..7 (lanes 0..15 = subtile 2, lanes 16..31 = subtile 3)
    //   tid == 0 -> (lx, ly) == (0, 0); (lane & 15) == 0 -> (lx & 3 == 0 && ly & 3 == 0).
    uint lx = ((tid >> 5u) << 2u) | (tid & 3u);
    uint ly = (tid >> 2u) & 7u;

    uint gx = groupId.x;
    uint gy = groupId.y;
    uint px = (gx << 3u) + lx;
    uint py = (gy << 3u) + ly;
    uint px2 = px << 1u;
    uint py2 = py << 1u;

    uint shiftWord = ud[0].x;
    uint shEnv = (shiftWord & 3u) << 2u;
    uint shCam = shiftWord & 12u;
    uint shMat = (shiftWord >> 2u) & 12u;
    uint shSun = (shiftWord >> 4u) & 12u;
    uint shU0  = (shiftWord >> 28u) & 12u;

    float4 vp = asfloat(bufCam.Load4(68u + shCam));
    float  vpW = vp.x;
    float  vpH = vp.y;
    float2 rcpVp = vp.zw;

    uint2 env1300        = bufEnv.Load2(1300u + shEnv);
    uint  numDepthSlices = env1300.x;
    uint  tileDivisor    = env1300.y;
    float env1624        = asfloat(bufEnv.Load(1624u + shEnv));

    uint coarseX = px2 / tileDivisor;
    uint coarseY = py2 / tileDivisor;

    // Sun/environment condition (dispatch-uniform)
    bool cond212;
    if (env1624 == 1.0f)
    {
        cond212 = true;
    }
    else if (int(asfloat(cb132[8].w)) == 0)
    {
        cond212 = true;
    }
    else
    {
        float4 sun = asfloat(bufSun.Load4(300u + shSun));
        float mSun = max(sun.w, max(max(sun.x, sun.y), sun.z));
        cond212 = (K_SUN_EPS > mSun);
    }

    uint tilesX = (uint(vpW) + 15u) >> 4u;
    uint tilesY = (uint(vpH) + 15u) >> 4u;

    if (!cond212 && ((cb133[17].z & 1u) != 0u))
    {
        uint idx2 = min(((tilesY * tilesX) << 1u) + tilesX * gy + gx, 134217727u);
        uint b2   = asuint(buf2.Load(int(idx2)).x);
        if ((b2 & 1u) == 0u)
        {
            cond212 = true;
        }
    }

    // Gather 2x2 pixel quad from GBuffer + depth
    float2 uv = float2((float(px) + 0.5f) * (rcpVp.x + rcpVp.x),
                       (float(py) + 0.5f) * (rcpVp.y + rcpVp.y));

    float4 depthAbs = asfloat(asuint(tex8.GatherRed(s0, uv)) & 0x7fffffffu);
    float4 gMatA    = tex4.GatherAlpha(s0, uv);
    float4 gWetA    = tex7.GatherAlpha(s0, uv);
    float4 gSpecA   = tex5.GatherAlpha(s0, uv);

    // Optional per-tile skip mask (group-uniform)
    bool tileSkip = false;
    if (cb130[157].z != 0u)
    {
        tileSkip = (tex3.Load(int3(gx, gy, 0)).x != 0u);
    }

    // Hoisted uniform camera + environment + wetness parameters
    float2 cam52      = asfloat(bufCam.Load2(52u + shCam));
    float  camNear    = cam52.x;
    float  camFar     = cam52.y;
    float  camDiff    = camFar - camNear;
    float  camNearFar = (camNear == 0.0f || camFar == 0.0f) ? 0.0f : (camFar * camNear);

    float env1608 = asfloat(bufEnv.Load(1608u + shEnv));
    bool  envRain = (K_ENV_MAX > env1608);
    if (!envRain)
    {
        float env1612 = asfloat(bufEnv.Load(1612u + shEnv));
        envRain = (K_ENV_MIN < env1612);
    }

    float envDepthMin = 0.0f;
    float envDepthMax = 0.0f;
    if (!envRain)
    {
        uint3 e1640 = bufEnv.Load3(1640u + shEnv);
        envDepthMin = asfloat(e1640.x);
        envDepthMax = asfloat(e1640.z);
    }

    uint  mat504  = bufMat.Load(504u + shMat);
    float wetRcp  = 1.0f / (K_WET_BASE - f16tof32(mat504 >> 16u));
    if (isinf(wetRcp))
    {
        wetRcp = asfloat(asuint(wetRcp) & 0x7fffffffu);
    }

    uint2 waterDims = bufEnv.Load2(900u + shEnv);
    uint  waterMaxX = waterDims.x - 1u;
    uint  waterY    = min(waterDims.y - 1u, gy);
    float cb129_5y  = asfloat(cb129[5].y);

    // Phase 1-3: Process all 4 pixels in 2x2 quad (gather order: .x=(0,1), .y=(1,1), .z=(1,0), .w=(0,0))
    uint matMask     = 0u;
    uint wetCount    = 0u;
    uint waterCount  = 0u;
    uint specialFlag = 0u;

    if (!tileSkip)
    {
        bool act0 = (depthAbs.x > 0.0f);
        bool act1 = (depthAbs.y > 0.0f);
        bool act2 = (depthAbs.z > 0.0f);
        bool act3 = (depthAbs.w > 0.0f);

        // Water bitmask is indexed by (pixX, pixY >> 4) -> pixels 0 & 3 share col0, pixels 1 & 2 share col1
        uint waterCol0 = (act0 || act3) ? tex1.Load(int3(min(waterMaxX, px2),      waterY, 0)).x : 0u;
        uint waterCol1 = (act1 || act2) ? tex1.Load(int3(min(waterMaxX, px2 | 1u), waterY, 0)).x : 0u;

        if (act0)
        {
            process_pixel(px2, py2 | 1u, depthAbs.x, gMatA.x, gWetA.x, gSpecA.x,
                          waterCol0, wetRcp, envRain, envDepthMin, envDepthMax,
                          vpH, cb129_5y, camNear, camDiff, camNearFar, cond212,
                          coarseX, coarseY, matMask, wetCount, waterCount, specialFlag);
        }
        if (act1)
        {
            process_pixel(px2 | 1u, py2 | 1u, depthAbs.y, gMatA.y, gWetA.y, gSpecA.y,
                          waterCol1, wetRcp, envRain, envDepthMin, envDepthMax,
                          vpH, cb129_5y, camNear, camDiff, camNearFar, cond212,
                          coarseX, coarseY, matMask, wetCount, waterCount, specialFlag);
        }
        if (act2)
        {
            process_pixel(px2 | 1u, py2, depthAbs.z, gMatA.z, gWetA.z, gSpecA.z,
                          waterCol1, wetRcp, envRain, envDepthMin, envDepthMax,
                          vpH, cb129_5y, camNear, camDiff, camNearFar, cond212,
                          coarseX, coarseY, matMask, wetCount, waterCount, specialFlag);
        }
        if (act3)
        {
            process_pixel(px2, py2, depthAbs.w, gMatA.w, gWetA.w, gSpecA.w,
                          waterCol0, wetRcp, envRain, envDepthMin, envDepthMax,
                          vpH, cb129_5y, camNear, camDiff, camNearFar, cond212,
                          coarseX, coarseY, matMask, wetCount, waterCount, specialFlag);
        }
    }

    // 8x8 tile reduction across 2 Wave32 waves (1 barrier total, 8-dw LDS, 0 LDS atomics)
    uint wMat     = WaveActiveBitOr(matMask);
    uint wWet     = WaveActiveSum(wetCount);
    uint wWater   = WaveActiveSum(waterCount);
    uint wSpecial = WaveActiveBitOr(specialFlag);

    if (WaveIsFirstLane())
    {
        uint w = tid >> 5u;
        sWave[w][0] = wMat;
        sWave[w][1] = wWet;
        sWave[w][2] = wWater;
        sWave[w][3] = wSpecial;
    }
    GroupMemoryBarrierWithGroupSync();

    if (tid == 0u)
    {
        uint tileMatMask    = sWave[0][0] | sWave[1][0];
        uint tileWetCount   = sWave[0][1] + sWave[1][1];
        uint tileWaterCount = sWave[0][2] + sWave[1][2];
        uint tileSpecial    = sWave[0][3] | sWave[1][3];

        uav4[uint2(gx, gy)] = asfloat(uint4(tileMatMask, tileMatMask, tileMatMask, tileMatMask));

        uint flags7 = ((256u - tileWaterCount) == tileWetCount) ? 0u : (envRain ? 8u : 1u);
        if (tileWetCount != 0u)
        {
            flags7 |= 2u;
        }
        if (tileWaterCount != 0u)
        {
            flags7 |= 4u;
        }
        uav7[uint2(gx, gy)] = asfloat(uint4(flags7, flags7, flags7, flags7));

        bool compact4 = (cb131[13].w != 0u);
        uint atomicOld;
        uav0.InterlockedAdd((tileSpecial << 5u) + shU0, compact4 ? 4u : 8u, atomicOld);

        uint outIdx = min((tilesX * tileSpecial) * tilesY + (atomicOld >> (compact4 ? 2u : 3u)), 134217727u);
        uint packedCoord = (py << 17u) | px2;
        uav2[outIdx] = asfloat(uint4(packedCoord, packedCoord, packedCoord, packedCoord));
    }

    // Phase 4: 4x4 subtile depth-bin mask (u3), min bin (u5), max bin (u6)
    float4 linZ = (camNearFar == 0.0f)
        ? float4(0.0f, 0.0f, 0.0f, 0.0f)
        : (camNearFar * (1.0f / mad(camDiff, depthAbs, camNear)));

    float maxDepth    = f16tof32(asuint(buf0.Load(1024).x));
    float rcpMaxDepth = 1.0f / maxDepth;

    float tex6Y        = tex6.Load(int3(coarseX, coarseY, 0)).y;
    float clampedDepth = max(min(tex6Y, camNear), min(max(tex6Y, camNear), maxDepth));
    float rcpClamped   = 1.0f / clampedDepth;

    float fSlices  = float(numDepthSlices);
    uint  maxSlice = numDepthSlices - 1u;

    uint localMask = 0u;
    uint localMin  = 65535u;
    uint localMax  = 0u;

    float zArr[4] = { linZ.x, linZ.y, linZ.z, linZ.w };
    [unroll]
    for (uint k = 0u; k < 4u; ++k)
    {
        float z = zArr[k];
        float uLut = saturate(z == 0.0f ? 0.0f : (z * rcpMaxDepth));
        uint  lutIdx = min(1023u, uint(1024.0f * uLut));
        uint2 lutVal = asuint(buf0.Load(int(lutIdx)).xy);

        localMin = min(localMin, lutVal.x);
        localMax = max(localMax, lutVal.y);

        float uSlice = saturate(z == 0.0f ? 0.0f : (z * rcpClamped));
        uint  slice  = min(maxSlice, uint(fSlices * uSlice));
        if (z <= maxDepth)
        {
            localMask |= (1u << (slice & 31u));
        }
    }

    // Intra-wave 4x4 subtile reduction across 16 contiguous lanes (0..15 or 16..31): ZERO LDS, ZERO barriers
    localMask |= WaveReadLaneAt(localMask, lane ^ 1u);
    localMask |= WaveReadLaneAt(localMask, lane ^ 2u);
    localMask |= WaveReadLaneAt(localMask, lane ^ 4u);
    localMask |= WaveReadLaneAt(localMask, lane ^ 8u);

    localMin = min(localMin, WaveReadLaneAt(localMin, lane ^ 1u));
    localMin = min(localMin, WaveReadLaneAt(localMin, lane ^ 2u));
    localMin = min(localMin, WaveReadLaneAt(localMin, lane ^ 4u));
    localMin = min(localMin, WaveReadLaneAt(localMin, lane ^ 8u));

    localMax = max(localMax, WaveReadLaneAt(localMax, lane ^ 1u));
    localMax = max(localMax, WaveReadLaneAt(localMax, lane ^ 2u));
    localMax = max(localMax, WaveReadLaneAt(localMax, lane ^ 4u));
    localMax = max(localMax, WaveReadLaneAt(localMax, lane ^ 8u));

    if ((lane & 15u) == 0u)
    {
        uint2 subCoord = uint2(px >> 2u, py >> 2u);
        uav3[subCoord] = asfloat(uint4(localMask, localMask, localMask, localMask));
        uav5[subCoord] = asfloat(uint4(localMin,  localMin,  localMin,  localMin));
        uav6[subCoord] = asfloat(uint4(localMax,  localMax,  localMax,  localMax));
    }
}
