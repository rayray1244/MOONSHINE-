// 2f03a2df10503cef, compute: CS_DepthProcessingHBO_59d77dff
// Full-res depth linearization & material bias, signed depth writeout, half/quarter depth mip
// chain, 8x8 tile linear-Z min/max/extremum-coord/material-flag reductions, clipmap 2x2x2 voxel
// occupancy marking, and 16x16 wetness/puddle/material classification atomic-OR mask.
//
// Interface (100% promoted, ZERO t252 / t245 / t253 / ResourceDescriptorHeap, 18 root dwords):
// - b0, space0: UserData (8 dwords = uint4[2]):
//     ud[1].z (dword 6) = USER_PROMOTED_SRV_SHIFTS:
//       bits [1:0]   = t128 (slot 0 entry 24)
//       bits [3:2]   = t129 (slot 1 entry 0)
//       bits [31:30] = t0 space2 (slot 0 entry 22, raw table SRV)
// - b128, b129, space1: 2 native root CBVs (.cbvs)
// - t128, t129, space1: 2 native root raw SRVs (.srvs, shift 6)
// - t0..t5, space2: 6 descriptor-table SRVs in 1-DWORD promoted_bundle (.tsrvs; t0 raw)
// - u0..u9, space2: 10 descriptor-table UAVs in 1-DWORD promoted_uav_bundle (.tuavs; u9 tex2du
//   promotes former t245/t252/ResourceDescriptorHeap atomic-OR texture (1, 6))
// - s0, s1, space0: 2 immediate static samplers (s0 point clamp, s1 linear clamp)
//
// Lossless optimizations vs translated Wave64->Wave32 DXIL (19 barriers, 560 B LDS, 129 LDS atomics):
// - Native [WaveSize(32)] [numthreads(64, 1, 1)] with 2x2 Morton quad lane ordering:
//   * Eliminates Wave64->Wave32 fake lane-id atomic init, 18 of 19 GroupMemoryBarrierWithGroupSync
//     barriers (19 -> 1 single barrier total!), and ALL 129 LDS atomics (129 -> 0!).
//   * Quarter-res 2x2 min-depth reduction (u5) runs in-register via native QuadReadAcrossX/Y
//     with exact bit-level umin(0x7F7FFFFF) semantics (0 LDS, 0 barriers, 0 atomics).
//   * All 9 group-wide reductions (orFlags, andFlags, minLinZ, maxLinZ, maxNzLinZ, hasNz,
//     minPack, maxPack, atomicMask) use native Wave32 WaveActive* intrinsics and share ONE
//     72-byte groupshared handoff + ONE barrier (560 B -> 72 B LDS).
// - Eliminates t252/t245/ResourceDescriptorHeap by promoting (1, 6) to u9 (RWTexture2D<uint>).
// - Aggressive live-range scheduling to slash peak VGPRs for max Blackwell Wave32 occupancy:
//   * Fuses per-sample linearZ + material bias + signed depth store (u1), eliminating simultaneous
//     denom/bias/delta lifetimes across samples.
//   * Emits u1/u3/u5/u8 and Wave32 reductions to g_wave BEFORE wetness, and executes the single
//     barrier + tile stores (u2/u4/u6/u7/u9) BEFORE clipmap voxel marking (u0), so clipmap runs
//     with only (worldPos, ray) live and waves retire independently without a trailing barrier.
//   * Hoists uniform loads (t128[308], t0[504], t0[524], t0[1836]); merges 3 overlapping t129
//     loads into 9 contiguous dwords; folds 8 voxel corners into 1 compact loop (1 rsqrt + 1
//     bufferStore); skips no-op atomic-OR 0; uses HLSL 2021 branchless i1 `and()`/`or()`.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer CbPuddleOrigin : register(b128, space1)
{
    uint4 cb128[13]; // reads cb128[12].xy (offset 0xc0)
};

cbuffer CbDepthParams : register(b129, space1)
{
    uint4 cb129[1]; // reads cb129[0].xyzw (offset 0x00)
};

ByteAddressBuffer biasBuf : register(t128, space1); // slot 0 entry 24 (shift bits [1:0], 312 B)
ByteAddressBuffer camBuf  : register(t129, space1); // slot 1 entry 0  (shift bits [3:2], 60 B)

ByteAddressBuffer envBuf    : register(t0, space2); // slot 0 entry 22 (raw, shift bits [31:30])
Texture2D<float4> gbAuxTex  : register(t1, space2); // slot 0 entry 125
Texture2D<float4> gbMetaTex : register(t2, space2); // slot 0 entry 54
Texture2D<float4> gbMatTex  : register(t3, space2); // slot 0 entry 73
Texture2D<float4> depthTex  : register(t4, space2); // slot 0 entry 110
Texture2D<float4> puddleTex : register(t5, space2); // slot 1 entry 1

RWBuffer<float4>    outVoxelBuf        : register(u0, space2); // slot 0 entry 169
RWTexture2D<float4> outSignedDepth     : register(u1, space2); // slot 1 entry 10
RWTexture2D<float4> outTileMinMaxLinZ  : register(u2, space2); // slot 1 entry 2
RWTexture2D<float4> outMinDepthHalf    : register(u3, space2); // slot 1 entry 3
RWTexture2D<float4> outTileFlags       : register(u4, space2); // slot 1 entry 4
RWTexture2D<float4> outMinDepthQuarter : register(u5, space2); // slot 1 entry 5
RWTexture2D<float4> outTileMaxNzLinZ   : register(u6, space2); // slot 1 entry 7
RWTexture2D<float4> outTilePackedCoord : register(u7, space2); // slot 1 entry 8
RWTexture2D<float4> outMaxLinZHalf     : register(u8, space2); // slot 1 entry 9
RWTexture2D<uint>   outTileMaskU32     : register(u9, space2); // slot 1 entry 6 (promoted atomic-OR)

SamplerState s0 : register(s0, space0); // point clamp
SamplerState s1 : register(s1, space0); // linear clamp

static const uint  VOXEL_MAX_INDEX  = 134217727u;
static const float BIAS_QUAD_SCALE  = asfloat(0x40384a12u); // 2.87952089f
static const float PUDDLE_BIAS      = asfloat(0xbdcccccdU); // -0.1f
static const float PUDDLE_SCALE     = asfloat(0x3f8e38e4u); // 1.11111116f
static const float WET_BASE_TOP     = asfloat(0x3ef7c491u); // 0.48392156f
static const float WET_SUB_BIAS     = asfloat(0xbca3d70au); // -0.02f
static const float WET_THRESH       = asfloat(0x3ca3d70au); // +0.02f
static const float WET_DIFF_EPS     = asfloat(0x3a83126fu); // 0.001f
static const float WET_NEG_SCALE    = asfloat(0x3f829cbcu); // 1.02040815f
static const float FLT_MIN_VAL      = asfloat(0x00800000u); // 1.17549435e-38f

// Single 72-byte wave-handoff buffer (2 waves x 9 scalars; ZERO LDS atomics, 1 barrier total).
// Slots per wave:
//   [0]=orFlags, [1]=andFlags, [2]=minLinZ, [3]=maxLinZ, [4]=maxNzLinZ,
//   [5]=hasNz, [6]=minPack, [7]=maxPack, [8]=atomicMask
groupshared uint g_wave[2][9];

// Matches GFX10 v_mul_legacy_f32(a, b): 0 * inf/NaN -> 0.
float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

bool is_special_mat(uint matId)
{
    return or((matId - 21u) < 2u, matId == 29u);
}

// Fuses depth linearization, material bias, biased raw depth reconstruction, and full-res u1 store.
float process_depth_sample(
    uint2 coord, float dRaw, uint meta, uint matId, float auxR,
    float biasScale, float projA, float projB1,
    out float outLinZ)
{
    const float denom = projB1 - dRaw;
    float linZ = select(projA == 0.0f, 0.0f, projA * rcp(denom));

    const uint m2 = meta & 3u;
    const uint m3 = meta & 7u;
    const bool matOk  = or(or(m2 == 0u, m3 == 2u), and(m2 == 1u, !is_special_mat(matId)));
    const bool doBias = and(matOk, abs(dRaw) > 0.0f);

    float dAdj = dRaw;
    if (doBias)
    {
        float s     = mad(auxR, 2.0f, -1.0f);
        float q     = (BIAS_QUAD_SCALE * abs(s)) * s;
        float delta = biasScale * q;
        linZ = mad(-q, biasScale, linZ);

        float numA = mad(delta, -denom, projA);
        float numB = projA * denom;
        dAdj = mad(rcp(numA), -numB, projB1);
    }
    const bool negSign = or(matId == 6u, and(matId == 5u, m3 == 3u));
    outSignedDepth[coord] = select(negSign, -dAdj, dAdj).xxxx;
    outLinZ = linZ;
    return dAdj;
}

void encode_tile_flags(uint meta, out uint orF, out uint andF)
{
    const uint m2  = meta & 3u;
    const uint m3  = meta & 7u;
    const bool is7 = (m3 == 7u);
    const uint f   = ((meta >> 1u) & 4u)
                   | select(is7, 2u, 0u)
                   | select(m2 == 1u, 1u, 0u)
                   | select(m3 == 3u, 8u, 0u);
    orF  = f;
    andF = select(is7, 45u, f);
}

uint eval_wet_sample(
    float dRaw, uint meta, uint matId, float auxGi,
    float wetVal, float wetScale)
{
    float posScore = 0.0f;
    float negScore = 0.0f;
    bool  diffFlag = false;

    if (dRaw > 0.0f)
    {
        float posA    = saturate(auxGi);
        float t1      = posA + WET_SUB_BIAS;
        float baseWet = saturate(legacy_mul(t1, wetScale));

        bool applyPuddle = and((meta & 8u) == 0u, or((meta & 64u) == 0u, (meta & 71u) == 67u));
        float negA       = saturate(-auxGi);
        float fade       = saturate(mad(-10.0f, posA, 1.0f));
        float m          = max(negA, wetVal);
        float pudAux     = clamp(mad(-fade, m, posA), -1.0f, 1.0f);
        float adjAux     = select(applyPuddle, pudAux, auxGi);
        float t2         = saturate(adjAux) + WET_SUB_BIAS;
        float pudScore   = saturate(legacy_mul(t2, wetScale));
        posScore         = select(applyPuddle, pudScore, baseWet);

        float negAdj = saturate(-adjAux);
        float tNeg   = negAdj + WET_SUB_BIAS;
        negScore     = saturate(WET_NEG_SCALE * tNeg);
        diffFlag     = abs(baseWet - posScore) > WET_DIFF_EPS;
    }

    const bool isSpec1 = and((meta & 3u) == 1u, is_special_mat(matId));
    posScore = select(isSpec1, 0.0f, posScore);
    negScore = select(isSpec1, 0.0f, negScore);

    return select(isSpec1, 16u, 0u)
         | select(matId != 0u, 32u, 0u)
         | select(posScore > WET_THRESH, 1u, 0u)
         | select(or(diffFlag, negScore > WET_THRESH), 4u, 0u);
}

[WaveSize(32)]
[numthreads(64, 1, 1)]
void main(uint3 gid : SV_GroupID, uint tid : SV_GroupIndex)
{
    // 1. 2x2 Morton quad mapping inside the 8x8 half-res threadgroup:
    //    - Wave 0 (tid 0..31): rows y=0..3, cols x=0..7
    //    - Wave 1 (tid 32..63): rows y=4..7, cols x=0..7
    //    - Every 2x2 quad (lanes 4q..4q+3) is an exact 2x2 half-res block for quarter-res u5.
    const uint lx = (((tid >> 2u) & 3u) << 1u) | (tid & 1u);
    const uint ly = ((tid >> 4u) << 1u)        | ((tid >> 1u) & 1u);
    const uint waveIdx = tid >> 5u;

    const uint2 pixHalf    = (gid.xy << 3u) + uint2(lx, ly);
    const uint2 pixFullEv  = pixHalf << 1u;
    const uint2 pixFullOdd = pixFullEv | 1u;

    const uint   shifts      = ud[1].z;
    const uint   b128        = (shifts & 3u) << 2u;
    const uint   b129        = shifts & 12u;
    const uint   bT0         = (shifts >> 28u) & 12u;

    const float4 depthParams = asfloat(cb129[0]);
    const float2 gatherUV    = float2(pixFullOdd) * depthParams.xy;
    const float  projA       = depthParams.z;
    const float  projB1      = depthParams.w + 1.0f;

    // 2. Four 2x2 point-clamp texture gathers at full-res block center + uniform scalar biasScale.
    const float4 dRaw      = depthTex.GatherRed(s0, gatherUV);
    const uint4  gMeta     = asuint(gbMetaTex.GatherGreen(s0, gatherUV));
    const float4 gMatA     = gbMatTex.GatherAlpha(s0, gatherUV);
    const float4 gAuxR     = gbAuxTex.GatherRed(s0, gatherUV);
    const float  biasScale = asfloat(biasBuf.Load(b128 + 308u));

    const uint matId0 = (uint)(255.0f * gMatA.x) & 31u;
    const uint matId1 = (uint)(255.0f * gMatA.y) & 31u;
    const uint matId2 = (uint)(255.0f * gMatA.z) & 31u;
    const uint matId3 = (uint)(255.0f * gMatA.w) & 31u;

    // 3. Fused depth linearization, material bias, full-res signed depth (u1), half/quarter mips (u3/u5/u8),
    //    and Wave32 tile reductions -> g_wave[waveIdx][0..7]. All depth/bias temps die here!
    float selLinZ;
    {
        float4 linZ;
        float dMin4 = 10000000.0f;
        dMin4 = min(dMin4, process_depth_sample(uint2(pixFullEv.x,  pixFullOdd.y), dRaw.x, gMeta.x, matId0, gAuxR.x, biasScale, projA, projB1, linZ.x));
        dMin4 = min(dMin4, process_depth_sample(uint2(pixFullOdd.x, pixFullOdd.y), dRaw.y, gMeta.y, matId1, gAuxR.y, biasScale, projA, projB1, linZ.y));
        dMin4 = min(dMin4, process_depth_sample(uint2(pixFullOdd.x, pixFullEv.y),  dRaw.z, gMeta.z, matId2, gAuxR.z, biasScale, projA, projB1, linZ.z));
        dMin4 = min(dMin4, process_depth_sample(uint2(pixFullEv.x,  pixFullEv.y),  dRaw.w, gMeta.w, matId3, gAuxR.w, biasScale, projA, projB1, linZ.w));

        outMinDepthHalf[pixHalf] = dMin4.xxxx;

        // Exact bit-level 2x2 umin reduction via hardware QuadReadAcrossX/Y (0 LDS, 0 barriers, 0 atomics).
        uint qMinU = min(asuint(dMin4), 0x7F7FFFFFu);
        qMinU = min(qMinU, QuadReadAcrossX(qMinU));
        qMinU = min(qMinU, QuadReadAcrossY(qMinU));
        if ((tid & 3u) == 0u)
        {
            outMinDepthQuarter[pixHalf >> 1u] = asfloat(qMinU).xxxx;
        }

        const float minLinZ4 = min(linZ.x, min(min(linZ.y, linZ.z), linZ.w));
        const float maxLinZ4 = max(linZ.x, max(max(linZ.y, linZ.z), linZ.w));
        outMaxLinZHalf[pixHalf] = maxLinZ4.xxxx;

        const bool checker = (((pixHalf.x ^ pixHalf.y) & 1u) == 0u);
        selLinZ = select(checker, maxLinZ4, minLinZ4);

        uint or0, and0, or1, and1, or2, and2, or3, and3;
        encode_tile_flags(gMeta.x, or0, and0);
        encode_tile_flags(gMeta.y, or1, and1);
        encode_tile_flags(gMeta.z, or2, and2);
        encode_tile_flags(gMeta.w, or3, and3);

        const uint orFlags4  = (or0 | or1) | (or2 | or3);
        const uint andFlags4 = (and0 & and1) & (and2 & and3);

        const bool z0 = (dRaw.x == 0.0f);
        const bool z1 = (dRaw.y == 0.0f);
        const bool z2 = (dRaw.z == 0.0f);
        const bool z3 = (dRaw.w == 0.0f);

        const float maxNzLinZ4 = max(
            select(z0, 0.0f, linZ.x),
            max(max(select(z1, 0.0f, linZ.y), select(z2, 0.0f, linZ.z)), select(z3, 0.0f, linZ.w)));

        const uint baseXY = ((pixFullEv.x & 14u) << 8u) | (pixFullEv.y & 14u);
        const uint pk0 = baseXY | 1u   | ((uint)asuint16(float16_t(linZ.x)) << 16u);
        const uint pk1 = baseXY | 257u | ((uint)asuint16(float16_t(linZ.y)) << 16u);
        const uint pk2 = baseXY | 256u | ((uint)asuint16(float16_t(linZ.z)) << 16u);
        const uint pk3 = baseXY        | ((uint)asuint16(float16_t(linZ.w)) << 16u);

        const uint minPack4 = min(
            min(min(select(z0, 0xFFFFFFFFu, pk0), select(z1, 0xFFFFFFFFu, pk1)), select(z2, 0xFFFFFFFFu, pk2)),
            select(abs(dRaw.w) > 0.0f, pk3, 0xFFFFFFFFu));
        const uint maxPack4 = max(
            max(max(select(z0, 0u, pk0), select(z1, 0u, pk1)), select(z2, 0u, pk2)),
            select(z3, 0u, pk3));

        const uint  wOrFlags  = WaveActiveBitOr(orFlags4);
        const uint  wAndFlags = WaveActiveBitAnd(andFlags4);
        const float wMinLinZ  = WaveActiveMin(minLinZ4);
        const float wMaxLinZ  = WaveActiveMax(maxLinZ4);
        const float wMaxNzZ   = WaveActiveMax(maxNzLinZ4);
        const uint  wHasNz    = select(WaveActiveAnyTrue(!and(and(z0, z1), and(z2, z3))), 1u, 0u);
        const uint  wMinPack  = WaveActiveMin(minPack4);
        const uint  wMaxPack  = WaveActiveMax(maxPack4);

        if (WaveIsFirstLane())
        {
            g_wave[waveIdx][0] = wOrFlags;
            g_wave[waveIdx][1] = wAndFlags;
            g_wave[waveIdx][2] = asuint(wMinLinZ);
            g_wave[waveIdx][3] = asuint(wMaxLinZ);
            g_wave[waveIdx][4] = asuint(wMaxNzZ);
            g_wave[waveIdx][5] = wHasNz;
            g_wave[waveIdx][6] = wMinPack;
            g_wave[waveIdx][7] = wMaxPack;
        }
    }

    // 4. Reconstruct view ray & checkerboard world position from t129 (9 contiguous floats).
    float3 ray;
    float3 worldPos;
    {
        const float4 c0 = asfloat(camBuf.Load4(b129 + 16u)); // offsets 16, 20, 24, 28
        const float4 c1 = asfloat(camBuf.Load4(b129 + 32u)); // offsets 32, 36, 40, 44
        const float  c2 = asfloat(camBuf.Load(b129 + 48u));  // offset  48

        const float ndcX = mad(gatherUV.x,  2.0f, -1.0f);
        const float ndcY = mad(gatherUV.y, -2.0f,  1.0f);
        ray = float3(
            mad(c0.x, ndcX, mad(ndcY, c0.y, c0.z)),
            mad(c0.w, ndcX, mad(ndcY, c1.x, c1.y)),
            mad(c1.z, ndcX, mad(ndcY, c1.w, c2)));
        worldPos = ray * selLinZ;
    }

    // 5. Wetness / puddle / material classification mask -> g_wave[waveIdx][8].
    //    dRaw, gMeta, matIds, gatherUV all die at the end of this block!
    {
        uint localMask = 0u;
        const bool enterMask = !and(and(dRaw.x <= 0.0f, dRaw.y <= 0.0f), and(dRaw.z <= 0.0f, dRaw.w <= 0.0f));
        if (enterMask)
        {
            const float4 auxG = gbAuxTex.GatherGreen(s0, gatherUV);

            float wetVal = 0.0f;
            const bool wantPuddle = ((gMeta.x & 72u) == 0u);
            if (WaveActiveAnyTrue(wantPuddle))
            {
                const uint3 puddleInfo = envBuf.Load3(bT0 + 524u);
                if (((puddleInfo.z >> 12u) & 1u) != 0u)
                {
                    if (wantPuddle)
                    {
                        const float2 puddleOrigin = asfloat(cb128[12].xy);
                        const float2 relPos = worldPos.xy - puddleOrigin;
                        const float2 puddleUV = float2(
                            mad(f16tof32(puddleInfo.x >> 16u),    relPos.x, f16tof32(puddleInfo.y >> 16u)),
                            mad(f16tof32(puddleInfo.x & 0xFFFFu), relPos.y, f16tof32(puddleInfo.y & 0xFFFFu)));
                        const float4 pSamp = puddleTex.SampleLevel(s1, puddleUV, 0.0f);
                        const float  w     = saturate(PUDDLE_SCALE * (pSamp.y + PUDDLE_BIAS));
                        wetVal = select((gMeta.x & 7u) == 4u, w * pSamp.z, w);
                    }
                }
            }

            float wetScale = 0.0f;
            const bool anyPosD = or(or(dRaw.x > 0.0f, dRaw.y > 0.0f), or(dRaw.z > 0.0f, dRaw.w > 0.0f));
            if (WaveActiveAnyTrue(anyPosD))
            {
                const uint  wetWord = envBuf.Load(bT0 + 504u);
                const float wetDen  = WET_BASE_TOP - f16tof32(wetWord >> 16u);
                const float wetRcp  = rcp(wetDen);
                wetScale = select(isinf(wetRcp), abs(wetRcp), wetRcp);
            }

            localMask  = eval_wet_sample(dRaw.x, gMeta.x, matId0, auxG.x, wetVal, wetScale);
            localMask |= eval_wet_sample(dRaw.y, gMeta.y, matId1, auxG.y, wetVal, wetScale);
            localMask |= eval_wet_sample(dRaw.z, gMeta.z, matId2, auxG.z, wetVal, wetScale);
            localMask |= eval_wet_sample(dRaw.w, gMeta.w, matId3, auxG.w, wetVal, wetScale);
        }

        const uint wAtomMask = WaveActiveBitOr(localMask);
        if (WaveIsFirstLane())
        {
            g_wave[waveIdx][8] = wAtomMask;
        }
    }

    // 6. Single threadgroup barrier + Thread 0 tile outputs (u2, u4, u6, u7, u9).
    //    Executed BEFORE clipmap voxel marking so Wave 0/1 finish clipmap independently with minimal VGPRs!
    GroupMemoryBarrierWithGroupSync();

    if (tid == 0u)
    {
        const uint  tileOrFlags  = g_wave[0][0] | g_wave[1][0];
        const uint  tileAndFlags = g_wave[0][1] & g_wave[1][1];
        const float tileMinLinZ  = min(asfloat(g_wave[0][2]), asfloat(g_wave[1][2]));
        const float tileMaxLinZ  = max(asfloat(g_wave[0][3]), asfloat(g_wave[1][3]));
        const float tileMaxNzZ   = max(asfloat(g_wave[0][4]), asfloat(g_wave[1][4]));
        const bool  tileHasNz    = ((g_wave[0][5] | g_wave[1][5]) != 0u);
        const uint  tileMinPack  = min(g_wave[0][6], g_wave[1][6]);
        const uint  tileMaxPack  = max(g_wave[0][7], g_wave[1][7]);
        const uint  tileAtomMask = g_wave[0][8] | g_wave[1][8];

        outTileMinMaxLinZ[gid.xy] = float4(tileMinLinZ, tileMaxLinZ, 0.0f, 0.0f);

        const float outU6 = tileHasNz ? tileMaxNzZ : asfloat(camBuf.Load(b129 + 56u));
        outTileMaxNzLinZ[gid.xy] = outU6.xxxx;

        const uint packedCoords = (tileMinPack << 16u) | (tileMaxPack & 0xFFFFu);
        outTilePackedCoord[gid.xy] = asfloat(packedCoords).xxxx;

        const uint lowFlags  = select((tileAndFlags & 32u) != 0u, 2u, tileAndFlags & 15u);
        const uint tileFlags = ((tileOrFlags & 15u) << 4u) | lowFlags;
        outTileFlags[gid.xy] = asfloat(tileFlags).xxxx;

        if (tileAtomMask != 0u)
        {
            const uint2 maskCoord = uint2((pixHalf.x >> 4u) & 0x07FFFFFFu, (pixHalf.y >> 4u) & 0x07FFFFFFu);
            InterlockedOr(outTileMaskU32[maskCoord], tileAtomMask);
        }
    }

    // 7. Clipmap cascade lookup & compact 2x2x2 front-facing voxel marking (u0).
    //    Only (worldPos, ray, bT0) are live here!
    {
        uint casc = 0u;
        float4 cP0 = asfloat(envBuf.Load4(bT0 + 1200u));
        float  cZ0 = asfloat(envBuf.Load(bT0 + 1292u));
        float3 clipP = float3(
            mad(cP0.w, worldPos.x, cP0.x),
            mad(cP0.w, worldPos.y, cP0.y),
            mad(cZ0,   worldPos.z, cP0.z));
        bool outOfBounds = or(or(abs(clipP.x) > 1.0f, abs(clipP.y) > 1.0f), abs(clipP.z) > 1.0f);

        if (WaveActiveAnyTrue(outOfBounds))
        {
            const uint cascCount = envBuf.Load(bT0 + 1836u);
            if (cascCount > 1u)
            {
                const uint maxCasc = cascCount - 1u;
                const uint maxOff  = 2147483584u - bT0;
                bool capped = false;
                [loop]
                for (uint iter = 0u; iter < 4096u; ++iter)
                {
                    if (or(!outOfBounds, !(maxCasc > casc)))
                        break;
                    casc += 1u;
                    uint stride = casc << 4u;
                    float4 cP = asfloat(envBuf.Load4(min(stride + 1200u, maxOff) + bT0));
                    float  cZ = asfloat(envBuf.Load(min(stride + 1292u, maxOff) + bT0));
                    clipP = float3(
                        mad(cP.w, worldPos.x, cP.x),
                        mad(cP.w, worldPos.y, cP.y),
                        mad(cZ,   worldPos.z, cP.z));
                    outOfBounds = or(or(abs(clipP.x) > 1.0f, abs(clipP.y) > 1.0f), abs(clipP.z) > 1.0f);
                    if (iter == 4095u)
                        capped = true;
                }
                if (capped)
                    outOfBounds = true;
            }
        }

        if (!outOfBounds)
        {
            const uint2 gridDims = envBuf.Load2(bT0 + 1032u);
            const uint  dimXY    = gridDims.x;
            const uint  dimZ     = gridDims.y;
            const float fDimXY   = (float)dimXY;
            const float fDimZ    = (float)dimZ;

            const float3 uvw = mad(clipP, 0.5f, 0.5f);
            const int ix = (int)mad(fDimXY, uvw.x, -0.5f);
            const int iy = (int)mad(fDimXY, uvw.y, -0.5f);
            const int iz = (int)mad(fDimZ,  uvw.z, -0.5f);

            const uint xOk = select(and((uint)ix < dimXY, ix >= 0), 1u, 0u)
                           | select(and((uint)(ix + 1) < dimXY, (ix + 1) >= 0), 2u, 0u);
            const uint yOk = select(and((uint)iy < dimXY, iy >= 0), 1u, 0u)
                           | select(and((uint)(iy + 1) < dimXY, (iy + 1) >= 0), 2u, 0u);
            const uint zOk = select(and((uint)iz < dimZ,  iz >= 0), 1u, 0u)
                           | select(and((uint)(iz + 1) < dimZ,  (iz + 1) >= 0), 2u, 0u);

            if (and(and(xOk != 0u, yOk != 0u), zOk != 0u))
            {
                const float rayLenSq   = mad(ray.z, ray.z, mad(ray.x, ray.x, ray.y * ray.y));
                const float invRLen    = rsqrt(max(rayLenSq, FLT_MIN_VAL));
                const float3 negRayDir = -(ray * invRLen);

                const float offXBase = mad(-fDimXY, uvw.x, 0.5f);
                const float offYBase = mad(-fDimXY, uvw.y, 0.5f);
                const float offZBase = mad(-fDimZ,  uvw.z, 0.5f);

                const uint cascU    = (uint)(float)casc;
                const uint baseCasc = ((dimXY * cascU) * dimXY) * dimZ;

                [loop]
                for (uint k = 0u; k < 8u; ++k)
                {
                    const uint dx = k >> 2u;
                    const uint dy = (k >> 1u) & 1u;
                    const uint dz = k & 1u;
                    if (((xOk >> dx) & (yOk >> dy) & (zOk >> dz) & 1u) != 0u)
                    {
                        const int   cx   = ix + (int)dx;
                        const int   cy   = iy + (int)dy;
                        const int   cz   = iz + (int)dz;
                        const float offX = offXBase + (float)cx;
                        const float offY = offYBase + (float)cy;
                        const float offZ = offZBase + (float)cz;

                        const float d2 = mad(offZ, offZ, mad(offX, offX, offY * offY));
                        const float rl = rsqrt(max(d2, FLT_MIN_VAL));
                        const float nx = rl * offX;
                        const float ny = rl * offY;
                        const float nz = rl * offZ;
                        const float facing = saturate(mad(nz, negRayDir.z, mad(negRayDir.x, nx, negRayDir.y * ny)));
                        if (facing > 0.0f)
                        {
                            const uint idx = ((uint)cz + baseCasc + (uint)cy * dimZ) + ((uint)cx * dimZ) * dimXY;
                            outVoxelBuf[min(idx, VOXEL_MAX_INDEX)] = asfloat(2u).xxxx;
                        }
                    }
                }
            }
        }
    }
}
