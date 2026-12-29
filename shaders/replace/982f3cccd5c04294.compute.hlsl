// 982f3cccd5c04294, compute: CS_ReconstructRaymarchClassifiedNoAlpha_2d384eab
// (Volumetric raymarch transmittance/inscatter spatial-temporal reconstruction + high-altitude cirrus + far ocean horizon).
//
// 100% bit-exact lossless native [WaveSize(32)] [numthreads(8, 8, 1)] promoted HLSL replacement.
//
// Interface (34 root DWORDs total vs 42 DW translated; ZERO t252/t245/t253/ResourceDescriptorHeap):
// - b0, space0: UserData (8 dwords): ud[1].z (dword 6) = USER_PROMOTED_SRV_SHIFTS, ud[1].w (dword 7) = USER_GROUP_BASE
// - b128..b132, space1: 5 promoted root CBVs (.cbvs: 0/101, 1/26, 1/27, 0/99, 0/103)
// - t128..t134, space1: 7 promoted root raw SRVs (.srvs, shift 6: 1/2, 0/6, 0/8, 0/9, 0/11, 1/0, 0/13)
// - t0..t20, space2: contiguous 21-entry 1-DW descriptor-table SRV bundle (.tsrvs)
// - u0..u8, space2: contiguous 9-entry 1-DW descriptor-table UAV bundle (.tuavs; all 9 UAVs promoted)
// - s0..s3, space0: 4 immediate static samplers
//
// Key lossless optimizations vs translated DXIL:
// - Promotes all 9 UAVs (resolving the RGB9E5/RGBA zero-clear UAV branch statically) to drop t252/t245/t253
//   and ResourceDescriptorHeap completely, shrinking UserData from 12 DW to 8 DW (34 DW total root sig).
// - Preloads tMotionVec (t1) into bank-conflict-free row-major SoA LDS alongside t3/t4/t5 (2,816 B total LDS),
//   slashing tMotionVec texture fetches 17x-25x (1,088-1,600 -> 64 loads/group) so the 25-tap spatial loop has
//   ZERO texture instructions, unified into a single compact loop (break at i==16 when stopAt17 || bilatW > 0).
// - Eliminates the console shader's single-iteration preload loop, 3x duplicated 8-store blocks, column-major
//   AoS *16 transpose math (and 4-way/8-way LDS bank conflicts), and pre-converts gsSubpix once during preload.
// - Eliminates ALL 64-bit integer emulation (Ibfe/zext/shl i64) and replaces quad subpixel @code lookups with
//   2-op Gray-code bit ops.
// - Runs the bilinear history sample-count gate (Tap 6) BEFORE the 5-tap Catmull-Rom gather (35 gathers),
//   skipping all 35 Catmull-Rom gathers on disoccluded pixels (histSamples == 0) and cutting live VGPRs in Stage 4.
// - Defers camera view-ray construction (t128 Load4x3 + rsqrt) out of the prolog into the far/transmissive path,
//   freeing 6 live VGPRs across Stages 1-4 and skipping ray math for opaque/near pixels.
// - Hoists wave-uniform values via WaveReadLaneFirst, computes both sky phase layers before Layer A to kill
//   lutSunAbs/lutMoonAbs/vInv early, and uniformly gates optional sky phase LUT fetches (p0.z > 0 || p1.z > 0).

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer CbMain : register(b128, space1)
{
    uint4 cb128[186];
};

cbuffer CbWaterExtMat : register(b129, space1)
{
    uint4 cb129[36];
};

cbuffer CbCamWorld : register(b130, space1)
{
    uint4 cb130[13];
};

cbuffer CbSunMoon : register(b131, space1)
{
    uint4 cb131[11];
};

cbuffer CbWaterMaps : register(b132, space1)
{
    uint4 cb132[2];
};

ByteAddressBuffer tCam     : register(t128, space1); // slot 1, entry 2  (view ray basis + farThresh)
ByteAddressBuffer tExp     : register(t129, space1); // slot 0, entry 6  (expMul, invExpMul, envExpScale)
ByteAddressBuffer tAtmoA   : register(t130, space1); // slot 0, entry 8  (SH dir, water params, wind, SH UV)
ByteAddressBuffer tAtmoB   : register(t131, space1); // slot 0, entry 9  (sun/moon colors & scales, frameIdx)
ByteAddressBuffer tAmb     : register(t132, space1); // slot 0, entry 11 (ambient RGB, water sun scale)
ByteAddressBuffer tWaterLt : register(t133, space1); // slot 1, entry 0  (water sun dir & color)
ByteAddressBuffer tPrevExp : register(t134, space1); // slot 0, entry 13 (prev-to-cur exposure ratio)

Texture2D<float4>      tPrevTrans       : register(t0,  space2); // slot 1, entry 11
Texture2D<float4>      tMotionVec       : register(t1,  space2); // slot 1, entry 9
Texture2D<float4>      tPrevInscatter   : register(t2,  space2); // slot 1, entry 7
Texture2D<float4>      tHalfSubpix      : register(t3,  space2); // slot 1, entry 10
Texture2D<float4>      tHalfTrans       : register(t4,  space2); // slot 1, entry 3
Texture2D<float4>      tHalfInscatter   : register(t5,  space2); // slot 1, entry 12
Texture2DArray<float4> tWaterSH         : register(t6,  space2); // slot 0, entry 36
Texture2D<float4>      tSkyPhaseLUT     : register(t7,  space2); // slot 0, entry 34
Texture2D<float4>      tPrevDepth       : register(t8,  space2); // slot 1, entry 13
Texture2D<float4>      tHighCloudMap    : register(t9,  space2); // slot 0, entry 44
Texture2DArray<float4> tBlueNoise       : register(t10, space2); // slot 0, entry 75
Texture1D<float4>      tAtmoTransLUT    : register(t11, space2); // slot 0, entry 89
Texture2D<float4>      tWaterColorFar   : register(t12, space2); // slot 0, entry 21
Texture2D<float4>      tWaterSpecFar    : register(t13, space2); // slot 0, entry 27
Texture2D<float4>      tEnvHemisphere   : register(t14, space2); // slot 0, entry 39
Texture2D<float4>      tEnvFresnelLUT   : register(t15, space2); // slot 0, entry 51
Texture2D<float4>      tWaterSpecNear   : register(t16, space2); // slot 0, entry 63
Texture2D<float4>      tWaterExtinction : register(t17, space2); // slot 0, entry 64
Texture2D<float4>      tWaterColorNear  : register(t18, space2); // slot 0, entry 93
Buffer<float4>         tTileList        : register(t19, space2); // slot 1, entry 1
Texture2D<float4>      tFullDepth       : register(t20, space2); // slot 1, entry 15

RWTexture2D<float4> uOutTransBase           : register(u0, space2); // slot 1, entry 17
RWTexture2D<float4> uOutFinalInscatterRgba  : register(u1, space2); // slot 1, entry 19
RWTexture2D<float4> uOutOne                 : register(u2, space2); // slot 1, entry 20
RWTexture2D<float4> uOutFinalInscatter9e5   : register(u3, space2); // slot 1, entry 22
RWTexture2D<float4> uOutBaseInscatterRgba   : register(u4, space2); // slot 1, entry 23
RWTexture2D<float4> uOutBaseInscatter9e5    : register(u5, space2); // slot 1, entry 24
RWTexture2D<float4> uOutTransFinal          : register(u6, space2); // slot 1, entry 25
RWTexture2D<float4> uOutZero9e5             : register(u7, space2); // slot 1, entry 18
RWTexture2D<float4> uOutZeroRgba            : register(u8, space2); // slot 1, entry 21

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);

// Bank-conflict-free row-major SoA LDS for the 8x8 half-res tile neighborhood (2,816 B total).
// Caching tMotionVec (t1) alongside t3/t4/t5 eliminates 17x-25x TEX fetches inside the spatial loop.
groupshared float gsInscR[64];
groupshared float gsInscG[64];
groupshared float gsInscB[64];
groupshared float gsTransR[64];
groupshared float gsTransG[64];
groupshared float gsTransB[64];
groupshared float gsDepth[64];
groupshared uint  gsSubpix[64];
groupshared float gsMvX[64];
groupshared float gsMvY[64];
groupshared float gsMvW[64];

// Exact 5x5 spatial tap ordering for frameParity 0 ([0..24]) and frameParity 1 ([25..49]).
// First 17 taps run unconditionally; remaining 8 outer taps run only if no valid bilateral tap was found.
static const int2 SPATIAL_TAPS[50] = {
    // Parity 0: 17 inner/checkerboard taps
    int2(-1, -2), int2( 1, -2), int2(-2, -1), int2(-1, -1), int2( 0, -1),
    int2( 1, -1), int2( 2, -1), int2(-1,  0), int2( 0,  0), int2( 1,  0),
    int2(-2,  1), int2(-1,  1), int2( 0,  1), int2( 1,  1), int2( 2,  1),
    int2(-1,  2), int2( 1,  2),
    // Parity 0: 8 outer taps
    int2(-2, -2), int2( 0, -2), int2( 2, -2), int2(-2,  0), int2( 2,  0),
    int2(-2,  2), int2( 0,  2), int2( 2,  2),
    // Parity 1: 17 inner/checkerboard taps
    int2(-2, -2), int2( 0, -2), int2( 2, -2), int2(-1, -1), int2( 0, -1),
    int2( 1, -1), int2(-2,  0), int2(-1,  0), int2( 0,  0), int2( 1,  0),
    int2( 2,  0), int2(-1,  1), int2( 0,  1), int2( 1,  1), int2(-2,  2),
    int2( 0,  2), int2( 2,  2),
    // Parity 1: 8 outer taps
    int2(-1, -2), int2( 1, -2), int2(-2, -1), int2( 2, -1), int2(-2,  1),
    int2( 2,  1), int2(-1,  2), int2( 1,  2)
};

float mul_legacy(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float2 mul_legacy2(float2 a, float2 b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float3 mul_legacy3(float3 a, float3 b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float4 mul_legacy4(float4 a, float4 b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

// Gray-code quad subpixel offset matching @code[2..9]: 0:(0,0), 1:(1,0), 2:(1,1), 3:(0,1).
uint2 QuadSubpixOffset(uint idx)
{
    return uint2((idx ^ (idx >> 1u)) & 1u, (idx >> 1u) & 1u);
}

float ClampedFrac(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3F7FFFFFu), f);
}

float ExactDot4Gather(float4 g, float4 wn)
{
    return mad(g.z, wn.z, mad(g.w, wn.w, mad(g.x, wn.x, g.y * wn.y)));
}

void AccumSpatialTap(
    int2   tapOff,
    int2   halfCoord,
    int2   ldsCenter,
    int2   pixI,
    float2 halfSize,
    float  fullDepth,
    float  farThresh,
    bool   isFar,
    bool   isMatched,
    float  negDepthFalloff,
    inout float3 bilatInsc,
    inout float3 bilatTrans,
    inout float  bilatW,
    inout float3 momInsc,
    inout float3 momInscSq,
    inout float3 momTrans,
    inout float3 momTransSq,
    inout float  momW,
    inout float3 bestNearInsc,
    inout float3 bestNearTrans,
    inout float  bestNearW,
    inout float2 bestMv,
    inout float  bestMvDepth)
{
    int2 tapHalf = halfCoord + tapOff;
    if ((tapHalf.x | tapHalf.y) < 0)
        return;
    if (float(tapHalf.x) >= halfSize.x || float(tapHalf.y) >= halfSize.y)
        return;

    uint2 ldsPos = uint2(ldsCenter + tapOff);
    uint  ldsIdx = (ldsPos.y << 3u) + ldsPos.x;

    float  mvW = gsMvW[ldsIdx];
    bool   takeMv = (mvW > bestMvDepth);
    bestMvDepth = max(mvW, bestMvDepth);
    bestMv      = select(takeMv, float2(gsMvX[ldsIdx], gsMvY[ldsIdx]), bestMv);

    float3 insc     = float3(gsInscR[ldsIdx],  gsInscG[ldsIdx],  gsInscB[ldsIdx]);
    float3 trans    = float3(gsTransR[ldsIdx], gsTransG[ldsIdx], gsTransB[ldsIdx]);
    float  tapDepth = gsDepth[ldsIdx];
    uint   tapSp    = gsSubpix[ldsIdx];

    int2   tapPix   = (tapHalf << 1) + int2(QuadSubpixOffset(tapSp));
    float2 delta    = float2(pixI - tapPix);
    float  distSq   = mad(delta.y, delta.y, delta.x * delta.x);
    float  spatialW = rcp(mad(distSq, distSq, 1.0f));

    float  depthDiff    = tapDepth - fullDepth;
    float  absDepthDiff = abs(depthDiff);
    float  relDepthDiff = mul_legacy(absDepthDiff, rcp(tapDepth));

    if (!isMatched)
    {
        float dW = saturate(mad(negDepthFalloff, relDepthDiff, 1.0f));
        float bW = dW * spatialW;
        bilatW     = mad(dW, spatialW, bilatW);
        bilatInsc  = mad(bW, insc,  bilatInsc);
        bilatTrans = mad(bW, trans, bilatTrans);
    }

    if (saturate(mad(relDepthDiff, -2.0f, 1.0f)) > 0.0f || (isFar && tapDepth > farThresh))
    {
        float vw = rcp(mad(distSq, 2.0f, 1.0f));
        momW       += vw;
        momInsc    = mad(vw, insc,  momInsc);
        momInscSq  = mad(insc * insc, vw, momInscSq);
        momTrans   = mad(vw, trans, momTrans);
        momTransSq = mad(trans * trans, vw, momTransSq);
    }

    float nearW = mul_legacy(spatialW, rcp(1.0f + absDepthDiff));
    bool  takeNear = (nearW > bestNearW);
    bestNearW     = max(nearW, bestNearW);
    bestNearInsc  = select(takeNear, insc,  bestNearInsc);
    bestNearTrans = select(takeNear, trans, bestNearTrans);
}

// Single bilateral 2x2 gather tap on (tPrevDepth, tPrevTrans, tPrevInscatter).
float EvalHistoryTap(
    float2 gatherUv,
    float2 fxy,
    float  fullDepth,
    float  farThresh,
    bool   isFar,
    float  depthRelTol,
    out float3 outTrans,
    out float3 outInsc)
{
    float4 d  = tPrevDepth.GatherRed(s0, gatherUv);
    bool4  ok = (abs(d - fullDepth) < depthRelTol * d) | (bool4(isFar, isFar, isFar, isFar) & (d > farThresh));

    float4 tR = tPrevTrans.GatherRed(s0, gatherUv);
    float4 tG = tPrevTrans.GatherGreen(s0, gatherUv);
    float4 tB = tPrevTrans.GatherBlue(s0, gatherUv);

    const float opaqueThresh = asfloat(0x3D4CCCCDu); // 0.05
    ok = ok | ((tR < opaqueThresh) & (tG < opaqueThresh) & (tB < opaqueThresh));

    float2 om = 1.0f - fxy;
    float4 w  = select(ok, float4(om.x * fxy.y, fxy.x * fxy.y, fxy.x * om.y, om.x * om.y), 0.0f);

    outTrans = 0.0f;
    outInsc  = 0.0f;
    if (any(w > 0.0f))
    {
        float  invW = rcp((w.x + w.y) + (w.z + w.w));
        float4 wn   = mul_legacy4(w, invW.xxxx);

        // Collapse tR/tG/tB (12 VGPRs) into outTrans (3 VGPRs) BEFORE gathering tPrevInscatter.
        outTrans = float3(
            ExactDot4Gather(tR, wn),
            ExactDot4Gather(tG, wn),
            ExactDot4Gather(tB, wn)
        );

        float4 iR = tPrevInscatter.GatherRed(s0, gatherUv);
        float4 iG = tPrevInscatter.GatherGreen(s0, gatherUv);
        float4 iB = tPrevInscatter.GatherBlue(s0, gatherUv);

        outInsc = float3(
            ExactDot4Gather(iR, wn),
            ExactDot4Gather(iG, wn),
            ExactDot4Gather(iB, wn)
        );
        return 1.0f;
    }
    return 0.0f;
}

// Abramowitz-Stegun polynomial acos used for sky phase LUT coordinates.
void EvalPhaseAngles(float cosTheta, out float vInv, out float vAbs)
{
    float absC = abs(cosTheta);
    float p = mad(absC, asfloat(0xBC996E30u), asfloat(0x3D981627u));
    p = mad(absC, p, asfloat(0xBE593484u));
    p = mad(absC, p, asfloat(0x3FC90DA4u));
    float sq = sqrt(1.0f - absC);
    float angPos = sq * p;
    float angNeg = mad(-sq, p, asfloat(0x40490FDBu));

    float angInv = select(!(cosTheta <= 0.0f), angNeg, angPos);
    float angAbs = select(!(absC >= 0.0f),     angNeg, angPos);

    vInv = saturate((angInv + asfloat(0xBF060A92u)) * asfloat(0x3FF47645u));
    vAbs = saturate(angAbs * asfloat(0x403758B4u));
}

float3 EvalSkyPhaseLayer(float3 pCfg, float vInv, float3 lutAbs, float absScale)
{
    float3 res = 0.0f;
    if (pCfg.x > 0.0f)
    {
        res = pCfg.x * tSkyPhaseLUT.SampleLevel(s2, float2(0.3125f * pCfg.y, vInv), 0.0f).xyz;
    }
    if (pCfg.z > 0.0f)
    {
        res = mad(pCfg.z * lutAbs, absScale, res);
    }
    return res;
}

// Smith-Beckmann rational Lambda approximation for ocean microfacet shadowing/masking.
float EvalWaterLambda(float a)
{
    if (a < asfloat(0x3FCCCCCDu)) // 1.6
    {
        float num = mad(mad(a, asfloat(0x3E247CB7u), asfloat(0xBF00B4C0u)), a, asfloat(0x3ED3A062u));
        float den = mad(mad(a, asfloat(0x3F1921CDu), asfloat(0x3F50204Fu)), a, asfloat(0x3FBB8CA8u)) * a;
        return mul_legacy(num, rcp(den));
    }
    return 0.0f;
}

float PackRGB9E5(float3 rgb)
{
    float3 c = clamp(rgb, 0.0f, 65408.0f);
    float maxC = max(max(asfloat(0x37800000u), c.r), max(c.g, c.b));
    uint  expBits  = (asuint(maxC) + 0x07804000u) & 0x7F800000u;
    float expBiasF = asfloat(expBits);
    uint  rBits = asuint(expBiasF + c.r) & 511u;
    uint  gBits = asuint(expBiasF + c.g) << 9u;
    uint  bBits = asuint(expBiasF + c.b) << 18u;
    uint  eBits = (expBits << 4u) + 0x10000000u;
    return asfloat(eBits | bBits | gBits | rBits);
}

[WaveSize(32)]
[numthreads(8, 8, 1)]
void main(
    uint2 gid  : SV_GroupID,
    uint2 gtid : SV_GroupThreadID,
    uint  gidx : SV_GroupIndex)
{
    uint shifts  = ud[1].z;
    uint camBias = (shifts & 3u) << 2u;
    uint expBias = shifts & 12u;

    // Stage 1: Tile lookup (wave-uniform) & pixel coordinate setup.
    uint groupX     = gid.x + ud[1].w;
    uint tileIdx    = cb128[185].y * cb128[185].x + groupX;
    uint packedTile = WaveReadLaneFirst(asuint(tTileList[min(tileIdx, 134217727u)].x));
    uint tileY      = packedTile & 0xFFFFu;
    uint tileX      = packedTile >> 16u;

    uint2  fullPosRaw = uint2(tileX * 8u + gtid.x, tileY * 8u + gtid.y);
    uint2  halfCoord  = fullPosRaw >> 1u;
    uint   subpixIdx  = ((fullPosRaw.y & 1u) << 1u) | (gtid.x & 1u);
    uint2  pix        = (halfCoord << 1u) + QuadSubpixOffset(subpixIdx);

    uint   centerSubpix = uint(tHalfSubpix.Load(int3(halfCoord, 0)).x);
    float  fullDepth    = tFullDepth.Load(int3(pix, 0)).x;
    float  farThresh    = asfloat(tCam.Load(camBias + 56u));
    float2 halfSize     = asfloat(cb128[28].zw);
    float  expMul       = asfloat(tExp.Load(expBias));

    // Stage 2: Single-pass 8x8 half-res tile preload into bank-conflict-free SoA LDS.
    {
        int2 loadCoord = int2(tileX * 4u, tileY * 4u) - 2 + int2(gtid);
        float3 insc = 0.0f;
        float3 trns = 0.0f;
        float  hDep = 0.0f;
        uint   hSp  = 0u;
        float3 mv   = 0.0f;

        if ((loadCoord.x | loadCoord.y) >= 0 && float(loadCoord.x) < halfSize.x && float(loadCoord.y) < halfSize.y)
        {
            float2 subDepth = tHalfSubpix.Load(int3(loadCoord, 0)).xy;
            insc = tHalfInscatter.Load(int3(loadCoord, 0)).xyz * expMul;
            trns = tHalfTrans.Load(int3(loadCoord, 0)).xyz;
            hSp  = uint(subDepth.x);
            hDep = subDepth.y;
            mv   = tMotionVec.Load(int3(loadCoord, 0)).xyw;
        }

        gsInscR[gidx]  = insc.r;
        gsInscG[gidx]  = insc.g;
        gsInscB[gidx]  = insc.b;
        gsTransR[gidx] = trns.r;
        gsTransG[gidx] = trns.g;
        gsTransB[gidx] = trns.b;
        gsDepth[gidx]  = hDep;
        gsSubpix[gidx] = hSp;
        gsMvX[gidx]    = mv.x;
        gsMvY[gidx]    = mv.y;
        gsMvW[gidx]    = mv.z;
    }

    GroupMemoryBarrierWithGroupSync();

    // Stage 3: 17-tap (+ optional 8 outer-tap) pure-LDS spatial bilateral & variance reconstruction.
    bool isMatched = (subpixIdx == centerSubpix);
    bool isFar     = (fullDepth > farThresh);
    bool stopAt17  = isMatched || !isFar;

    float3 bilatInsc     = 0.0f;
    float3 bilatTrans    = 0.0f;
    float  bilatW        = 0.0f;
    float3 momInsc       = 0.0f;
    float3 momInscSq     = 0.0f;
    float3 momTrans      = 0.0f;
    float3 momTransSq    = 0.0f;
    float  momW          = 0.0f;
    float3 bestNearInsc  = 0.0f;
    float3 bestNearTrans = 0.0f;
    float  bestNearW     = 0.0f;
    float2 bestMv        = 0.0f;
    float  bestMvDepth   = 0.0f;
    {
        uint  frameParity     = uint(asfloat(cb128[24].x)) & 1u;
        uint  tapBase         = frameParity * 25u;
        float negDepthFalloff = -asfloat(cb128[79].z);
        int2  ldsCenter       = int2(gtid >> 1u) + 2;
        int2  halfCoordI      = int2(halfCoord);
        int2  pixI            = int2(pix);

        [loop]
        for (uint i = 0u; i < 25u; ++i)
        {
            AccumSpatialTap(
                SPATIAL_TAPS[tapBase + i], halfCoordI, ldsCenter, pixI, halfSize,
                fullDepth, farThresh, isFar, isMatched, negDepthFalloff,
                bilatInsc, bilatTrans, bilatW,
                momInsc, momInscSq, momTrans, momTransSq, momW,
                bestNearInsc, bestNearTrans, bestNearW,
                bestMv, bestMvDepth);
            if (i == 16u && (stopAt17 || bilatW > 0.0f))
                break;
        }
    }

    // Collapse spatial accumulators immediately into 6 floats (curInsc, curTrans).
    bool   useBilat  = (!isMatched) && (bilatW > 0.0f);
    float  invBilatW = rcp(bilatW);
    float3 curInsc   = select(useBilat, mul_legacy3(bilatInsc,  invBilatW.xxx), bestNearInsc);
    float3 curTrans  = select(useBilat, mul_legacy3(bilatTrans, invBilatW.xxx), bestNearTrans);

    // Stage 4: Bilinear sample-count gate FIRST (skips all 35 Catmull-Rom gathers on disocclusion!),
    // followed by 5-tap depth-aware Catmull-Rom bilateral history + variance clamp + temporal blend.
    float  histWeight = 0.0f;
    {
        float2 uv     = (float2(pix) + 0.5f) * asfloat(cb128[27].xy);
        float2 prevUv = uv + bestMv;

        if (all(prevUv > 0.0f) && all(prevUv < 1.0f) && momW > 0.0f && asfloat(cb128[29].w) > 0.0f)
        {
            float2 fullSize    = asfloat(cb128[27].zw);
            float2 invFullSize = rcp(fullSize);
            float  depthRelTol = asfloat(cb128[79].w);

            float2 tc      = mad(fullSize, prevUv, -0.5f);
            float2 tcFloor = floor(tc);

            // Sample-count gate (Tap 6) evaluated first: if histSamples == 0, all 5 Catmull-Rom taps are dead.
            float histSamples = 0.0f;
            {
                float2 fBilin  = tc - tcFloor;
                float2 omBilin = 1.0f - fBilin;
                float2 gBilin  = mul_legacy2(tcFloor + 1.0f, invFullSize);

                float4 d  = tPrevDepth.GatherRed(s0, gBilin);
                bool4  ok = (abs(d - fullDepth) < depthRelTol * d) | (bool4(isFar, isFar, isFar, isFar) & (d > farThresh));

                float4 tR = tPrevTrans.GatherRed(s0, gBilin);
                float4 tG = tPrevTrans.GatherGreen(s0, gBilin);
                float4 tB = tPrevTrans.GatherBlue(s0, gBilin);

                const float opaqueThresh = asfloat(0x3D4CCCCDu); // 0.05
                ok = ok | ((tR < opaqueThresh) & (tG < opaqueThresh) & (tB < opaqueThresh));

                float4 w = select(ok, float4(omBilin.x * fBilin.y, fBilin.x * fBilin.y, fBilin.x * omBilin.y, omBilin.x * omBilin.y), 0.0f);
                if (any(w > 0.0f))
                {
                    float4 tA   = tPrevTrans.GatherAlpha(s0, gBilin);
                    float  invW = rcp((w.x + w.y) + (w.z + w.w));
                    float4 wn   = mul_legacy4(w, invW.xxxx);
                    float  avgA = ExactDot4Gather(tA, wn);
                    histSamples = mad(3.0f, avgA, 1.0f);
                }
            }

            if (histSamples > 0.0f)
            {
                float2 tc1   = tcFloor + 0.5f;
                float2 f     = mad(fullSize, prevUv, -tc1);
                float2 f2    = f * f;
                float2 f3    = f2 * f;

                float2 crW0  = mad(f, f, mad(mad(f, f2, f), -0.5f, -0.0f));
                float2 crW1  = 1.0f + mad(1.5f, f3, mad(-2.5f, f2, -0.0f));
                float2 crW3  = (0.5f * f) * mad(f, f, -f);
                float2 crW12 = mad(-0.5f * f, mad(f, f, -f), 1.0f) - crW0;
                float2 tc12  = mad(crW12 - crW1, rcp(crW12), tc1);

                // Shared center gather coordinate (reused across Top/Left/Center/Right/Bottom).
                float2 uv12 = mul_legacy2(tc12, invFullSize);
                float2 p12  = mad(uv12, fullSize, -0.5f);
                float2 g12  = mul_legacy2(floor(p12) + 1.0f, invFullSize);
                float2 f12  = float2(ClampedFrac(p12.x), ClampedFrac(p12.y));

                // Compact 5-tap Catmull-Rom loop (Top, Left, Center, Right, Bottom in exact order)
                // cuts binary size & I-cache footprint by ~40% while keeping live VGPRs minimal.
                float3 sumTrans = 0.0f;
                float3 sumInsc  = 0.0f;
                float  sumW     = 0.0f;
                [loop]
                for (uint tap = 0u; tap < 5u; ++tap)
                {
                    float2 gTap = g12;
                    float2 fTap = f12;
                    float  wt;

                    if (tap == 0u) // Top: (uv12.x, uv0.y)
                    {
                        float p0y = mad(mul_legacy(tcFloor.y - 0.5f, invFullSize.y), fullSize.y, -0.5f);
                        gTap.y = mul_legacy(floor(p0y) + 1.0f, invFullSize.y);
                        fTap.y = ClampedFrac(p0y);
                        wt     = crW12.x * crW0.y;
                    }
                    else if (tap == 1u) // Left: (uv0.x, uv12.y)
                    {
                        float p0x = mad(mul_legacy(tcFloor.x - 0.5f, invFullSize.x), fullSize.x, -0.5f);
                        gTap.x = mul_legacy(floor(p0x) + 1.0f, invFullSize.x);
                        fTap.x = ClampedFrac(p0x);
                        wt     = crW12.y * crW0.x;
                    }
                    else if (tap == 2u) // Center: (uv12.x, uv12.y)
                    {
                        wt     = crW12.y * crW12.x;
                    }
                    else if (tap == 3u) // Right: (uv3.x, uv12.y)
                    {
                        float p3x = mad(mul_legacy(tcFloor.x + 2.5f, invFullSize.x), fullSize.x, -0.5f);
                        gTap.x = mul_legacy(floor(p3x) + 1.0f, invFullSize.x);
                        fTap.x = ClampedFrac(p3x);
                        wt     = crW12.y * crW3.x;
                    }
                    else // Bottom: (uv12.x, uv3.y)
                    {
                        float p3y = mad(mul_legacy(tcFloor.y + 2.5f, invFullSize.y), fullSize.y, -0.5f);
                        gTap.y = mul_legacy(floor(p3y) + 1.0f, invFullSize.y);
                        fTap.y = ClampedFrac(p3y);
                        wt     = crW12.x * crW3.y;
                    }

                    float3 tTap, iTap;
                    float  vTap = EvalHistoryTap(gTap, fTap, fullDepth, farThresh, isFar, depthRelTol, tTap, iTap);
                    float  wTap = wt * vTap;
                    sumTrans = mad(wTap, tTap, sumTrans);
                    sumInsc  = mad(wTap, iTap, sumInsc);
                    sumW    += wTap;
                }

                bool   hasSumW = (sumW != 0.0f);
                float  invSumW = rcp(sumW);
                float3 histTrans = max(0.0f, select(hasSumW, mul_legacy3(sumTrans, invSumW.xxx), sumTrans));
                float3 histInsc  = max(0.0f, select(hasSumW, mul_legacy3(sumInsc,  invSumW.xxx), sumInsc));

                float  invMomW    = rcp(momW);
                int    newSamples = min(4, int(ceil(histSamples)) + (isMatched ? 1 : 0));

                float3 mInsc  = mul_legacy3(momInsc,  invMomW.xxx);
                float3 mTrans = mul_legacy3(momTrans, invMomW.xxx);
                float3 sInsc  = sqrt(abs(mad(invMomW, momInscSq,  -(mInsc  * mInsc ))));
                float3 sTrans = sqrt(abs(mad(invMomW, momTransSq, -(mTrans * mTrans))));

                float3 inscLo  = mad(invMomW, momInsc,  -(sInsc  + sInsc ));
                float3 inscHi  = mad(2.0f, sInsc,  mInsc);
                float3 transLo = mad(invMomW, momTrans, -(sTrans + sTrans));
                float3 transHi = mad(2.0f, sTrans, mTrans);

                uint   prevExpBias    = (shifts >> 10u) & 12u;
                float  prevExpRatio   = asfloat(tPrevExp.Load(prevExpBias));
                float3 scaledHistInsc = prevExpRatio * histInsc;

                float3 clampedInsc  = clamp(scaledHistInsc, inscLo,  inscHi);
                float3 clampedTrans = clamp(histTrans,      transLo, transHi);

                float lumaStd2    = mad(asfloat(0x3E13A92Au), sInsc.b,          mad(asfloat(0x3ED9999Au), sInsc.r,          asfloat(0x3FB72474u) * sInsc.g));
                float lumaHist    = mad(asfloat(0x3D93A92Au), scaledHistInsc.b, mad(asfloat(0x3E59999Au), scaledHistInsc.r, asfloat(0x3F372474u) * scaledHistInsc.g));
                float lumaClamped = mad(asfloat(0x3D93A92Au), clampedInsc.b,    mad(asfloat(0x3E59999Au), clampedInsc.r,    asfloat(0x3F372474u) * clampedInsc.g));
                float lumaOutlier = saturate(mul_legacy(abs(lumaHist - lumaClamped) - lumaStd2, rcp(lumaStd2)));

                float baseBlend = select(isMatched, 1.0f - rcp(float(newSamples)), 1.0f);
                float blend     = mad(lumaOutlier, asfloat(0x3E4CCCCDu) - baseBlend, baseBlend);

                curInsc    = mad(blend, clampedInsc  - curInsc,  curInsc);
                curTrans   = mad(blend, clampedTrans - curTrans, curTrans);
                histWeight = float(newSamples - 1) * asfloat(0x3EAAAAABu);
            }
        }
    }

    // Stage 5 & 6: Far-field sky cirrus clouds (isSky) OR far ocean horizon (!isSky).
    // Deferred view-ray computation lives inside this gate, saving 6 VGPRs across Stages 1-4.
    float3 finalInsc  = curInsc;
    float3 finalTrans = curTrans;

    if (any(curTrans > 0.0f) && isFar)
    {
        float2 uv  = (float2(pix) + 0.5f) * asfloat(cb128[27].xy);
        float2 ndc = float2(mad(uv.x, 2.0f, -1.0f), mad(uv.y, -2.0f, 1.0f));

        float4 c0 = asfloat(tCam.Load4(camBias + 16u));
        float4 c1 = asfloat(tCam.Load4(camBias + 32u));
        float  c2 = asfloat(tCam.Load(camBias + 48u));

        float3 ray = float3(
            mad(c0.x, ndc.x, mad(ndc.y, c0.y, c0.z)),
            mad(c0.w, ndc.x, mad(ndc.y, c1.x, c1.y)),
            mad(c1.z, ndc.x, mad(ndc.y, c1.w, c2))
        );
        float  rayLenSq  = mad(ray.z, ray.z, mad(ray.x, ray.x, ray.y * ray.y));
        float  invRayLen = rsqrt(max(rayLenSq, asfloat(0x00800000u)));
        float3 rayDir    = invRayLen * ray;

        float farSkyDepth = asfloat(cb128[145].w);
        bool  isSky       = (fullDepth == (farSkyDepth + farSkyDepth));

        uint atmoABias = (shifts >> 2u) & 12u;
        uint ambBias   = (shifts >> 6u) & 12u;

        if (isSky)
        {
            // Stage 5: High-altitude cirrus clouds + upper haze layer.
            uint  atmoBBias = (shifts >> 4u) & 12u;
            uint2 bnCoord   = pix & 63u;
            float dirZPos   = max(0.0f, rayDir.z);
            float cloudMip  = 4.0f * saturate(asfloat(0x40A00001u) * (asfloat(0x3E4CCCCCu) - dirZPos));

            uint   frame16 = tAtmoB.Load(atmoBBias + 1520u) & 15u;
            float  bn0     = tBlueNoise.Load(int4(bnCoord.x, bnCoord.y, 0, 0)).x;
            float  bn1     = tBlueNoise.Load(int4(bnCoord.y, bnCoord.x, 0, 0)).x;
            float2 jitter  = mad(
                asfloat(0x3AC49BA6u),
                float2(
                    ClampedFrac(mad(asfloat(0x3F1E377Au), float(frame16), bn0)),
                    ClampedFrac(mad(asfloat(0x3F1E377Au), float(frame16), bn1))
                ),
                asfloat(0xBA449BA6u)
            );

            float2 windOff  = asfloat(tAtmoA.Load2(atmoABias + 600u));
            float3 camWorld = asfloat(cb130[12].xyz);
            float3 relO     = float3(-windOff.x - camWorld.x, -windOff.y - camWorld.y, asfloat(cb128[145].z) - camWorld.z);

            float bDot = mad(relO.z, rayDir.z, mad(relO.x, rayDir.x, relO.y * rayDir.y));
            float oSq  = mad(relO.z, relO.z,   mad(relO.x, relO.x,   relO.y * relO.y));
            float hitT = sqrt(mad(bDot, bDot, asfloat(cb128[82].z) - oSq)) - bDot;

            float2 hitXY    = float2(mad(hitT, rayDir.x, -camWorld.x), mad(hitT, rayDir.y, -camWorld.y));
            float2 uvBase   = asfloat(cb128[82].xy);
            float2 scaleUV  = asfloat(cb128[81].zw);
            float2 uvCloudA = mad(2.0f, mad(scaleUV.y, hitXY, uvBase), jitter);
            float2 uvCloudB = mad(scaleUV.x, hitXY, uvBase + jitter);

            float2 cA = tHighCloudMap.SampleLevel(s1, uvCloudA, cloudMip).xy;
            float  cB = tHighCloudMap.SampleLevel(s1, uvCloudB, cloudMip).z;
            float  cloudDensity   = saturate(mad(cA.y * (1.0f - cB), asfloat(cb128[83].y), asfloat(cb128[83].x) * (cA.x * cB)));
            float  cloudDensitySq = cloudDensity * cloudDensity;

            float3 sunDir  = asfloat(cb131[9].xyz);
            float3 moonDir = asfloat(cb131[10].xyz);
            float  cosSun  = mad(sunDir.z,  rayDir.z, mad(sunDir.x,  rayDir.x, sunDir.y  * rayDir.y));
            float  cosMoon = mad(moonDir.z, rayDir.z, mad(moonDir.x, rayDir.x, moonDir.y * rayDir.y));

            float vInvSun, vAbsSun, vInvMoon, vAbsMoon;
            EvalPhaseAngles(cosSun,  vInvSun,  vAbsSun);
            EvalPhaseAngles(cosMoon, vInvMoon, vAbsMoon);

            float3 p0Cfg = asfloat(cb128[42].xyz);
            float3 p1Cfg = asfloat(cb128[43].xyz);

            float3 lutSunAbs  = 0.0f;
            float3 lutMoonAbs = 0.0f;
            float  sAbsSun    = select(cosSun  > 0.0f, asfloat(cb128[71].x), asfloat(cb128[71].y));
            float  sAbsMoon   = select(cosMoon > 0.0f, asfloat(cb128[71].x), asfloat(cb128[71].y));

            if (p0Cfg.z > 0.0f || p1Cfg.z > 0.0f)
            {
                float uAbsSun  = select(cosSun  > 0.0f, 0.4375f, 0.5625f);
                float uAbsMoon = select(cosMoon > 0.0f, 0.4375f, 0.5625f);
                lutSunAbs  = tSkyPhaseLUT.SampleLevel(s2, float2(uAbsSun,  vAbsSun),  0.0f).xyz;
                lutMoonAbs = tSkyPhaseLUT.SampleLevel(s2, float2(uAbsMoon, vAbsMoon), 0.0f).xyz;
            }

            float3 phase0Sun  = EvalSkyPhaseLayer(p0Cfg, vInvSun,  lutSunAbs,  sAbsSun);
            float3 phase0Moon = EvalSkyPhaseLayer(p0Cfg, vInvMoon, lutMoonAbs, sAbsMoon);
            // Evaluate Layer B phase LUTs here so lutSunAbs/lutMoonAbs/vInv/sAbs die immediately (-4 VGPRs across Layer A).
            float3 phase1Sun  = EvalSkyPhaseLayer(p1Cfg, vInvSun,  lutSunAbs,  sAbsSun);
            float3 phase1Moon = EvalSkyPhaseLayer(p1Cfg, vInvMoon, lutMoonAbs, sAbsMoon);

            // Two-lobe Henyey-Greenstein phase for sun & moon.
            float g          = asfloat(cb128[83].z);
            float g2         = asfloat(0x3F2AAAABu) * g;
            float onePlusG2  = mad(g,  g,  1.0f);
            float oneMinusG2 = mad(-g, g,  1.0f);
            float onePlusG2b = mad(g2, g2, 1.0f);
            float oneMinusG2b = mad(-g2, g2, 1.0f);

            float pSunA  = mul_legacy(oneMinusG2,  rcp(exp2(1.5f * log2(mad(g, -2.0f * cosSun, onePlusG2)))));
            float pSunB  = mul_legacy(oneMinusG2b, rcp(exp2(1.5f * log2(mad(g, mad(asfloat(0xBFAAAAABu), cosSun, -0.0f), onePlusG2b)))));
            float pMoonA = mul_legacy(oneMinusG2,  rcp(exp2(1.5f * log2(mad(-(cosMoon + cosMoon), g, onePlusG2)))));
            float pMoonB = mul_legacy(oneMinusG2b, rcp(exp2(1.5f * log2(mad(mad(asfloat(0xBFAAAAABu), cosMoon, -0.0f), g, onePlusG2b)))));

            float minPhase  = asfloat(cb128[135].w);
            float sunPhase  = max(minPhase, asfloat(0x3DA2F983u) * mad(pSunB,  cloudDensitySq, pSunA));
            float moonPhase = max(minPhase, asfloat(0x3DA2F983u) * mad(pMoonB, cloudDensitySq, pMoonA));

            // Wave-uniform atmospheric transmittance & sun/moon/ambient radiance.
            float  atmoU      = exp2(0.25f * log2(asfloat(0x3903126Fu) * asfloat(cb128[84].w)));
            float3 atmoTrans  = asfloat(cb128[69].xyz) * tAtmoTransLUT.SampleLevel(s2, atmoU, 0.0f).xyz;
            float4 sunData    = asfloat(tAtmoB.Load4(atmoBBias + 1240u));
            float  moonScale  = asfloat(tAtmoB.Load(atmoBBias + 1256u));
            float3 moonColor  = asfloat(tAtmoB.Load3(atmoBBias + 1264u)) * atmoTrans;
            float3 sunColor   = sunData.xyz * atmoTrans;
            float  sunScale   = sunData.w;
            float3 ambient    = asfloat(tAmb.Load3(ambBias + 72u)) * asfloat(cb128[35].w);

            // Layer A integration (cirrus cloud deck).
            float3 litA       = mad(moonScale, moonColor * (moonPhase + phase0Moon), mad(sunScale, sunColor * (sunPhase + phase0Sun), ambient));
            float3 sigmaExtA  = asfloat(cb128[60].xyz) * cloudDensitySq;
            float3 sigmaScatA = asfloat(cb128[54].xyz) * cloudDensitySq;
            float3 transA     = exp2(asfloat(0xBFB8AA3Bu) * sigmaExtA);
            float3 inscA      = (sigmaScatA * litA * (1.0f - transA)) * rcp(max(asfloat(0x358637BDu), sigmaExtA));
            float3 midInsc    = mad(inscA, curTrans, curInsc);
            float3 midTrans   = mul_legacy3(transA, curTrans);

            // Layer B integration (upper atmospheric haze).
            float  phaseB     = max(asfloat(0x3DCCCCCDu), asfloat(0x3DA2F983u) * pSunA);
            float3 litB       = mad(moonScale, moonColor * (phaseB + phase1Moon), mad(sunScale, sunColor * (phaseB + phase1Sun), ambient));
            float  hazeAmt    = mul_legacy(asfloat(cb128[77].z), exp2(mul_legacy(asfloat(cb128[77].w), log2(1.0f - dirZPos))));
            float3 sigmaExtB  = asfloat(cb128[61].xyz) * hazeAmt;
            float3 transB     = exp2(asfloat(0xBFB8AA3Bu) * sigmaExtB);
            float3 inscB      = ((asfloat(cb128[55].xyz) * (hazeAmt * litB)) * (1.0f - transB)) * rcp(max(asfloat(0x358637BDu), sigmaExtB));

            finalInsc  = mad(inscB, midTrans, midInsc);
            finalTrans = mul_legacy3(transB, midTrans);
        }
        else
        {
            // Stage 6: Far ocean / water horizon reflection, L2 SH indirect, and extinction.
            float3 worldRel = ray * fullDepth;
            float3 camWorld = asfloat(cb130[12].xyz);
            float2 worldXY  = float2(mad(ray.x, fullDepth, -camWorld.x), mad(ray.y, fullDepth, -camWorld.y));
            float  negDirZ  = -rayDir.z;
            float  NdotV    = clamp(negDirZ, asfloat(0x38D1B717u), 1.0f);

            float invFar   = rcp(farThresh);
            float invFarP  = select(isinf(invFar), abs(invFar), invFar);
            float invFar2  = invFar + invFar;
            float invFar2P = select(isinf(invFar2), abs(invFar2), invFar2);

            float farFadeA = saturate(mul_legacy(fullDepth, invFarP));
            float farFadeB = saturate(invFar2P * mad(-0.5f, farThresh, fullDepth));

            float4 m0 = asfloat(cb129[33]);
            float4 m1 = asfloat(cb129[34]);
            float4 m2 = asfloat(cb129[35]);
            float3 extCoord = float3(
                m0.w + mad(m0.z, worldRel.z, mad(m0.y, worldRel.y, m0.x * worldRel.x)),
                m1.w + mad(m1.z, worldRel.z, mad(m1.y, worldRel.y, m1.x * worldRel.x)),
                m2.w + mad(m2.z, worldRel.z, mad(m2.y, worldRel.y, m2.x * worldRel.x))
            );

            float2 extNdc    = mad(extCoord.xy, 2.0f, -1.0f);
            float  edgeFade  = 1.0f;
            float3 extSample = 0.0f;
            if (abs(extNdc.x) <= 1.0f && abs(extNdc.y) <= 1.0f)
            {
                edgeFade  = saturate(10.0f * (max(abs(extNdc.x), abs(extNdc.y)) + asfloat(0xBF666666u)));
                extSample = tWaterExtinction.SampleLevel(s2, extCoord.xy, 1.0f).xyz;
            }

            float2 waterParams = asfloat(tAtmoA.Load2(atmoABias + 580u));
            float  waterRough  = asfloat(cb128[146].w);
            float  optDepth    = min(extSample.z, max(0.0f, mad(extSample.y, extCoord.z, -extSample.x)));
            float  wetRaw      = saturate(exp2(asfloat(0xBFB8AA3Bu) * optDepth) + waterParams.y);
            float  waterVis    = mad(waterParams.x - wetRaw, edgeFade, wetRaw);

            float3 waterSpec = 0.0f;
            float3 waterDiff = 0.0f;
            if (waterVis > 0.0f)
            {
                uint   waterLtBias = (shifts >> 8u) & 12u;
                float4 p264        = asfloat(tAtmoA.Load4(atmoABias + 264u));
                float3 p1996       = asfloat(tAtmoA.Load3(atmoABias + 1996u));
                float3 shDir       = asfloat(tAtmoA.Load3(atmoABias + 236u));
                float  envExpScale = asfloat(tExp.Load(expBias + 8u));
                float  wSunScale   = asfloat(tAmb.Load(ambBias + 84u));
                float3 sunDirW     = asfloat(tWaterLt.Load3(waterLtBias + 272u));
                float3 sunColW     = asfloat(tWaterLt.Load3(waterLtBias + 300u)) * wSunScale;

                float  worldZ = worldRel.z - camWorld.z;
                float  atmoU  = exp2(0.25f * log2(asfloat(0x3903126Fu) * worldZ));
                float3 atmoW  = tAtmoTransLUT.SampleLevel(s2, atmoU, 0.0f).xyz;

                float2 shUv = float2(mad(p1996.z, worldRel.x, p1996.x), mad(p1996.z, worldRel.y, p1996.y));
                float4 shS0 = tWaterSH.SampleLevel(s2, float3(shUv, 0.0f), 0.0f);
                float4 shS2 = tWaterSH.SampleLevel(s2, float3(shUv, 2.0f), 0.0f);
                float4 shS1 = tWaterSH.SampleLevel(s2, float3(shUv, 1.0f), 0.0f);
                float4 shS4 = tWaterSH.SampleLevel(s2, float3(shUv, 4.0f), 0.0f);
                float4 shS3 = tWaterSH.SampleLevel(s2, float3(shUv, 3.0f), 0.0f);
                float4 shS5 = tWaterSH.SampleLevel(s2, float3(shUv, 5.0f), 0.0f);
                float3 shS6 = tWaterSH.SampleLevel(s2, float3(shUv, 6.0f), 0.0f).xyz;

                // Exact L2 Spherical Harmonics reconstruction.
                float3 shSum = asfloat(0x3F62DFCFu) * shS0.xyz;
                shSum = mad(asfloat(0x3F82FC67u) * shDir.z, shS2.xyz, shSum);
                shSum = mad(asfloat(0x3F82FC67u) * shDir.y, shS1.xyz, shSum);
                shSum = mad(asfloat(0x3F82FC67u) * shDir.x, float3(shS0.w, shS1.w, shS2.w), shSum);
                shSum = mad((asfloat(0x3F5BAB79u) * shDir.y) * shDir.z, shS4.xyz, shSum);
                shSum = mad((asfloat(0x3F5BAB79u) * shDir.x) * shDir.z, shS3.xyz, shSum);
                shSum = mad((asfloat(0x3F5BAB79u) * shDir.y) * shDir.x, shS5.xyz, shSum);
                shSum = mad(mad(shDir.z * shDir.z, asfloat(0x3F3E3D6Fu), asfloat(0xBE7DA73Eu)), shS6, shSum);
                shSum = mad(asfloat(0x3EDBAB79u) * mad(shDir.x, shDir.x, -(shDir.y * shDir.y)), float3(shS3.w, shS4.w, shS5.w), shSum);

                float3 shLit    = (max(0.0f, envExpScale * shSum) * p264.z) * rcp(max(asfloat(0x3A83126Fu), waterVis));
                float3 sunAtmo  = sunColW * atmoW;
                float  shBlend  = p264.w * (1.0f - waterVis);
                float3 lightCol = mad(shBlend, shLit - sunAtmo, sunAtmo) * waterVis;

                // Beckmann-Smith microfacet ocean sun specular.
                float3 halfRaw = float3(-rayDir.x - sunDirW.x, -rayDir.y - sunDirW.y, negDirZ - sunDirW.z);
                float  invHLen = rsqrt(max(mad(halfRaw.z, halfRaw.z, mad(halfRaw.x, halfRaw.x, halfRaw.y * halfRaw.y)), asfloat(0x00800000u)));
                float3 H       = halfRaw * invHLen;
                float  NdotL   = saturate(-sunDirW.z);
                float  NdotH   = saturate(H.z);
                float  VdotH   = saturate(mad(-sunDirW.z, H.z, mad(-sunDirW.x, H.x, -(sunDirW.y * H.y))));

                float alpha0   = max(asfloat(0x3A83126Fu), waterRough * waterRough);
                float lamBlend = mad(p264.x - p264.y, waterVis, p264.y);
                float alpha;
                float lamV;
                if (lamBlend > 0.0f)
                {
                    float rMix = mad(lamBlend, 1.0f - waterRough, waterRough);
                    alpha = max(asfloat(0x3C23D70Au), rMix * rMix);
                    float aV = NdotV * mul_legacy(rsqrt(1.0f - NdotV * NdotV), rcp(alpha));
                    lamV = EvalWaterLambda(aV);
                }
                else
                {
                    alpha = alpha0;
                    lamV  = sqrt(mad(NdotV * NdotV, mad(-alpha0, alpha0, 1.0f), alpha0 * alpha0));
                }

                float aL   = NdotL * mul_legacy(rsqrt(mad(-NdotL, NdotL, 1.0f)), rcp(alpha));
                float lamL = EvalWaterLambda(aL);

                float invAlpha2 = rcp(max(asfloat(0x38D1B717u), alpha * alpha));
                float invNdotH2 = rcp(max(asfloat(0x38D1B717u), NdotH * NdotH));
                float ndfExp    = exp2(asfloat(0x3FB8AA3Bu) * mad(invAlpha2, -invNdotH2, invAlpha2));
                float ndf       = mul_legacy((invNdotH2 * invNdotH2) * ((asfloat(0x3EA2F983u) * NdotL) * invAlpha2), ndfExp);
                float denomG    = max(asfloat(0x38D1B717u), (4.0f * NdotV * NdotL) * ((1.0f + lamV) + lamL));

                float f0m     = 1.0f - VdotH;
                float f0m2    = f0m * f0m;
                float fresnel = mad((f0m2 * f0m2) * f0m, asfloat(0x3F7AE148u), asfloat(0x3CA3D70Au));

                waterSpec = (fresnel * lightCol) * (ndf * rcp(denomG));
                waterDiff = asfloat(0x3DA2F983u) * lightCol;
            }

            // Environment hemisphere reflection + Fresnel LUT.
            float2 envLUT      = tEnvFresnelLUT.SampleLevel(s3, float2(NdotV, waterRough), 0.0f).xy;
            float  envFresnel  = mad(asfloat(0x3F7AE148u), envLUT.x, asfloat(0x3CA3D70Au) * envLUT.y);
            float  absZ        = abs(rayDir.z);
            float  invHemiLen  = rsqrt(mad(absZ, absZ, mad(rayDir.x, rayDir.x, rayDir.y * rayDir.y)));
            float  hemiScale   = mul_legacy(invHemiLen, rcp(mad(absZ, invHemiLen, 1.0f)));
            float2 hemiUv      = mad(float2(rayDir.x, rayDir.y) * hemiScale, 0.5f, 0.5f);
            float3 envColor    = tEnvHemisphere.SampleLevel(s1, hemiUv, 0.0f).xyz;
            float  envExpScale = asfloat(tExp.Load(expBias + 8u));
            float3 totalSpec   = mad(envExpScale, envColor, waterSpec);

            // Far/near water color & extinction maps (wave-uniform flag branches).
            uint   waterFlags = cb128[115].w;
            float3 wColA      = asfloat(cb128[115].xyz);
            float3 wColB      = asfloat(cb128[116].xyz);

            if ((waterFlags & 8u) != 0u)
            {
                float4 farBox  = asfloat(cb132[0]);
                float4 nearBox = asfloat(cb132[1]);
                float2 invNear = rcp(nearBox.zw);
                float2 invFarB = rcp(farBox.zw);

                float2 dNear  = worldXY - nearBox.xy;
                float2 dFar   = worldXY - farBox.xy;
                float2 nearUv = float2(mul_legacy(dNear.x, invNear.x), mad(-dNear.y, invNear.y, 1.0f));
                float2 farUv  = float2(mul_legacy(dFar.x,  invFarB.x), mad(-dFar.y,  invFarB.y, 1.0f));

                float4 nearA = tWaterSpecNear.SampleLevel(s2, nearUv, 0.0f);
                float4 farA  = tWaterSpecFar.SampleLevel(s2,  farUv,  0.0f);
                float4 nearB = tWaterColorNear.SampleLevel(s2, nearUv, 0.0f);
                float4 farB  = tWaterColorFar.SampleLevel(s2,  farUv,  0.0f);

                float2 halfNear = nearBox.zw * 0.5f;
                float2 ctrDist  = abs(mad(nearBox.zw, -0.5f, worldXY) - nearBox.xy);
                float  maxNorm  = max(
                    saturate(mul_legacy(ctrDist.x, rcp(halfNear.x))),
                    saturate(mul_legacy(ctrDist.y, rcp(halfNear.y)))
                );
                float tBlend = saturate(asfloat(0x40A00001u) * (maxNorm + asfloat(0xBF4CCCCDu)));
                float sBlend = (tBlend * tBlend) * mad(-2.0f, tBlend, 3.0f);

                float4 mixA = mad(sBlend, farA - nearA, nearA);
                float4 mixB = mad(sBlend, farB - nearB, nearB);
                wColA = mixA.rgb * mixA.a;
                wColB = mixB.rgb * mixB.a;
            }
            if ((waterFlags & 40u) == 40u)
            {
                wColA *= asfloat(cb128[115].xyz);
                wColB *= asfloat(cb128[116].xyz);
            }
            if ((waterFlags & 16u) != 0u)
            {
                float lerpT = asfloat(cb128[112].w);
                wColA = mad(lerpT, asfloat(cb128[112].xyz) - wColA, wColA);
                wColB = mad(lerpT, asfloat(cb128[113].xyz) - wColB, wColB);
            }

            float3 ambW     = asfloat(tAmb.Load3(ambBias + 72u));
            float3 sigmaW   = max(wColB, wColA);
            float3 transW   = exp2(asfloat(0xC4B4563Eu) * sigmaW);
            float3 diffTerm = ((mad(asfloat(0x3DA2F983u), ambW, waterDiff) * wColA) * (1.0f - transW)) * rcp(max(asfloat(0x358637BDu), sigmaW));
            float3 waterRad = mad((1.0f - envFresnel) * farFadeB, diffTerm, (envFresnel * farFadeA) * totalSpec);
            float  distFade = max(asfloat(0x3D4CCCCDu), saturate(mad(fullDepth, asfloat(cb128[161].x), asfloat(cb128[161].y))));

            finalInsc  = mad(waterRad * curTrans, distFade, curInsc);
            finalTrans = 0.0f;
        }
    }

    // Stage 7: Inverse exposure scaling and all 9 promoted UAV outputs.
    float  invExp       = asfloat(tExp.Load(expBias + 4u));
    float3 baseInscOut  = invExp * curInsc;
    float3 finalInscOut = invExp * finalInsc;

    if ((cb128[150].w & 32u) != 0u)
    {
        uOutBaseInscatter9e5[pix]  = PackRGB9E5(baseInscOut).xxxx;
        uOutFinalInscatter9e5[pix] = PackRGB9E5(finalInscOut).xxxx;
        uOutZero9e5[pix]           = float4(0.0f, 0.0f, 0.0f, 0.0f);
    }
    else
    {
        uOutBaseInscatterRgba[pix]  = float4(baseInscOut,  0.0f);
        uOutFinalInscatterRgba[pix] = float4(finalInscOut, 0.0f);
        uOutZeroRgba[pix]           = float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    uOutTransBase[pix]  = float4(curTrans,   histWeight);
    uOutTransFinal[pix] = float4(finalTrans, histWeight);
    uOutOne[pix]        = float4(1.0f, 1.0f, 1.0f, 1.0f);
}
