// 15c34c906ac8b908, pixel: PSSpotLightAtmosphericVolumetric_8de23ce6
// Atmospheric volumetric spotlight raymarch: ray-cone & ray-sphere clipping, atmospheric LUT /
// 4-layer clouds / ground fog / rain / height fog / tiled local volumetric fog grid evaluation,
// 6-step importance-biased Henyey-Greenstein scattering with split-water accumulation, froxel
// scatter atomic injection, and reprojection velocity output.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 32 root DW vs 37 stock):
//   - b0, space0:       UserData (12 DW, ud[0u + zeroRow].x = shift 0 with #2811 opaque row-zero guard)
//   - b128..b132, sp1:  5 native root CBVs (.cbvs, 10 DW) with static constant-bank indexing
//   - t128..t131, sp1:  4 native root raw SRVs (.srvs, 8 DW; shift bits [7:0])
//   - t0..t17, space2:  18 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - u0..u2,  space2:  3 contiguous descriptor-table UAVs in 1-DW promoted_uav_bundle (.tuavs, 1 DW)
//   - s0..s5,  space0:  6 immediate static samplers (0 DW)
//   - ResourceDescriptorHeap[NonUniformResourceIndex(min(idx & 0x07FFFFFFu, TITLE_LIMIT))]: cookie/flicker
//
// Key lossless optimizations vs translated GFX10->DXIL (2,885 IR lines, 2,359 insts, 183 PHIs, 37 DW):
//   1. Eliminates the dead 2nd segment of the outer interval loop and 40 dead interval-merge ops
//      (seg1 is provably [+FLT_MAX, -FLT_MAX], never passes tEnd > max(0, tStart)), returning
//      (0,0,0,1)/(0,0,0,1)/(0,0,0,0) immediately when the view ray misses the cone/sphere or is
//      occluded behind scene depth — skipping all atmosphere, cloud, fog, and raymarch work.
//   2. Hoists loop-invariant light color unpacking, projection/flicker cookie lookup & bindless
//      texture samples (using SampleLevel(..., 0) since UVs depend solely on nointerpolation
//      TEXCOORD2), cookie bitangent cross product, clip-plane test flag, step-bias reciprocal, and
//      incremental step fraction out of the 6-step raymarch loop (eliminating up to 6x redundant
//      bufAtmCfg/bufCookieTbl/bindless texture fetches per pixel!).
//   3. Promotes the 3 froxel atomic UAVs (slot 1 entries 12/13/14) to u0..u2 space2 (.tuavs),
//      completely eliminating t252 and per-step heap handle creation.
//   4. Coalesces 12 fragmented bufSpotLights loads into 3 Load4s before early-out (+ deferred Load4/3
//      only on surviving rays) and 4 overlapping bufFrustum loads into 2 Load4s + 1 Load2.
//   5. Deduplicates 5 repeated cbFogVol row loads inside the local fog-volume loop (13 -> 7/8 loads)
//      and shares a single helper for the 4 identical cloud-layer density evaluations.
//   6. Replaces the 41-entry @code table + 64-bit integer jitter index with a 2-op bitfield lookup.

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer CbFogVol : register(b128, space1) { uint4 cbFogVol[4096]; }; // (0, 173)
cbuffer CbAtm    : register(b129, space1) { uint4 cbAtm[212];     }; // (0, 177)
cbuffer CbCam    : register(b130, space1) { uint4 cbCam[30];      }; // (1,  16)
cbuffer CbScat   : register(b131, space1) { uint4 cbScat[15];     }; // (0, 171)
cbuffer CbLight  : register(b132, space1) { uint4 cbLight[1];     }; // (1,  20)

// Native promoted root raw SRVs (.srvs, space1; shift bits [7:0] in ud[0].x).
ByteAddressBuffer bufAtmCfg  : register(t128, space1); // (0, 22)  608 B, shift [1:0]
ByteAddressBuffer bufFrustum : register(t129, space1); // (1,  2)   56 B, shift [3:2]
ByteAddressBuffer bufFrame   : register(t130, space1); // (0, 24) 1760 B, shift [5:4]
ByteAddressBuffer bufExp     : register(t131, space1); // (0, 21)   16 B, shift [7:6]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 18 contiguous = 1 DW bundle).
// Raw table SRVs t0..t1 pack 2-bit shifts at bits [31:28] of ud[0].x.
ByteAddressBuffer      bufCookieTbl         : register(t0,  space2); // (0,  25) raw, shift [31:30]
ByteAddressBuffer      bufSpotLights        : register(t1,  space2); // (1,   1) raw, shift [29:28]
Buffer<float4>         bufFogVolColor       : register(t2,  space2); // (0,  19)
Texture3D<float4>      texFogVolNoise       : register(t3,  space2); // (0,  80)
Texture3D<uint4>       texFogVolGrid        : register(t4,  space2); // (0, 105)
Texture2D<float4>      texCookieMaskDefault : register(t5,  space2); // (0,  85)
Texture2D<float4>      texCookieColDefault  : register(t6,  space2); // (0, 138)
Texture2DArray<float4> texCookieArray       : register(t7,  space2); // (1,   8)
Texture3D<float4>      texCloudNoise        : register(t8,  space2); // (0,  62)
Texture2D<float4>      texAtmLut            : register(t9,  space2); // (0,  71)
Texture2D<float4>      texGroundFogMap      : register(t10, space2); // (0,  63)
Texture3D<float4>      texCloudMap          : register(t11, space2); // (0,  66)
Texture2D<float4>      texRainMap           : register(t12, space2); // (0,  70)
Texture2D<float4>      texMaxDepthTile      : register(t13, space2); // (0,  96)
Texture3D<float4>      texTransmittanceVol  : register(t14, space2); // (1,   5)
Texture2DArray<float4> texBlueNoise         : register(t15, space2); // (0, 137)
Texture2D<float4>      texQuarterDepth      : register(t16, space2); // (1,   6)
Texture2D<float4>      texWaterDepth        : register(t17, space2); // (1,  10)

// Native promoted descriptor-table UAVs (.tuavs, space2; 3 contiguous = 1 DW bundle).
RWTexture2D<uint>      uavSliceMax          : register(u0,  space2); // (1,  12)
RWTexture3D<uint>      uavFroxelScatter     : register(u1,  space2); // (1,  13)
RWTexture2D<uint>      uavSliceMin          : register(u2,  space2); // (1,  14)

// Static immediate samplers (space0, 0 DW).
SamplerState sLinearClampMipPt : register(s0, space0); // 0x00000092, 0x00c00000, 0x14500000
SamplerState sLinearWrapBorder : register(s1, space0); // 0x00000180, 0x00c00000, 0x14500000
SamplerState sTrilinearWrap    : register(s2, space0); // 0x00000000, 0x00c00000, 0x18500000
SamplerState sTrilinearBorder  : register(s3, space0); // 0x000001b6, 0x00c00000, 0x18500000
SamplerState sLinearWrapMipPt  : register(s4, space0); // 0x00000000, 0x00c00000, 0x14500000
SamplerState sTrilinearClamp   : register(s5, space0); // 0x00000092, 0x00c00000, 0x18500000

static const uint  RAW_CLAMP   = 2147483584u;
static const float FLT_MIN_NRM = asfloat(0x00800000u); // 1.17549435e-38
static const float FLT_MAX_VAL = asfloat(0x7f7fffffu);
static const float RCP_255     = asfloat(0x3b808081u); // 1.0 / 255.0
static const float RCP_4PI     = asfloat(0x3da2f983u); // 1.0 / (4 * pi)
static const float NEG_LOG2E   = asfloat(0xbfb8aa3bu); // -log2(e)
static const float ONE_SIXTH   = asfloat(0x3e2aaaabu); // 1.0 / 6.0

struct PsIn
{
    float4 pos : SV_Position;
    float4 tc1 : TEXCOORD1;
    nointerpolation uint tc2 : TEXCOORD2;
};

struct PsOut
{
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
};

uint srv_bias(uint sw, uint idx)   { return ((sw >> (idx << 1u)) & 3u) << 2u; }
uint tsrv_bias(uint sw, uint treg) { return ((sw >> (30u - (treg << 1u))) & 3u) << 2u; }

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float rcp_pos_inf(float x)
{
    float r = rcp(x);
    return select(isinf(r), abs(r), r);
}

float med3(float a, float b, float c)
{
    return max(min(a, b), min(max(a, b), c));
}

float frac_gcn(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3f7fffffu), f);
}

float eval_cloud_layer(
    float coverage,
    float cloudT,
    float4 cNoise, // (n0x, n0y, n1x, n1y)
    float4 r0, float4 r1, float4 r2, float4 r3, float4 r4,
    float4 c149)
{
    float hFrac = saturate(mad(cloudT, r2.w, r2.z));
    float dCov  = saturate(r2.x * coverage);
    float dBase = mad(r4.w - r3.w, coverage, r3.w);
    float dAmp  = mad(r1.w - r0.w, hFrac, r0.w) * dCov;
    float nW0   = mad(r1.x - r0.x, hFrac, r0.x);
    float nW1   = mad(r1.y - r0.y, hFrac, r0.y);
    float nTerm0 = mad(r4.x, cNoise.y, r3.x * cNoise.x);
    float nTerm1 = mad(r4.y, cNoise.w, r3.y * cNoise.z);
    float rawD  = max(0.0f, dAmp * mad(nTerm0, nW0, mad(nTerm1, nW1, dBase)));
    float edge  = saturate(mad(abs(coverage - rawD), c149.y, c149.x));
    float scale = mad(c149.w - c149.z, edge, c149.z);
    return max(0.0f, scale * rawD);
}

PsOut empty_out()
{
    PsOut o;
    o.target0 = float4(0.0f, 0.0f, 0.0f, 1.0f);
    o.target1 = float4(0.0f, 0.0f, 0.0f, 1.0f);
    o.target2 = float4(0.0f, 0.0f, 0.0f, 0.0f);
    return o;
}

PsOut main(PsIn inp)
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow   = WaveReadLaneFirst(asuint(inp.pos.w)) >> 31u;
    uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);

    uint px = uint(inp.pos.x);
    uint py = uint(inp.pos.y);

    uint s129 = srv_bias(shiftWord, 1u);
    uint ts1  = tsrv_bias(shiftWord, 1u);
    uint max1 = RAW_CLAMP - ts1;

    // =========================================================================
    // 1. RAY RECONSTRUCTION & SPOTLIGHT CONE + SPHERE INTERSECTION
    // =========================================================================
    float2 qDepth        = texQuarterDepth.Load(int3(px, py, 0)).xy;
    uint   subIdx        = uint(qDepth.x);
    float  sceneLinDepth = qDepth.y;

    uint fullX = ((subIdx - 1u) <= 1u) ? ((px << 1u) | 1u) : (px << 1u);
    uint fullY = ((subIdx - 2u) <= 1u) ? ((py << 1u) | 1u) : (py << 1u);

    float2 invRes = asfloat(cbAtm[27].xy);
    float2 uv     = (float2(fullX, fullY) + 0.5f) * invRes;
    float  ndcX   = mad(uv.x,  2.0f, -1.0f);
    float  ndcY   = mad(uv.y, -2.0f,  1.0f);

    // Coalesce bufFrustum bytes 16..55 into 2 Load4s + 1 Load2 (replaces 4 overlapping loads).
    float4 f0 = asfloat(bufFrustum.Load4(16u + s129));
    float4 f1 = asfloat(bufFrustum.Load4(32u + s129));
    float2 f2 = asfloat(bufFrustum.Load2(48u + s129));

    float3 rayVec = float3(
        mad(f0.x, ndcX, mad(ndcY, f0.y, f0.z)),
        mad(f0.w, ndcX, mad(ndcY, f1.x, f1.y)),
        mad(f1.z, ndcX, mad(ndcY, f1.w, f2.x)));
    float  invRayLen = rsqrt(max(mad(rayVec.z, rayVec.z, mad(rayVec.x, rayVec.x, rayVec.y * rayVec.y)), FLT_MIN_NRM));
    float3 rayDir    = rayVec * invRayLen;

    uint lightIdx  = cbLight[0].x + inp.tc2;
    uint lightBase = lightIdx * 92u;

    // 3 coalesced Load4s before early exit; rest deferred past ray-volume intersection culling.
    float4 l0  = asfloat(bufSpotLights.Load4(min(lightBase,       max1) + ts1)); // pos.xyz, radius
    uint4  l16 = bufSpotLights.Load4(        min(lightBase + 16u, max1) + ts1);  // dir.xyz, packedIds
    float4 l44 = asfloat(bufSpotLights.Load4(min(lightBase + 44u, max1) + ts1)); // cosOuter, sinOuter, invCosDiff, intensity
    float3 lDir = asfloat(l16.xyz);

    // Exact chunk-relative double-subtract origin -> light vector.
    uint4  c13    = cbCam[13];
    float  chunkX = float(int(c13.w << 16u) >> 16);
    float  chunkY = float(int(c13.w) >> 16);
    float  tX     = trunc(0.03125f * l0.x);
    float  tY     = trunc(0.03125f * l0.y);
    float  dx0    = l0.x - asfloat(c13.x);
    float  dy0    = l0.y - asfloat(c13.y);
    float  dz0    = l0.z - asfloat(c13.z);
    float  offX   = tX - chunkX;
    float  offY   = tY - chunkY;

    float3 toLight0 = float3(
        mad(32.0f, offX, mad(-32.0f, tX, dx0)),
        mad(32.0f, offY, mad(-32.0f, tY, dy0)),
        dz0);

    float  tanOuter = legacy_mul(l44.y, rcp(l44.x));
    float  invTan   = rcp(tanOuter);
    float  maxLen   = max(0.0f, legacy_mul(invTan, asfloat(0x7f800000u)));
    float  absRad   = abs(l0.w);
    float  coneLen  = min(absRad, maxLen);

    float3 coneAxis   = lDir * coneLen;
    float  coneBaseR  = coneLen * tanOuter;
    float  coneLen2   = coneLen * coneLen;
    float  origDist2  = mad(toLight0.z, toLight0.z, mad(toLight0.y, toLight0.y, toLight0.x * toLight0.x));
    float  origProj   = mad(-toLight0.z, coneAxis.z, mad(-toLight0.x, coneAxis.x, -(toLight0.y * coneAxis.y)));
    float  cos2Axis   = legacy_mul(coneLen2, rcp(mad(coneBaseR, coneBaseR, coneLen2)));
    float  rayDotAxis = mad(coneAxis.z, rayDir.z, mad(coneAxis.x, rayDir.x, coneAxis.y * rayDir.y));
    float  origDotRay = mad(-toLight0.z, rayDir.z, mad(-toLight0.x, rayDir.x, -(toLight0.y * rayDir.y)));

    float  invOP2 = rcp(origProj * origProj);
    float  kLen2  = legacy_mul(coneLen2,   invOP2);
    float  kRayA  = legacy_mul(rayDotAxis, invOP2);
    float  kOrigP = legacy_mul(origProj,   invOP2);

    float  qc   = mad(kLen2 * origDist2, cos2Axis, -1.0f);
    float  qa   = mad(cos2Axis, kLen2, -(kRayA * rayDotAxis));
    float  qb   = mad(kLen2 * origDotRay, cos2Axis, -(kOrigP * rayDotAxis));
    float  disc = mad(qb, qb, -(qc * qa));

    if ((disc + asfloat(0x3dcccccdu)) <= 0.0f)
        return empty_out();

    // Cone cap intersection.
    float3 capToCam = mad(-coneLen, lDir, -toLight0);
    float  capDist  = mad(capToCam.z, coneAxis.z, mad(capToCam.x, coneAxis.x, capToCam.y * coneAxis.y));
    float3 capDiff  = mad(rayDotAxis, capToCam, -(capDist * rayDir));
    float  capR2    = (coneBaseR * rayDotAxis) * (coneBaseR * rayDotAxis);
    bool   inCap    = mad(capDiff.z, capDiff.z, mad(capDiff.x, capDiff.x, capDiff.y * capDiff.y)) < capR2;
    float  tCap     = legacy_mul(-capDist, rcp(rayDotAxis));

    float  tMin = select(inCap, min(FLT_MAX_VAL, tCap),   FLT_MAX_VAL);
    float  tMax = select(inCap, max(-FLT_MAX_VAL, tCap), -FLT_MAX_VAL);

    // Cone side intersections (branchless select).
    float sqD   = sqrt(max(0.0f, disc));
    float invQa = rcp(qa);
    float t0    = legacy_mul(-qb - sqD, invQa);
    float t1    = legacy_mul(sqD - qb,  invQa);
    float p0    = mad(t0, rayDotAxis, origProj);
    float p1    = mad(t1, rayDotAxis, origProj);

    bool hit0 = and(p0 + asfloat(0x3dcccccdu) >= 0.0f, p0 <= coneLen2);
    tMin = select(hit0, min(tMin, t0), tMin);
    tMax = select(hit0, max(tMax, t0), tMax);

    bool hit1 = and(p1 + asfloat(0x3dcccccdu) >= 0.0f, p1 <= coneLen2);
    tMin = select(hit1, min(tMin, t1), tMin);
    tMax = select(hit1, max(tMax, t1), tMax);

    // Bounding sphere intersection.
    float sDisc = mad(absRad, absRad, mad(origDotRay, origDotRay, -origDist2));
    float sqS   = sqrt(sDisc);
    float sMin  = select(sDisc > 0.0f, -origDotRay - sqS,  FLT_MAX_VAL);
    float sMax  = select(sDisc > 0.0f,  sqS - origDotRay, -FLT_MAX_VAL);

    float tStart = max(tMin, sMin);
    float tEnd   = min(tMax, sMax);

    float3 camFwd    = asfloat(cbCam[10].xyz);
    float  rayCosZ   = mad(-camFwd.z, rayDir.z, mad(-camFwd.x, rayDir.x, -(camFwd.y * rayDir.y)));
    float  t0Clamped = max(0.0f, tStart);
    float  zStart    = rayCosZ * t0Clamped;

    // Early out when the ray misses the clipped cone or starts behind scene geometry.
    if (!and(tEnd > t0Clamped, zStart <= sceneLinDepth))
        return empty_out();

    // =========================================================================
    // 2. ATMOSPHERE, CLOUDS, GROUND FOG, HEIGHT FOG, RAIN & LOCAL FOG VOLUMES
    // =========================================================================
    uint s128 = srv_bias(shiftWord, 0u);
    uint s130 = srv_bias(shiftWord, 2u);

    float  tSpan = tEnd - t0Clamped;
    float  zSpan = rayCosZ * tSpan;
    float  zMid  = min(sceneLinDepth, mad(0.5f, zSpan, zStart));

    uint2  tileCoord = uint2(uv * asfloat(cbFogVol[0].zw));
    float  tileDepth = texMaxDepthTile.Load(int3(tileCoord.x, tileCoord.y, 0)).y;

    float3 worldOff  = asfloat(cbCam[12].xyz);
    float3 midView   = rayVec * zMid;
    float3 midRel    = float3(
        mad(zMid, rayVec.x, -worldOff.x),
        mad(zMid, rayVec.y, -worldOff.y),
        mad(zMid, rayVec.z, -worldOff.z));

    float  planetR   = asfloat(cbAtm[145].z);
    float4 atmCfg592 = asfloat(bufAtmCfg.Load4(592u + s128));
    float  pX        = midRel.x - atmCfg592.z;
    float  pY        = midRel.y - atmCfg592.w;
    float  pZ        = planetR + midRel.z;
    float  rPlanet   = sqrt(mad(pZ, pZ, mad(pX, pX, pY * pY)));
    float  alt       = rPlanet - planetR;

    float  cloudBase = asfloat(cbAtm[62].x);
    float  cloudInvH = asfloat(cbAtm[62].z);
    float  cloudT    = saturate((alt - cloudBase) * cloudInvH);

    float  farClip   = f2.y;
    float2 fogZRange = asfloat(cbFogVol[1].xy);
    float  fogMaxZ   = med3(tileDepth, farClip, fogZRange.y);

    float3 scat11 = asfloat(cbScat[11].yzw);
    float2 scat12 = asfloat(cbScat[12].xy);
    float3 scat14 = asfloat(cbScat[14].xyz);

    float  sT = saturate(scat14.x * zMid);
    float  sA = scat11.z * (scat11.y - sT);
    float  sCurve = (scat11.y > sT)
        ? legacy_mul(scat11.y * sT, rcp(sA + sT))
        : mad((sT - 1.0f) * (1.0f - scat11.y), rcp((asfloat(0x3f800008u) - sT) - sA), 1.0f);
    float  sCurveSat = saturate(sCurve);
    float  rWeight   = saturate(mad(rPlanet, scat14.y, scat14.z));
    float  atmScale  = mad(scat12.y - scat12.x, rWeight, scat12.x) * mad(scat11.x - 1.0f, sCurveSat, 1.0f);

    float  lutU    = exp2(0.5f * log2(saturate(asfloat(0x3983126fu) * alt)));
    float3 lutScat = texAtmLut.SampleLevel(sLinearClampMipPt, float2(lutU, 0.375f), 0.0f).rgb * atmScale;
    float3 lutExt  = texAtmLut.SampleLevel(sLinearClampMipPt, float2(lutU, 0.625f), 0.0f).rgb * atmScale;

    float  maxLutScat = max(lutScat.r, max(lutScat.g, lutScat.b));
    float2 atmPhaseG  = asfloat(cbAtm[72].xy);
    float  phaseGNum  = atmPhaseG.x * maxLutScat;

    // 4-layer volumetric clouds.
    float  cloudUVScale = asfloat(cbAtm[63].x);
    float3 cloudScat    = float3(0.0f, 0.0f, 0.0f);
    float3 ext          = lutExt;
    float  maxScatSum   = maxLutScat;

    if (cloudT > 0.0f && cloudT < 1.0f)
    {
        float4 cMap = texCloudMap.SampleLevel(
            sLinearWrapBorder,
            float3(mad(cloudUVScale, midRel.x, 0.5f), mad(cloudUVScale, midRel.y, 0.5f), cloudT),
            0.0f);

        float cloudDens = 0.0f;
        if (any(cMap > 0.0f))
        {
            float2 cFreq = asfloat(cbAtm[150].xy);
            float3 cOff0 = asfloat(cbAtm[123].xyz);
            float3 cOff1 = asfloat(cbAtm[124].xyz);
            float2 n0 = mad(texCloudNoise.SampleLevel(sTrilinearWrap, mad(cFreq.x, midRel, cOff0), 0.0f).xy, 2.0f, -1.0f);
            float2 n1 = mad(texCloudNoise.SampleLevel(sTrilinearWrap, mad(cFreq.y, midRel, cOff1), 0.0f).xy, 2.0f, -1.0f);
            float4 cNoise = float4(n0, n1);

            float4 cCov = cMap * saturate(32.0f * cloudT);
            float4 c149 = asfloat(cbAtm[149]);

            if (cCov.x > 0.0f)
                cloudDens = eval_cloud_layer(cCov.x, cloudT, cNoise,
                    asfloat(cbAtm[186]), asfloat(cbAtm[187]), asfloat(cbAtm[188]), asfloat(cbAtm[189]), asfloat(cbAtm[190]), c149);
            if (cCov.y > 0.0f)
                cloudDens = max(cloudDens, eval_cloud_layer(cCov.y, cloudT, cNoise,
                    asfloat(cbAtm[193]), asfloat(cbAtm[194]), asfloat(cbAtm[195]), asfloat(cbAtm[196]), asfloat(cbAtm[197]), c149));
            if (cCov.z > 0.0f)
                cloudDens = max(cloudDens, eval_cloud_layer(cCov.z, cloudT, cNoise,
                    asfloat(cbAtm[200]), asfloat(cbAtm[201]), asfloat(cbAtm[202]), asfloat(cbAtm[203]), asfloat(cbAtm[204]), c149));
            if (cCov.w > 0.0f)
                cloudDens = max(cloudDens, eval_cloud_layer(cCov.w, cloudT, cNoise,
                    asfloat(cbAtm[207]), asfloat(cbAtm[208]), asfloat(cbAtm[209]), asfloat(cbAtm[210]), asfloat(cbAtm[211]), c149));
        }

        cloudDens   = saturate(cloudDens);
        cloudScat   = asfloat(cbAtm[53].xyz) * cloudDens;
        ext         = mad(asfloat(cbAtm[59].xyz), cloudDens, lutExt);
        maxScatSum  = maxLutScat + max(cloudScat.r, max(cloudScat.g, cloudScat.b));
    }

    // Ground fog map.
    float3 fogScat = float3(0.0f, 0.0f, 0.0f);
    float  fogMax  = 0.0f;
    float  groundFogMaxZ = asfloat(bufFrame.Load(1756u + s130));
    if (groundFogMaxZ > midRel.z)
    {
        float2 gfScale = asfloat(cbAtm[33].xy);
        float2 gfOff   = asfloat(cbAtm[34].xy);
        float2 gfUV    = float2(mad(gfScale.x, midRel.x, gfOff.x),
                                mad(-gfScale.y, midRel.y, 1.0f - gfOff.y));
        float3 gfTex   = texGroundFogMap.SampleLevel(sTrilinearBorder, gfUV, 0.0f).xyz;
        float  gfH     = saturate(legacy_mul(gfTex.x - midRel.z, rcp(asfloat(0x33d6bf95u) + asfloat(cbAtm[167].w)))) * gfTex.z;
        if (gfH > 0.0f)
        {
            fogScat = asfloat(cbAtm[51].xyz) * gfH;
            fogMax  = max(fogScat.r, max(fogScat.g, fogScat.b));
            ext     = mad(asfloat(cbAtm[57].xyz), gfH, ext);
        }
    }

    // Height fog + rain map.
    float  hFade    = saturate(legacy_mul(-alt, rcp(cloudBase)) + 1.0f);
    float2 rainWind = asfloat(cbAtm[132].zw);
    float2 rainUV   = float2(
        mad(mad(rainWind.x, hFade, midRel.x), cloudUVScale, 0.5f),
        mad(mad(rainWind.y, hFade, midRel.y), cloudUVScale, 0.5f));
    float  rainMapV = texRainMap.SampleLevel(sLinearWrapMipPt, rainUV, 0.0f).x;

    float3 hf0P = asfloat(cbAtm[66].xyz);
    float3 hf1P = asfloat(cbAtm[67].xyz);
    float  hf0  = saturate(mad(-(alt - hf0P.x), hf0P.y, 1.0f));
    float  hf1  = saturate(mad(-(alt - hf1P.x), hf1P.y, 1.0f));
    float  hfD  = mad(hf1P.z, (hf1 * hf1) * hf1, hf0P.z * ((hf0 * hf0) * hf0));

    float3 hfScatCol = asfloat(cbAtm[50].xyz);
    float3 hfScat    = hfScatCol * hfD;
    fogScat  = mad(hfScatCol, hfD, fogScat);
    ext      = mad(asfloat(cbAtm[56].xyz), hfD, ext);
    fogMax  += max(hfScat.r, max(hfScat.g, hfScat.b));

    float rainD = 0.0f;
    if (rainMapV != 0.0f)
    {
        float rStart = asfloat(cbAtm[131].w) + asfloat(0xbd4ccccdu);
        rainD = asfloat(cbAtm[169].w) * (saturate(mad(-20.0f, cloudT - rStart, 1.0f)) * rainMapV);
    }

    float3 rScatCol = asfloat(cbAtm[52].xyz);
    float3 rScat    = rScatCol * rainD;
    fogScat = mad(rScatCol, rainD, fogScat);
    ext     = mad(asfloat(cbAtm[58].xyz), rainD, ext);
    fogMax += max(rScat.r, max(rScat.g, rScat.b));

    phaseGNum = mad(atmPhaseG.y, fogMax, phaseGNum);
    float totalScatMax = fogMax + maxScatSum;

    // Local tiled volumetric fog grid.
    float fogZ = saturate(legacy_mul(zMid - fogZRange.x, rcp(fogMaxZ - fogZRange.x)));
    if (fogZ < asfloat(0x3f800001u))
    {
        uint slice     = uint(32.0f * fogZ);
        uint sliceBase = slice * 6u;
        uint maskHi    = WaveActiveBitOr(texFogVolGrid.Load(int4(tileCoord.x, tileCoord.y, sliceBase + 5u, 0)).x);
        if (maskHi != 0u)
        {
            uint firstW = firstbitlow(maskHi);
            uint lastW  = firstbithigh(maskHi);
            for (uint w = firstW; w <= lastW; ++w)
            {
                uint wordMask = WaveActiveBitOr(texFogVolGrid.Load(int4(tileCoord.x, tileCoord.y, sliceBase + w, 0)).x);
                while (wordMask != 0u)
                {
                    uint b = firstbitlow(wordMask);
                    wordMask ^= (1u << b);

                    uint volIdx = (w << 5u) + b;
                    uint vBase  = volIdx * 9u;

                    float3 volExt  = bufFogVolColor.Load(min((volIdx << 1u) | 1u, 134217727u)).rgb;
                    float3 volScat = bufFogVolColor.Load(min( volIdx << 1u,       134217727u)).rgb;

                    // Deduplicated single-load CBV rows for fog volume entry.
                    uint4 r2  = cbFogVol[vBase + 2u];
                    uint4 r3  = cbFogVol[vBase + 3u];
                    uint4 r6  = cbFogVol[vBase + 6u];
                    uint4 r7  = cbFogVol[vBase + 7u];
                    uint4 r8  = cbFogVol[vBase + 8u];
                    uint4 r9  = cbFogVol[vBase + 9u];
                    uint4 r10 = cbFogVol[vBase + 10u];

                    float3 dp = midView - asfloat(r2.xyz);
                    float  lx = mad(asfloat(r9.x), dp.z, mad(asfloat(r8.x), dp.y, asfloat(r7.x) * dp.x));
                    float  ly = mad(asfloat(r9.y), dp.z, mad(asfloat(r8.y), dp.y, asfloat(r7.y) * dp.x));
                    float  lz = mad(asfloat(r9.z), dp.z, mad(asfloat(r8.z), dp.y, asfloat(r7.z) * dp.x));

                    float  taperZ     = asfloat(r10.z);
                    float  taperZSafe = (taperZ != 0.0f) ? taperZ : asfloat(0x38d1b717u);
                    float  bTerm      = mad(-taperZ, ly, mad(asfloat(r10.y), lz, 1.0f));
                    float  rad        = sqrt(mad(4.0f * ly, taperZSafe, bTerm * bTerm));
                    float  uy         = legacy_mul(rad - bTerm, rcp(taperZSafe + taperZSafe));
                    float  uz         = legacy_mul(lz, rcp(mad(uy, taperZ, 1.0f)));
                    float  ux         = legacy_mul(lx, rcp(mad(asfloat(r10.x), uz, mad(uy, asfloat(r10.w), 1.0f))));

                    float3 dist;
                    if (((r3.w >> 2u) & 1u) == 1u)
                    {
                        dist = abs(float3(ux, uy, uz));
                    }
                    else
                    {
                        float d = sqrt(mad(ux, ux, mad(uz, uz, uy * uy)));
                        dist = float3(d, d, d);
                    }

                    float  fx = saturate(mad(asfloat(r7.w), -dist.x, asfloat(r7.w)));
                    float  fy = saturate(mad(asfloat(r8.w), -dist.y, asfloat(r8.w)));
                    float  fz = saturate(mad(asfloat(r9.w), -dist.z, asfloat(r9.w)));

                    float  wx = saturate(exp2(log2(fx) * f16tof32(r2.w >> 16u)));
                    float  wy = saturate(exp2(log2(fy) * f16tof32(r2.w & 0xFFFFu)));
                    float  wz = saturate(exp2(log2(fz) * f16tof32(r3.w >> 16u)));

                    float  shapeMask = (((wx * RCP_255) * wy) * wz) * float(r6.w & 255u);
                    float  nScale    = f16tof32(r3.y >> 16u);
                    float  nBias     = f16tof32(r3.y & 0xFFFFu);
                    float  volWeight = shapeMask;

                    if (nBias != 0.0f && nScale < 10000.0f)
                    {
                        uint4  r4   = cbFogVol[vBase + 4u];
                        float3 nuv  = float3(
                            mad(f16tof32(r4.x >> 16u), ux, f16tof32(r4.x & 0xFFFFu)),
                            mad(f16tof32(r4.w >> 16u), uy, f16tof32(r4.y >> 16u)),
                            mad(f16tof32(r4.w & 0xFFFFu), uz, f16tof32(r4.y & 0xFFFFu)));
                        float  nVal = texFogVolNoise.SampleLevel(sTrilinearWrap, nuv, 1.0f).x;
                        float  nCl  = saturate(mad(nVal, nScale, nBias));
                        volWeight   = saturate(legacy_mul((shapeMask - 1.0f) + nCl, rcp_pos_inf(nCl)));
                    }

                    float3 vScat   = volScat * volWeight;
                    float3 vExt    = volExt  * volWeight;
                    float  vMax    = max(vScat.r, max(vScat.g, vScat.b));
                    float  vPhaseG = vMax * f16tof32(r3.z >> 16u);

                    if ((r3.w & 3u) == 0u)
                    {
                        fogScat      += vScat;
                        ext          += vExt;
                        phaseGNum    += vPhaseG;
                        totalScatMax += vMax;
                    }
                    else
                    {
                        float oneM = 1.0f - shapeMask;
                        lutScat      *= oneM;
                        cloudScat    *= oneM;
                        fogScat      += (vScat   - fogScat)      * shapeMask;
                        ext          += (vExt    - ext)          * shapeMask;
                        phaseGNum    += (vPhaseG - phaseGNum)    * shapeMask;
                        totalScatMax += (vMax    - totalScatMax) * shapeMask;
                    }
                }
            }
        }
    }

    // =========================================================================
    // 3. 6-STEP VOLUMETRIC RAYMARCH, COOKIE PROJECTION & FROXEL SCATTER OUTPUT
    // =========================================================================
    float  zEnd      = min(rayCosZ * tEnd, sceneLinDepth);
    float  zSpanPos  = max(0.0f, zSpan);
    float  waterDepth = texWaterDepth.Load(int3(px, py, 0)).x;
    bool   isWritePx  = ((px % 3u) | (py % 3u)) == 0u;
    uint2  froxCoord  = uint2(uv * asfloat(cbAtm[29].xy));

    float  froxelMaxDist = asfloat(bufAtmCfg.Load(576u + s128));
    float  invFroxelMax  = rcp(froxelMaxDist);

    float3 accum       = float3(0.0f, 0.0f, 0.0f);
    float3 afterWater  = float3(0.0f, 0.0f, 0.0f);
    float3 weightedPos = float3(0.0f, 0.0f, 0.0f);
    float  totalWeight = 0.0f;
    uint   didSplit    = 0u;
    uint   sliceMin    = 68u;
    uint   sliceMax    = 0u;

    if (zStart < zEnd)
    {
        // Deferred spotlight loads (only executed when raymarch has non-zero span).
        float4 clipPl  = asfloat(bufSpotLights.Load4(min(lightBase + 64u, max1) + ts1));
        uint3  l80     = bufSpotLights.Load3(        min(lightBase + 80u, max1) + ts1);
        uint   lColWord = l80.x;
        float2 cookieUV = asfloat(l80.yz);

        // Temporal blue-noise jitter (2-op bitfield replaces 41-entry @code table + i64 shifts).
        uint  framePhaseIdx = uint(int(asfloat(cbAtm[75].x)));
        float framePhase    = select(framePhaseIdx < 4u, float((0x3120u >> (framePhaseIdx << 2u)) & 3u), 0.0f);
        float blueNoise     = texBlueNoise.Load(int4(fullX & 63u, fullY & 63u, 0, 0)).x;
        float jitter        = frac_gcn(mad(0.25f, framePhase, blueNoise));

        float  invRad2 = rcp(absRad * absRad);
        float  tX32    = 32.0f * tX;
        float  tY32    = 32.0f * tY;
        float  offX32  = 32.0f * offX;
        float  offY32  = 32.0f * offY;

        float  gAvg   = select(totalScatMax > 0.0f, legacy_mul(phaseGNum, rcp(totalScatMax)), phaseGNum);
        float  gShift = float((lColWord >> 25u) & 7u);
        float  phaseG = mad(asfloat(0xbe124925u) * gAvg, gShift, gAvg);

        float3 totalScat   = ((lutScat + cloudScat) + fogScat) * l44.w;
        float3 extClamp    = max(asfloat(0x358637bdu), ext);
        float3 invExt      = rcp(extClamp);
        float3 negLog2eExt = NEG_LOG2E * ext;

        float  transZ = legacy_mul(atmCfg592.x, log2(mad(saturate(legacy_mul(zStart, invFroxelMax)), atmCfg592.y, 1.0f)));
        float3 T      = texTransmittanceVol.SampleLevel(sTrilinearClamp, float3(uv.x, uv.y, transZ), 0.0f).rgb;

        float  oneMinusG2 = mad(-phaseG, phaseG, 1.0f);
        float  onePlusG2  = mad(phaseG, phaseG, 1.0f);
        float  twoG       = phaseG + phaseG;

        // Importance-biased step distribution factor (loop-invariant!).
        float3 worldLightPos = worldOff + l0.xyz;
        float3 pEnd          = mad(tEnd,   rayDir, -worldLightPos);
        float3 pStart        = mad(tStart, rayDir, -worldLightPos);
        float  dEnd          = sqrt(mad(pEnd.z, pEnd.z, mad(pEnd.x, pEnd.x, pEnd.y * pEnd.y)));
        float  dStart        = sqrt(mad(pStart.z, pStart.z, mad(pStart.x, pStart.x, pStart.y * pStart.y)));
        float  invDSum       = rcp(dEnd + dStart);
        float  tBiasRatio    = saturate(mad(dStart, invDSum, legacy_mul(dStart, invDSum)));
        float  bias          = mad(tBiasRatio, asfloat(0xbf4ccccdu), asfloat(0x3f4ccccdu));
        float  oneMRootB     = 1.0f - sqrt(abs(bias));
        float  stepBias      = (bias > 0.0f) ? rcp(oneMRootB) : oneMRootB;

        // Hoist loop-invariant light color, clip-plane flag, cookie bitangent & projection/flicker texture!
        float3 lColorBase = float3(
            float( lColWord        & 255u),
            float((lColWord >> 8u) & 255u),
            float((lColWord >> 16u) & 255u)) * RCP_255;

        uint cookieTblIdx   = (l16.w >> 8u) & 65535u;
        uint cookieTblCount = bufAtmCfg.Load(556u + s128);
        if (cookieTblIdx < cookieTblCount)
        {
            uint  ts0 = tsrv_bias(shiftWord, 0u);
            uint4 ct  = bufCookieTbl.Load4((cookieTblIdx << 4u) + ts0);
            float2 uvC = asfloat(ct.xy) + cookieUV;

            Texture2D<float4> tCol  = ResourceDescriptorHeap[NonUniformResourceIndex(min(ct.z & 0x07FFFFFFu, TITLE_LIMIT))];
            Texture2D<float4> tMask = ResourceDescriptorHeap[NonUniformResourceIndex(min(ct.w & 0x07FFFFFFu, TITLE_LIMIT))];
            float3 cRgb = tCol.SampleLevel(sLinearWrapMipPt, uvC, 0.0f).rgb;
            float  cMsk = tMask.SampleLevel(sLinearWrapMipPt, uvC, 0.0f).x;
            lColorBase *= (cRgb * cMsk);
        }
        else if ((l80.y | l80.z) != 0u)
        {
            float3 cRgb = texCookieColDefault.SampleLevel(sLinearWrapMipPt, cookieUV, 0.0f).rgb;
            float  cMsk = texCookieMaskDefault.SampleLevel(sLinearWrapMipPt, cookieUV, 0.0f).x;
            lColorBase *= (cRgb * cMsk);
        }

        uint   cookieSlice = l16.w & 255u;
        float3 lTan   = float3(0.0f, 0.0f, 0.0f);
        float3 lBitan = float3(0.0f, 0.0f, 0.0f);
        if (cookieSlice != 255u)
        {
            lTan   = asfloat(bufSpotLights.Load3(min(lightBase + 32u, max1) + ts1));
            lBitan = float3(lTan.z * lDir.y - lTan.y * lDir.z,
                            lTan.x * lDir.z - lTan.z * lDir.x,
                            lTan.y * lDir.x - lTan.x * lDir.y);
        }

        bool  hasClipPl = or(or(clipPl.x != 0.0f, clipPl.y != 0.0f), clipPl.z != 0.0f);
        float zCur      = zStart;
        float prevFrac  = 0.0f;

        for (uint step = 0u; step < 6u; ++step)
        {
            float stepN    = float(step + 1u);
            float uNext    = saturate(ONE_SIXTH * stepN);
            float omUNext  = saturate(mad(stepN, asfloat(0xbe2aaaabu), 1.0f));
            float nextFrac = select(uNext < 1.0f,
                saturate(legacy_mul(uNext, rcp(mad(stepBias, omUNext, uNext)))),
                1.0f);

            float dt      = min((nextFrac - prevFrac) * zSpanPos, zEnd - zCur);
            prevFrac      = nextFrac;
            float zSample = mad(dt, jitter, zCur);

            float3 stepToLight = float3(
                (mad(rayVec.x, -zSample, dx0) - tX32) + offX32,
                (mad(rayVec.y, -zSample, dy0) - tY32) + offY32,
                mad(rayVec.z, -zSample, dz0));
            float  sDist2 = mad(stepToLight.z, stepToLight.z, mad(stepToLight.x, stepToLight.x, stepToLight.y * stepToLight.y));
            float  sInvD  = rsqrt(max(sDist2, FLT_MIN_NRM));
            float3 sLdir  = stepToLight * sInvD;

            float  cosCone  = saturate(mad(-lDir.z, sLdir.z, mad(lDir.x, -sLdir.x, -(lDir.y * sLdir.y))));
            float  coneT    = saturate((cosCone - l44.x) * l44.z);
            float  coneS    = (coneT * coneT) * (coneT * coneT);
            float  conePoly = mad(coneS, mad(-coneT, coneT, mad(-coneT, coneT, 3.0f)), mad(coneT, -coneT, coneT));
            float  normD2   = legacy_mul(sDist2, invRad2);
            float  rangeT   = saturate(mad(-normD2, normD2, 1.0f));
            float  coneAtt  = ((rangeT * rangeT) * coneT) * conePoly;

            float3 stepScat = float3(0.0f, 0.0f, 0.0f);
            if (coneAtt != 0.0f)
            {
                float cd      = saturate(mad(-clipPl.z, stepToLight.z, mad(clipPl.x, -stepToLight.x, -(clipPl.y * stepToLight.y))) + clipPl.w);
                float clipVis = select(hasClipPl, cd * cd, 1.0f);
                float atten   = (clipVis * coneAtt) * rcp(max(0.0f, sDist2) + asfloat(0x2edbe6feu));
                float3 stepLightRgb = lColorBase;

                if (cookieSlice != 255u)
                {
                    float  invPZ = rcp(dot(lDir, sLdir) * l44.y);
                    float  cU    = legacy_mul(dot(lBitan, sLdir) * l44.x, invPZ);
                    float  cV    = legacy_mul(dot(lTan,   sLdir) * l44.x, invPZ);
                    float3 cArr  = texCookieArray.SampleLevel(
                        sLinearClampMipPt,
                        float3(mad(cU, 0.5f, 0.5f), mad(cV, -0.5f, 0.5f), float(cookieSlice)),
                        0.0f).rgb;
                    stepLightRgb *= cArr;
                }

                float negRayDotL = mad(-rayDir.z, sLdir.z, mad(-rayDir.x, sLdir.x, -(rayDir.y * sLdir.y)));
                float hgDen      = mad(twoG, negRayDotL, onePlusG2);
                float phase      = RCP_4PI * legacy_mul(oneMinusG2, rcp(exp2(1.5f * log2(hgDen))));
                stepScat         = ((totalScat * stepLightRgb) * atten) * phase;
            }

            float zNext = zCur + dt;
            if (and(zCur < waterDepth, waterDepth < zNext))
            {
                float  dtW    = waterDepth - zCur;
                float3 wTrans = exp2(negLog2eExt * dtW);
                float3 wIn    = ((1.0f - wTrans) * stepScat) * invExt;
                afterWater    = mad(wIn, T, afterWater + accum);
                didSplit      = 1u;
            }

            float3 stepTrans = exp2(negLog2eExt * dt);
            float3 stepIn    = ((1.0f - stepTrans) * stepScat) * invExt;
            float3 dAccum    = stepIn * T;
            accum            = mad(stepIn, T, accum);
            T = float3(
                select(T.r == 0.0f, 0.0f, stepTrans.r * T.r),
                select(T.g == 0.0f, 0.0f, stepTrans.g * T.g),
                select(T.b == 0.0f, 0.0f, stepTrans.b * T.b));

            float  stepW = max(stepIn.r, max(stepIn.g, stepIn.b));
            weightedPos  = mad(stepW, rayVec * zSample, weightedPos);
            totalWeight += stepW;

            if (isWritePx)
            {
                uint3  enc10 = uint3(saturate(0.03125f * sqrt(dAccum)) * 1023.0f);
                uint   pack  = ((enc10.r << 20u) & 0x3FF00000u) | ((enc10.g << 10u) & 0x000FFC00u) | (enc10.b & 0x3FFu);
                float  zNorm = saturate(legacy_mul(zCur, invFroxelMax));
                uint   fSlice = uint(int(legacy_mul(68.0f * atmCfg592.x, log2(mad(zNorm, atmCfg592.y, 1.0f)))));
                sliceMin = min(sliceMin, fSlice);
                sliceMax = max(sliceMax, fSlice);
                InterlockedAdd(uavFroxelScatter[uint3(min(froxCoord.x, RAW_CLAMP), froxCoord.y, fSlice)], pack);
            }

            zCur = zNext;
            if (zCur >= zEnd)
                break;
        }
    }

    bool addAll = and(and(didSplit == 0u, asuint(waterDepth) != 0xFFFFFFFFu), zEnd <= waterDepth);
    afterWater  = select(addAll, afterWater + accum, afterWater);

    if (isWritePx)
    {
        uint fx = min(froxCoord.x, RAW_CLAMP);
        InterlockedMin(uavSliceMin[uint2(fx, froxCoord.y)], sliceMin);
        InterlockedMax(uavSliceMax[uint2(fx, froxCoord.y)], sliceMax);
    }

    // =========================================================================
    // 4. MOTION REPROJECTION & EXPOSURE-SCALED MRT OUTPUTS
    // =========================================================================
    float2 velXY    = float2(0.0f, 0.0f);
    float  avgDepth = 0.0f;
    if (totalWeight > 0.0f)
    {
        float  invW   = rcp(totalWeight);
        float3 avgPos = float3(
            legacy_mul(weightedPos.x, invW),
            legacy_mul(weightedPos.y, invW),
            legacy_mul(weightedPos.z, invW));

        float3 p0 = asfloat(cbCam[26].xyw);
        float3 p1 = asfloat(cbCam[27].xyw);
        float3 p2 = asfloat(cbCam[28].xyw);
        float3 p3 = asfloat(cbCam[29].xyw);
        float3 pClip = mad(p2, avgPos.z, mad(p1, avgPos.y, p0 * avgPos.x)) + p3;

        float  invClipW = rcp(pClip.z);
        velXY = float2(
            mad( 0.5f, legacy_mul(pClip.x, invClipW), 0.5f - uv.x),
            mad(-0.5f, legacy_mul(pClip.y, invClipW), 0.5f - uv.y));
        avgDepth = mad(-camFwd.z, avgPos.z, mad(-camFwd.x, avgPos.x, -(camFwd.y * avgPos.y)));
    }

    float expScale = asfloat(bufExp.Load(4u + srv_bias(shiftWord, 3u)));

    PsOut o;
    o.target0 = float4(accum      * expScale, 1.0f);
    o.target1 = float4(afterWater * expScale, 1.0f);
    o.target2 = float4(velXY * totalWeight, avgDepth * totalWeight, totalWeight);
    return o;
}
