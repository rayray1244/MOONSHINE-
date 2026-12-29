// 117143a278e9a631, compute: CS_ScreenSpaceBentConesCheckerboard_d66945e6
// (Screen-Space Bent Cones GTAO checkerboard raymarch + 4-tap bilateral resolve + 4x8 tile temporal stability).
//
// 100% lossless native [WaveSize(32)] [numthreads(8, 8, 1)] promoted HLSL replacement.
//
// Interface (18 root DWORDs total, ZERO t252/t253):
// - b0, space0: UserData (8 dwords): ud[1].z (dword 6) = USER_PROMOTED_SRV_SHIFTS
// - b128..b130, space1: promoted root CBVs (.cbvs: slot1/9, slot1/8, slot0/123)
// - t128, space1: promoted root raw SRV (.srvs: slot1/1 max 84 B; shift 6)
// - t0..t7, space2: contiguous 8-entry 1-DW descriptor-table SRV bundle (.tsrvs)
// - u0..u1, space2: contiguous 2-entry 1-DW descriptor-table UAV bundle (.tuavs)
// - s0..s1, space0: immediate static samplers (s0 point clamp, s1 linear clamp)
//
// Key lossless optimizations vs translated DXIL:
// - Native [WaveSize(32)] [numthreads(8, 8, 1)] with 1-DW contiguous SRV bundle (18 vs 25 root DW).
// - Eliminates all 64-thread LDS atomicrmw contention + eliminates the global UAV-flushing barrier
//   (mode 11 -> removed) by replacing ds_add_u32 with lock-free WaveActiveSum + 2-slot wave combine,
//   cutting barriers from 3 (including 1 AllMemoryBarrier) down to 2 TGSM-only barriers.
// - Eliminates 4 dead LDS zero-writes per thread before the skip branch and shrinks LDS from 1,536 B
//   column-major AoS (4-way bank conflicts) to 1,040 B row-major SoA (zero bank conflicts, zero shifts).
// - Eliminates 22x 7-op AMD v_sin/v_cos turns range-reduction wrappers (~154 ALU/SFU ops) AND replaces
//   18 SFU trig calls in the bent-cone analytical integral with exact Chebyshev / angle-addition identities
//   derived from just 3 sincos calls per slice (16 total SFU trig ops vs 34).
// - Exploits provably bit-exact frac(u + {0,1,2,3}) == u for 8-bit blue-noise jitter and computes
//   each slice's 4 depth UVs on the fly, issuing all 4 SampleLevel fetches per slice in parallel
//   behind projected-normal/acos ALU while holding minimal live registers (reconstructing tile/pixel
//   coords from 1-VGPR gidx in Phase 2/3 and deferring Phase 2/3 uniform loads out of Phase 1).
// - Reuses in-register Tap 0 (zero LDS read + zero duplicate sqrt) in bilateral resolve, replaces
//   4-op med3_i32 clamps with 0/1/2-op bounds, and skips dead tMotionVec loads on skipped lanes.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer CbSsao : register(b128, space1)
{
    uint4 cb128[17];
};

cbuffer CbCam : register(b129, space1)
{
    uint4 cb129[11];
};

cbuffer CbGlobal : register(b130, space1)
{
    uint4 cb130[158];
};

ByteAddressBuffer tDepthParam : register(t128, space1); // slot 1, entry 1 (max 84 B)

Texture2D<float4> tHizDepth    : register(t0, space2); // slot 1, entry 5
Texture2D<float4> tDepth       : register(t1, space2); // slot 0, entry 94
Buffer<float4>    tNoise       : register(t2, space2); // slot 0, entry 48
Texture2D<uint4>  tTileMask    : register(t3, space2); // slot 0, entry 56
Texture2D<float4> tMotionVec   : register(t4, space2); // slot 0, entry 65
Texture2D<float4> tPrevDepth   : register(t5, space2); // slot 1, entry 2
Texture2D<float4> tNormal      : register(t6, space2); // slot 1, entry 3
Texture2D<uint4>  tPrevHistory : register(t7, space2); // slot 1, entry 4

RWTexture2D<float4> uBentConeOut    : register(u0, space2); // slot 1, entry 7
RWTexture2D<float4> uTileHistoryOut : register(u1, space2); // slot 1, entry 6

SamplerState s0 : register(s0, space0); // point clamp
SamplerState s1 : register(s1, space0); // linear clamp

// Row-major SoA LDS (1,040 B total): stride-1 across lx -> zero bank conflicts.
groupshared float gsBx[64];
groupshared float gsBy[64];
groupshared float gsBz[64];
groupshared float gsLinZ[64];
groupshared uint  gsWaveAccum[4]; // [waveId * 2 + bucket], waveId in {0,1}, bucket in {0,1}

static const float FLT_MIN_F     = asfloat(0x00800000u);
static const float HALF_PI       = asfloat(0x3FC90FDBu);
static const float TWO_PI        = asfloat(0x40C90FDBu);
static const float LOG2E         = asfloat(0x3FB8AA3Bu);
static const float ONE_TWELFTH   = asfloat(0x3DAAAAABu);
static const float NEG_TWELFTH   = asfloat(0xBDAAAAABu);
static const float ONE_THIRD     = asfloat(0x3EAAAAABu);
static const float INV_255       = asfloat(0x3B808081u);
static const float TINY_Z        = asfloat(0x3727C5ACu); // 1e-5
static const float BILAT_SLOPE   = asfloat(0xC0D55555u); // -6.6666665

float mul_legacy(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float med3f(float a, float b, float c)
{
    return max(min(a, b), min(max(a, b), c));
}

float fast_rsqrt_quake(float x)
{
    return asfloat(0x5F3759DF - (asint(x) >> 1));
}

float EvalHorizonTap(
    float u,
    float v,
    float rawD,
    float cosBase,
    float zMul,
    float zAddPlus1,
    float linearZ0,
    float invThickness,
    float twoInvProjX,
    float invProjX,
    float twoInvProjY,
    float invProjY,
    float viewPosX,
    float viewPosY,
    float Vx,
    float Vy,
    float Vz)
{
    float rayY   = mad(twoInvProjY, v, -invProjY);
    float rayX   = mad(twoInvProjX, u, -invProjX);
    float invDen = rcp(zAddPlus1 - rawD);
    float zTap   = mul_legacy(zMul, invDen);
    float dz     = mad(zMul, invDen, -linearZ0);
    float dy     = mad(rayY, zTap, -viewPosY);
    float dx     = mad(rayX, zTap, -viewPosX);

    float lenSq  = mad(dz, dz, mad(dx, dx, dy * dy));
    float dotV   = mad(dz, Vz, mad(dx, Vx, dy * Vy));
    float invLen = fast_rsqrt_quake(lenSq);

    float fall   = abs(dz) * invThickness;
    float w      = saturate(fall * fall);
    float cosH   = invLen * dotV;
    return mad(mad(-invLen, dotV, cosBase), w, cosH);
}

struct SliceResult
{
    float vis;
    float bT;
    float bN;
    float pLen;
};

SliceResult EvalSlice(
    float sinPhi,
    float cosPhi,
    float rStep0,
    float rStep1,
    float cx,
    float cy,
    float2 invRes,
    float zMul,
    float zAddPlus1,
    float linearZ0,
    float invThickness,
    float twoInvProjX,
    float invProjX,
    float twoInvProjY,
    float invProjY,
    float viewPosX,
    float viewPosY,
    float Vx,
    float Vy,
    float Vz,
    float vnX,
    float vnY,
    float vnZ_raw)
{
    // Compute 4 tap offsets (only 4 floats) and launch all 4 SampleLevel fetches in parallel.
    float dx0 = round(rStep0 * cosPhi);
    float dy0 = round(rStep0 * sinPhi);
    float dx1 = round(rStep1 * cosPhi);
    float dy1 = round(rStep1 * sinPhi);

    float2 uvP0 = float2(invRes.x * (cx + dx0), invRes.y * (cy + dy0));
    float2 uvP1 = float2(invRes.x * (cx + dx1), invRes.y * (cy + dy1));
    float2 uvN0 = float2(invRes.x * (cx - dx0), invRes.y * (cy - dy0));
    float2 uvN1 = float2(invRes.x * (cx - dx1), invRes.y * (cy - dy1));

    float dP0 = tHizDepth.SampleLevel(s0, uvP0, 0.0f).x;
    float dP1 = tHizDepth.SampleLevel(s0, uvP1, 0.0f).x;
    float dN0 = tHizDepth.SampleLevel(s0, uvN0, 0.0f).x;
    float dN1 = tHizDepth.SampleLevel(s0, uvN1, 0.0f).x;

    // Overlap projected-normal + fast_acos + sincos(n) ALU while the 4 depth fetches are in flight.
    float ox = Vz * cosPhi;
    float oy = sinPhi * Vz;
    float oz = mad(cosPhi, Vy, -(sinPhi * Vx));

    float oDotN  = mad(-vnZ_raw, oz, mad(vnY, oy, vnX * ox));
    float oLenSq = mad(oz, oz, mad(oy, oy, ox * ox));
    float invO   = fast_rsqrt_quake(oLenSq);

    float px = mad(oDotN * ox,  invO, -vnX);
    float py = mad(-(oDotN * oy), invO,  vnY);
    float pz = mad(-(oDotN * oz), invO, -vnZ_raw);

    float sDotV = mad(cosPhi, Vx, sinPhi * Vy);
    float tx    = mad(Vy, -sDotV, sinPhi);
    float ty    = mad(Vx, -sDotV, cosPhi);
    float tz    = -(Vz * sDotV);

    float pDotV  = mad(pz, Vz, mad(py, Vx, px * Vy));
    float pDotT  = mad(tz, pz, mad(ty, py, tx * px));
    float pLenSq = mad(pz, pz, mad(py, py, px * px));
    float pInvL  = rsqrt(pLenSq);
    float pLen   = sqrt(pLenSq);

    float cosN = saturate(mul_legacy(pDotV, pInvL));
    float pAcos = mad(cosN, mad(cosN, mad(asfloat(0xBC996E30u), cosN, asfloat(0x3D981627u)), asfloat(0xBE593484u)), asfloat(0x3FC90DA4u));
    float acosN = sqrt(1.0f - cosN) * pAcos;

    uint  signBits = (asuint(pDotT) & 0x80000000u) | 0x3F800000u;
    float signN    = select(pDotT != 0.0f, asfloat(signBits), 0.0f);
    float nAngle   = signN * acosN;

    float sn, cn;
    sincos(nAngle, sn, cn);

    // cos(n + pi/2) == -sin(n), cos(n - pi/2) == +sin(n)
    float cosBasePos = -sn;
    float cosBaseNeg =  sn;

    // Evaluate all 4 horizon taps.
    float hP0 = EvalHorizonTap(uvP0.x, uvP0.y, dP0, cosBasePos, zMul, zAddPlus1, linearZ0, invThickness,
                               twoInvProjX, invProjX, twoInvProjY, invProjY, viewPosX, viewPosY, Vx, Vy, Vz);
    float hP1 = EvalHorizonTap(uvP1.x, uvP1.y, dP1, cosBasePos, zMul, zAddPlus1, linearZ0, invThickness,
                               twoInvProjX, invProjX, twoInvProjY, invProjY, viewPosX, viewPosY, Vx, Vy, Vz);
    float cPos = max(max(hP0, -1.0f), hP1);

    float hN0 = EvalHorizonTap(uvN0.x, uvN0.y, dN0, cosBaseNeg, zMul, zAddPlus1, linearZ0, invThickness,
                               twoInvProjX, invProjX, twoInvProjY, invProjY, viewPosX, viewPosY, Vx, Vy, Vz);
    float hN1 = EvalHorizonTap(uvN1.x, uvN1.y, dN1, cosBaseNeg, zMul, zAddPlus1, linearZ0, invThickness,
                               twoInvProjX, invProjX, twoInvProjY, invProjY, viewPosX, viewPosY, Vx, Vy, Vz);
    float cNeg = max(max(hN0, -1.0f), hN1);

    // Exact polynomial horizon angles clamped to [-pi/2, +pi/2].
    float polyNeg = mad(asfloat(0xBF32B8B7u), cNeg * cNeg, asfloat(0xBF5F66E8u));
    float h1      = max(-HALF_PI, mad(-polyNeg, cNeg, mad(-signN, acosN, -HALF_PI)));

    float polyPos = mad(asfloat(0xBF32B8B7u), cPos * cPos, asfloat(0xBF5F66E8u));
    float h2      = min( HALF_PI, mad( polyPos, cPos, mad(-signN, acosN,  HALF_PI)));

    // Analytical GTAO bent-cone integral via exact Chebyshev / angle-addition (2 sincos instead of 12 SFU ops!).
    // Stream h1 into (vis1, bT1, bN1) BEFORE h2 so all h1 temporaries + cosN die early (slashes peak VGPRs).
    float s2n = (2.0f * sn) * cn;
    float c2n = mad(2.0f * cn, cn, -1.0f);

    float vis1, bT1, bN1;
    {
        float sh1, ch1;
        sincos(h1, sh1, ch1);
        float sa1  = mad(sh1, c2n,  ch1 * s2n);
        float ca1  = mad(ch1, c2n, -sh1 * s2n);
        float s2h1 = (2.0f * sh1) * ch1;
        float c2h1 = mad(2.0f * ch1, ch1, -1.0f);
        float c2a1 = mad(c2h1, cn, -s2h1 * sn);
        float s3a1 = mad(s2h1, ca1,  c2h1 * sa1);
        float c3a1 = mad(c2h1, ca1, -s2h1 * sa1);

        vis1 = mad(2.0f, cosN, -c2a1);
        bT1  = mad(6.0f, sh1, mad(-3.0f, sa1, mad(16.0f, sn, -s3a1)));
        bN1  = mad(-3.0f, ca1, mad(8.0f, cosN, -c3a1));
    }

    float c2a2, sh2, sa2, ca2, s3a2, c3a2;
    {
        float ch2;
        sincos(h2, sh2, ch2);
        sa2        = mad(sh2, c2n,  ch2 * s2n);
        ca2        = mad(ch2, c2n, -sh2 * s2n);
        float s2h2 = (2.0f * sh2) * ch2;
        float c2h2 = mad(2.0f * ch2, ch2, -1.0f);
        c2a2       = mad(c2h2, cn, -s2h2 * sn);
        s3a2       = mad(s2h2, ca2,  c2h2 * sa2);
        c3a2       = mad(c2h2, ca2, -s2h2 * sa2);
    }

    float aSum = (h1 + nAngle) + (h2 + nAngle);

    SliceResult res;
    res.vis  = mad(2.0f * aSum, sn, vis1 - c2a2);
    res.bT   = ONE_TWELFTH * mad(6.0f, sh2, mad(-3.0f, sa2, bT1 - s3a2));
    res.bN   = NEG_TWELFTH * mad(-3.0f, ca2, bN1 - c3a2);
    res.pLen = pLen;
    return res;
}

void AccumBilateralNeighbor(
    uint  ldsIdx,
    float linearZ1,
    float maxLinearZ,
    inout float  wSum,
    inout float3 dirSum,
    inout float  aoSum,
    inout float  minAo,
    inout float  maxAo)
{
    float tapZ = gsLinZ[ldsIdx];
    if (maxLinearZ > tapZ)
    {
        float3 b      = float3(gsBx[ldsIdx], gsBy[ldsIdx], gsBz[ldsIdx]);
        float relDiff = abs(tapZ - linearZ1) * rcp(max(TINY_Z, tapZ));
        float w       = saturate(mad(BILAT_SLOPE, relDiff, 1.0f));
        float lenSq   = mad(b.z, b.z, mad(b.y, b.y, b.x * b.x));
        float invL    = rsqrt(lenSq);
        float len     = sqrt(lenSq);
        wSum  += w;
        dirSum = mad(w * b, invL, dirSum);
        aoSum  = mad(len, w, aoSum);
        minAo  = min(minAo, len);
        maxAo  = max(maxAo, len);
    }
}

[WaveSize(32)]
[numthreads(8, 8, 1)]
void main(
    uint2 gid  : SV_GroupID,
    uint  gidx : SV_GroupIndex)
{
    // Minimal uniform preamble: only load values needed in Phase 0/1 to minimize peak live VGPRs.
    uint   shift      = WaveReadLaneFirst((ud[1].z & 3u) << 2u);
    float2 invRes     = asfloat(cb128[1].zw);
    float2 zParam     = asfloat(tDepthParam.Load2(shift + 8u));
    float  zAddPlus1  = zParam.y + 1.0f;
    float2 depthScale = asfloat(tDepthParam.Load2(shift + 68u));

    float linearZ0;
    bool  skip;
    {
        uint lx    = gidx & 7u;
        uint ly    = gidx >> 3u;
        uint pixY0 = gid.y * 8u + ly;
        uint pixX0 = ((gid.x * 8u + lx) << 1u) | (ly & 1u);

        uint depthX0 = uint(depthScale.x * (invRes.x * float(pixX0)));
        uint depthY0 = uint(depthScale.y * (invRes.y * float(pixY0)));

        float absDepth0 = abs(tDepth.Load(int3(depthX0, depthY0, 0)).x);
        linearZ0        = mul_legacy(zParam.x, rcp(zAddPlus1 - absDepth0));

        skip = (absDepth0 == 0.0f);
        if (!skip && (cb130[157].z != 0u) && (cb130[157].w != 0u))
        {
            skip = (tTileMask.Load(int3(depthX0 >> 4u, depthY0 >> 4u, 0)).x != 0u);
        }
    }

    float3 bent0 = float3(0.0f, 0.0f, 0.0f);

    // Phase 1: Screen-space bent-cone GTAO raymarch (2 slices x 4 taps).
    // Only (gidx, linearZ0, skip) + uniform handles/scalars cross into Phase 1.
    if (!skip)
    {
        uint lx    = gidx & 7u;
        uint ly    = gidx >> 3u;
        uint pixY  = gid.y * 8u + ly;
        uint pixX0 = ((gid.x * 8u + lx) << 1u) | (ly & 1u);

        uint frameIdx = cb128[2].z;
        uint noiseIdx = (pixX0 & 127u) | ((pixY << 7u) & 16256u) | ((frameIdx << 14u) & 114688u);

        // Launch GBuffer normal + blue-noise LUT loads early to overlap with tanh/view-ray math.
        float4 rawN      = tNormal.Load(int3(pixX0, pixY, 0));
        uint   noiseWord = asuint(tNoise[noiseIdx].x);

        float d    = min(10.0f, asfloat(0x3CA3D70Au) * linearZ0);
        float ePos = exp2( LOG2E * d);
        float eNeg = exp2(-LOG2E * d);
        float th   = saturate((ePos - eNeg) * rcp(ePos + eNeg));
        float th2  = th * th;

        float invThickness = mul_legacy(asfloat(cb128[15].w), rcp(linearZ0));

        float invProjY    = rcp(asfloat(cb129[5].y));
        float invProjX    = rcp(asfloat(cb129[4].x));
        float twoInvProjY = invProjY + invProjY;
        float twoInvProjX = invProjX + invProjX;

        float cx       = float(pixX0) + 0.5f;
        float cy       = float(pixY)  + 0.5f;
        float viewPosX = mad(invRes.x * cx, twoInvProjX, -invProjX) * linearZ0;
        float viewPosY = mad(twoInvProjY, invRes.y * cy, -invProjY) * linearZ0;

        float vLenSq  = mad(linearZ0, linearZ0, mad(viewPosY, viewPosY, viewPosX * viewPosX));
        float invVLen = rsqrt(max(vLenSq, FLT_MIN_F));
        float Vy      = invVLen * (-viewPosY);
        float Vx      = invVLen * (-viewPosX);
        float Vz      = (-linearZ0) * invVLen;

        // Decode 24-bit octahedral world normal + 1-bit radius-mode flag in alpha bit 7.
        uint nR = uint(255.0f * rawN.x);
        uint nG = uint(255.0f * rawN.y);
        uint nB = uint(255.0f * rawN.z);
        uint nA = uint(255.0f * rawN.w);

        uint  packed24 = (nB << 16u) | (nG << 8u) | nR;
        float octX     = mad(asfloat(0x3A000801u), float(packed24 & 4095u), -1.0f);
        float octY     = mad(asfloat(0x3A000801u), float((packed24 >> 12u) & 4095u), -1.0f);
        float octZ     = (1.0f - abs(octX)) - abs(octY);
        float fold     = saturate(-octZ);
        float nx       = octX + select(octX >= 0.0f, -fold, fold);
        float ny       = octY + select(octY >= 0.0f, -fold, fold);
        float invN     = rsqrt(max(mad(octZ, octZ, mad(nx, nx, ny * ny)), FLT_MIN_F));
        float3 worldN  = float3(nx, ny, octZ) * invN;

        float3 row8  = asfloat(cb129[8].xyz);
        float3 row9  = asfloat(cb129[9].xyz);
        float3 row10 = asfloat(cb129[10].xyz);
        float vnY     = mad(row8.z,  worldN.z, mad(row8.y,  worldN.y,  row8.x  * worldN.x));
        float vnX     = mad(row9.z,  worldN.z, mad(row9.y,  worldN.y,  row9.x  * worldN.x));
        float vnZ_raw = mad(row10.z, worldN.z, mad(row10.y, worldN.y,  row10.x * worldN.x));

        float rBase    = asfloat(cb128[12].y);
        float rScale   = select(((nA >> 7u) & 1u) != 0u, asfloat(cb128[12].w), asfloat(cb128[12].z));
        float rClamped = med3f(rBase * rScale, 1.0f, asfloat(cb128[13].x));
        float radius   = mad(th2, mad(rBase, rScale, -rClamped), rClamped);

        // Exact dyadic blue-noise step radii (frac(u + {0,1,2,3}) == u identically for all 256 byte values).
        float uStep  = (float((noiseWord >> 8u) & 255u) + 0.5f) * 3.90625e-3f;
        float s0     = uStep * 0.5f;
        float s1     = (uStep + 1.0f) * 0.5f;
        float rStep0 = mad(s0 * s0, radius, asfloat(0x3FA66666u));
        float rStep1 = mad(s1 * s1, radius, asfloat(0x3FA66666u));

        float bn0 = float(noiseWord & 255u) + 0.5f;
        float sinPhi1, cosPhi1;
        sincos(mad(asfloat(0x3BC90FDBu), bn0, HALF_PI), sinPhi1, cosPhi1);

        // Evaluate Slice 1 BEFORE computing sinPhi0/cosPhi0 (keeps 2 fewer VGPRs live across Slice 1).
        SliceResult sl1 = EvalSlice(
            sinPhi1, cosPhi1, rStep0, rStep1, cx, cy, invRes,
            zParam.x, zAddPlus1, linearZ0, invThickness,
            twoInvProjX, invProjX, twoInvProjY, invProjY, viewPosX, viewPosY,
            Vx, Vy, Vz, vnX, vnY, vnZ_raw);

        float sinPhi0, cosPhi0;
        sincos((bn0 * 9.765625e-4f) * TWO_PI, sinPhi0, cosPhi0);

        SliceResult sl0 = EvalSlice(
            sinPhi0, cosPhi0, rStep0, rStep1, cx, cy, invRes,
            zParam.x, zAddPlus1, linearZ0, invThickness,
            twoInvProjX, invProjX, twoInvProjY, invProjY, viewPosX, viewPosY,
            Vx, Vy, Vz, vnX, vnY, vnZ_raw);

        // Rotate local slice bent vectors into view space and weight-combine both slices.
        float vxySq   = mad(Vy, Vy, Vx * Vx);
        float invVxy  = rsqrt(max(vxySq, FLT_MIN_F));
        float vxyLen  = sqrt(vxySq);
        float u0      = Vy * invVxy;
        float u1      = (-Vx) * invVxy;
        float onePVz  = Vz + 1.0f;
        bool  vzGtNeg = (Vz > -1.0f);

        float m00 = select(vzGtNeg, mad(u0 * u0, onePVz, -Vz), 1.0f);
        float m11 = select(vzGtNeg, mad(u1 * u1, onePVz, -Vz), 1.0f);
        float m01 = select(vzGtNeg, (u0 * onePVz) * u1,        0.0f);
        float m02 = select(vzGtNeg, vxyLen * u1,               0.0f);
        float m12 = select(vzGtNeg, u0 * vxyLen,               0.0f);
        float m22 = min(-Vz, 1.0f);

        float w1 = mad(asfloat(0x3E19999Au), 1.0f - sl1.pLen, sl1.pLen);
        float w0 = mad(asfloat(0x3E19999Au), 1.0f - sl0.pLen, sl0.pLen);

        float bx1 = sl1.bT * cosPhi1;
        float by1 = sl1.bT * sinPhi1;
        float bx0 = sl0.bT * cosPhi0;
        float by0 = sl0.bT * sinPhi0;

        float accX = mad(w1, mad(sl1.bN,  m02, mad(by1, m01, bx1 * m00)),
                         w0 * mad(sl0.bN,  m02, mad(by0, m01, bx0 * m00)));
        float accY = mad(w0, mad(sl0.bN, -m12, mad(by0, m11, bx0 * m01)),
                         w1 * mad(sl1.bN, -m12, mad(by1, m11, bx1 * m01)));
        float accZ = mad(w0, mad(sl0.bN,  m22, mad(by0, m12, bx0 * (-m02))),
                         w1 * mad(sl1.bN,  m22, mad(by1, m12, bx1 * (-m02))));

        float totalVis = max(asfloat(0x3C23D70Au), 0.125f * mad(sl1.vis, w1, sl0.vis * w0));

        // Transform view-space bent normal back to world space and scale by totalVis.
        float3 c0 = asfloat(cb129[0].xyz);
        float3 c1 = asfloat(cb129[1].xyz);
        float3 c2 = asfloat(cb129[2].xyz);
        float worldBx = mad(-c0.z, accZ, mad(c0.x, accX, -(c0.y * accY)));
        float worldBy = mad(-c1.z, accZ, mad(c1.x, accX, -(c1.y * accY)));
        float worldBz = mad(-c2.z, accZ, mad(c2.x, accX, -(c2.y * accY)));

        float invWB = rsqrt(mad(worldBz, worldBz, mad(worldBx, worldBx, worldBy * worldBy)));
        bent0 = float3(
            mul_legacy(worldBx * totalVis, invWB),
            mul_legacy(worldBy * totalVis, invWB),
            mul_legacy(worldBz * totalVis, invWB)
        );
    }

    // Store checkerboard half-res results in row-major SoA LDS.
    gsBx[gidx]   = bent0.x;
    gsBy[gidx]   = bent0.y;
    gsBz[gidx]   = bent0.z;
    gsLinZ[gidx] = linearZ0;

    GroupMemoryBarrierWithGroupSync();

    // Reconstruct tile/pixel coordinates from 1-VGPR gidx + uniform gid after Phase 1.
    uint lx    = gidx & 7u;
    uint ly    = gidx >> 3u;
    uint halfX = gid.x * 8u + lx;
    uint pixY  = gid.y * 8u + ly;
    uint pixX0 = (halfX << 1u) | (ly & 1u);
    uint pixX1 = pixX0 ^ 1u;

    // Phase 2: 4-tap bilateral checkerboard resolve for partner pixel pixX1.
    float  ao0Sq = mad(bent0.z, bent0.z, mad(bent0.y, bent0.y, bent0.x * bent0.x));
    float  ao0   = sqrt(ao0Sq);
    float  minAo = ao0;
    float  maxAo = ao0;
    float3 bent1 = bent0;

    float maxLinearZ = asfloat(tDepthParam.Load(shift + 56u));

    if (!skip)
    {
        uint  depthX1   = uint(depthScale.x * (invRes.x * float(pixX1)));
        uint  depthY1   = uint(depthScale.y * (invRes.y * float(pixY)));
        float rawDepth1 = tDepth.Load(int3(depthX1, depthY1, 0)).x;
        float linearZ1  = mul_legacy(zParam.x, rcp(zAddPlus1 - abs(rawDepth1)));

        float  wSum   = 0.0f;
        float3 dirSum = float3(0.0f, 0.0f, 0.0f);
        float  aoSum  = 0.0f;

        // Tap 0: self (in registers, zero LDS reads, zero duplicate sqrt).
        if (maxLinearZ > linearZ0)
        {
            float relDiff = abs(linearZ0 - linearZ1) * rcp(max(TINY_Z, linearZ0));
            float w0      = saturate(mad(BILAT_SLOPE, relDiff, 1.0f));
            float invL0   = rsqrt(ao0Sq);
            wSum   = w0;
            dirSum = float3(
                mul_legacy(w0 * bent0.x, invL0),
                mul_legacy(w0 * bent0.y, invL0),
                mul_legacy(w0 * bent0.z, invL0)
            );
            aoSum  = ao0 * w0;
        }

        // Taps 1..3: horizontal partner, down, up (clamped to 8x8 tile).
        int  dx   = select((ly & 1u) == 0u, 1, -1);
        uint idx1 = ly * 8u + uint(clamp(int(lx) + dx, 0, 7));
        uint idx2 = min(ly + 1u, 7u) * 8u + lx;
        uint idx3 = uint(max(int(ly) - 1, 0)) * 8u + lx;

        AccumBilateralNeighbor(idx1, linearZ1, maxLinearZ, wSum, dirSum, aoSum, minAo, maxAo);
        AccumBilateralNeighbor(idx2, linearZ1, maxLinearZ, wSum, dirSum, aoSum, minAo, maxAo);
        AccumBilateralNeighbor(idx3, linearZ1, maxLinearZ, wSum, dirSum, aoSum, minAo, maxAo);

        if (wSum > 0.0f)
        {
            float  invW   = rcp(wSum);
            float3 avgDir = float3(
                mul_legacy(dirSum.x, invW),
                mul_legacy(dirSum.y, invW),
                mul_legacy(dirSum.z, invW)
            );
            float avgAo     = mul_legacy(aoSum, invW);
            float invDirLen = rsqrt(mad(avgDir.z, avgDir.z, mad(avgDir.x, avgDir.x, avgDir.y * avgDir.y)));
            bent1 = float3(
                mul_legacy(avgAo * avgDir.x, invDirLen),
                mul_legacy(avgAo * avgDir.y, invDirLen),
                mul_legacy(avgAo * avgDir.z, invDirLen)
            );
        }
    }

    // Write both pixels of the checkerboard pair.
    uBentConeOut[uint2(pixX0, pixY)] = float4(mad(bent0, 0.5f, 0.5f), 0.0f);
    uBentConeOut[uint2(pixX1, pixY)] = float4(mad(bent1, 0.5f, 0.5f), 0.0f);

    // Phase 3: Temporal history consistency check (skips dead tMotionVec fetch when skip or disabled).
    float temporalVal = 1.0f;
    if (!skip && (cb128[2].x != 0u))
    {
        float2 mv      = tMotionVec.Load(int3(pixX0, pixY, 0)).xy;
        float2 prevPos = float2(float(pixX0) + 0.5f, float(pixY) + 0.5f) + mv;
        int2   prevPix = int2(prevPos);
        float2 resWH   = asfloat(cb128[1].xy);

        if (((prevPix.x | prevPix.y) >= 0) && (float(prevPix.x) < resWH.x) && (float(prevPix.y) < resWH.y))
        {
            float2 prevUvScale = asfloat(tDepthParam.Load2(shift + 76u));
            float2 prevUv      = prevUvScale * prevPos;
            float4 absPrevZ = abs(tPrevDepth.GatherRed(s1, prevUv));
            float  zBias    = asfloat(cb128[16].w);

            float4 diff0 = absPrevZ - linearZ0;
            float4 diff1 = diff0 + zBias;

            float maxErr0 = max(max(abs(diff0.x), abs(diff0.y)), max(abs(diff0.z), abs(diff0.w)));
            float maxErr1 = max(max(abs(diff1.x), abs(diff1.y)), max(abs(diff1.z), abs(diff1.w)));
            float invZ0   = rcp(max(TINY_Z, linearZ0));

            if (min(maxErr0 * invZ0, maxErr1 * invZ0) < 0.125f)
            {
                if (all(absPrevZ < maxLinearZ))
                {
                    uint  histRaw     = tPrevHistory.Load(int3(prevPix, 0)).x;
                    float histBitsF   = float((histRaw >> 4u) & 3u);
                    float histAo      = ONE_THIRD * histBitsF;
                    float clampedHist = clamp(histAo, minAo, maxAo);

                    float lo       = asfloat(cb128[11].w);
                    float hi       = asfloat(cb128[11].z);
                    float invRange = rcp(hi - lo);
                    invRange       = select(isinf(invRange), abs(invRange), invRange);

                    float diffAo = abs(mad(ONE_THIRD, histBitsF, -clampedHist)) - lo;
                    temporalVal  = saturate(mul_legacy(diffAo, invRange));
                }
            }
        }
    }

    // Lock-free Wave32 tile reduction for the two 4x8 sub-tiles (zero LDS atomics, 1 TGSM barrier).
    uint bucket  = lx >> 2u;
    uint contrib = select(!skip && (temporalVal >= 0.0f), 0x00FF0000u | uint(255.0f * temporalVal), 0u);

    uint waveSum0 = WaveActiveSum(select(bucket == 0u, contrib, 0u));
    uint waveSum1 = WaveActiveSum(select(bucket == 1u, contrib, 0u));

    if (WaveIsFirstLane())
    {
        uint waveId = gidx >> 5u;
        gsWaveAccum[waveId * 2u + 0u] = waveSum0;
        gsWaveAccum[waveId * 2u + 1u] = waveSum1;
    }

    GroupMemoryBarrierWithGroupSync();

    if (((lx & 3u) == 0u) && (ly == 0u))
    {
        float outVal = temporalVal;
        if (!skip)
        {
            uint  total = gsWaveAccum[bucket] + gsWaveAccum[2u + bucket];
            float denom = INV_255 * float(total >> 16u);
            float numer = INV_255 * float(total & 0xFFFFu);
            outVal = select(denom > 0.0f, mul_legacy(numer, rcp(denom)), 1.0f);
        }
        uint2 tileCoord = uint2((halfX >> 2u) & 0x1FFFFFFFu, pixY >> 3u);
        uTileHistoryOut[tileCoord] = float4(saturate(outVal), linearZ0, 0.0f, 0.0f);
    }
}
