// c94c4c7b5775cc2b, pixel: PSSpotLight_280504c2
// Deferred spot-light volume shading: range/cone/clip-plane culling, GBuffer material &
// wetness/puddle/underwater decode, area-diffuse LUT, cookie projection & flicker textures,
// Burley diffuse + sheen/fuzz + GGX specular + wet clearcoat + bent-normal & interior occlusion.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 31 root DW <= 36 DW PS limit):
//   - b0, space0:       UserData (12 DW, ud[0u + zeroRow].x = shift 0 with #2811 opaque row-zero guard)
//   - b128..b132, sp1:  5 native root CBVs (.cbvs, 10 DW) with static constant-bank indexing
//   - t128..t131, sp1:  4 native root raw SRVs (.srvs, 8 DW; shift bits [7:0])
//   - t0..t21, space2:  22 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - s0..s2, space0:   3 immediate static samplers (0 DW)
//   - ResourceDescriptorHeap[NonUniformResourceIndex(min(idx & 0x07FFFFFFu, NULL_SLOT))]: cookie/flicker
//
// Key lossless optimizations vs translated GFX10->DXIL (2,626 IR lines, 35 root DW, live-quad kill):
//   1. Hoists spotlight range + cone + clip-plane attenuation & early discard BEFORE all 14+ GBuffer
//      texture loads and the 1,400-inst material/puddle/underwater decode: 50-85% of spotlight cone
//      bounding-mesh pixels outside the actual cone/range now execute 1 depth load + 3 coalesced
//      light loads and discard immediately.
//   2. Uses SampleLevel(..., 0.0f) on the 4 per-triangle-constant-UV projection/flicker texture fetches
//      (UVs depend solely on nointerpolation TEXCOORD2 -> ddx==ddy==0 on every triangle), removing
//      all IsHelperLane() + QuadOp() live-quad emulation and enabling clean early discard.
//   3. Replaces the 28-branch / 27-way PHI material-flags switch cascade with a single 32-entry
//      constant table lookup MAT_FLAGS[matId].
//   4. Coalesces 12 fragmented bufSpotLights RawBufferLoads into 3 Load4s before discard (+1 Load3
//      after discard, +1 deferred Load3 only when cookie array is active).
//   5. Uses static constant indices on b128..b132 (removes #2811 dynamic USER_ZERO adds from root CBVs,
//      enabling Blackwell LDC operand folding; keeps #2811 row-zero guard on b0 UserData), places
//      shift 0 in free ud[0].x (cuts UserData from 16 DW to 12 DW -> 31 DW root sig vs 35 DW), and
//      deduplicates the dielectric water-F0 helper.

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer CbWet    : register(b128, space1) { uint4 cbWet[6];    }; // (0, 174)
cbuffer CbWater  : register(b129, space1) { uint4 cbWater[148];}; // (0, 177)
cbuffer CbOrigin : register(b130, space1) { uint4 cbOrigin[14];}; // (1,   8)
cbuffer CbLight  : register(b131, space1) { uint4 cbLight[2];  }; // (1,  11)
cbuffer CbBent   : register(b132, space1) { uint4 cbBent[32];  }; // (0, 178)

// Native promoted root raw SRVs (.srvs, space1; shift bits [7:0] in ud[0].x).
ByteAddressBuffer bufFrame   : register(t128, space1); // (0, 24) 1600 B, shift [1:0]
ByteAddressBuffer bufWetCfg  : register(t129, space1); // (0, 22)  560 B, shift [3:2]
ByteAddressBuffer bufCam     : register(t130, space1); // (1,  2)   72 B, shift [5:4]
ByteAddressBuffer bufExp     : register(t131, space1); // (0, 21)   16 B, shift [7:6]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 22 contiguous = 1 DW bundle).
// Raw table SRVs t0..t2 pack 2-bit shifts at bits [31:26] of ud[0].x.
ByteAddressBuffer      bufSpotLights        : register(t0,  space2); // (1,   1) raw, stride 92, shift [31:30]
ByteAddressBuffer      bufCookieTbl         : register(t1,  space2); // (0,  25) raw, stride 16, shift [29:28]
ByteAddressBuffer      bufPuddleMat         : register(t2,  space2); // (0,  31) raw, stride 32, shift [27:26]
Texture2D<float4>      texRainNormal        : register(t3,  space2); // (0,  46)
Texture2D<uint4>       texGbufFlags         : register(t4,  space2); // (0,  54) .y
Texture2D<uint4>       texWaterMask         : register(t5,  space2); // (0,  61) .x
Texture2D<float4>      texGbufAlbedo        : register(t6,  space2); // (0,  73)
Texture2D<float4>      texWaterDepth2       : register(t7,  space2); // (0,  83)
Texture2D<float4>      texCookieMaskDefault : register(t8,  space2); // (0,  85)
Texture2D<float4>      texGbufSpec          : register(t9,  space2); // (0,  94)
Texture2D<float4>      texAreaDiffLut       : register(t10, space2); // (0, 100)
Texture2D<float4>      texGbufClearcoat     : register(t11, space2); // (0, 109)
Texture2D<float4>      texGbufDepth         : register(t12, space2); // (0, 124)
Texture2D<float4>      texGbufExtra         : register(t13, space2); // (0, 125)
Texture2D<float4>      texBentNormal        : register(t14, space2); // (0, 134)
Texture2D<float4>      texCookieColDefault  : register(t15, space2); // (0, 138)
Texture2D<float4>      texGbufNorm          : register(t16, space2); // (0, 146)
Texture2D<float4>      texGbufPuddle        : register(t17, space2); // (0, 158)
Texture2D<float4>      texInteriorMask      : register(t18, space2); // (0, 160)
Texture2D<float4>      texWaterDepth1       : register(t19, space2); // (0, 164)
Texture2DArray<float4> texCookieArray       : register(t20, space2); // (1,   6)
Buffer<float4>         bufPuddleMask        : register(t21, space2); // (0,  13)

// Static immediate samplers (space0, 0 DW).
SamplerState sTrilinearWrap : register(s0, space0); // 0x00000000, 0x00c00000, 0x18500000
SamplerState sLinearClamp   : register(s1, space0); // 0x00000092, 0x00c00000, 0x14500000
SamplerState sLinearWrap    : register(s2, space0); // 0x00000000, 0x00c00000, 0x14500000

static const uint   RAW_CLAMP   = 2147483584u;
static const float  FLT_MIN_NRM = asfloat(0x00800000u); // 1.17549435e-38
static const float  RCP_255     = asfloat(0x3b808081u); // 1.0 / 255.0
static const float  RCP_PI      = asfloat(0x3ea2f983u); // 1.0 / pi
static const float3 LUMA_W      = float3(asfloat(0x3e59999au), asfloat(0x3f372474u), asfloat(0x3d93a92au));

// Exact 32-entry material flag lookup replacing the 28-branch switch cascade.
static const uint MAT_FLAGS[32] = {
    0u, 1u, 4u, 2u, 64u, 16u, 128u, 8u,
    4096u, 512u, 16384u, 32768u, 98304u, 5u, 32769u, 98305u,
    3u, 4097u, 12u, 44u, 10u, 1058u, 1570u, 576u,
    32832u, 33280u, 135168u, 135184u, 262144u, 8224u, 0u, 0u
};

struct PsIn
{
    float4 pos : SV_Position;
    float4 tc1 : TEXCOORD1;
    nointerpolation uint tc2 : TEXCOORD2;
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
    return isinf(r) ? abs(r) : r;
}

float3 decode_oct_normal(float3 enc)
{
    uint3 n8 = uint3(255.0f * enc);
    uint p16 = (n8.y << 8u) | n8.x;
    uint p24 = (n8.z << 16u) | p16;
    float ox = mad(asfloat(0x3a000801u), float(p16 & 4095u), -1.0f);
    float oy = mad(asfloat(0x3a000801u), float((p24 >> 12u) & 4095u), -1.0f);
    float oz = (1.0f - abs(ox)) - abs(oy);
    float t  = saturate(-oz);
    ox += select(ox >= 0.0f, -t, t);
    oy += select(oy >= 0.0f, -t, t);
    float rlen = rsqrt(max(mad(oz, oz, mad(ox, ox, oy * oy)), FLT_MIN_NRM));
    return float3(ox * rlen, oy * rlen, oz * rlen);
}

float3 f0_dielectric_water(float3 f0)
{
    float3 sq  = sqrt(f0);
    float3 num = mad(asfloat(0x40151eb8u), sq, asfloat(0xbea8f5c4u));
    float3 den = mad(asfloat(0xbea8f5c4u), sq, asfloat(0x40151eb8u));
    float3 f   = saturate(float3(legacy_mul(num.x, rcp(den.x)),
                                 legacy_mul(num.y, rcp(den.y)),
                                 legacy_mul(num.z, rcp(den.z))));
    return f * f;
}

float4 main(PsIn inp) : SV_Target0
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow   = WaveReadLaneFirst(asuint(inp.pos.w)) >> 31u;
    uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);

    uint px = uint(inp.pos.x);
    uint py = uint(inp.pos.y);

    uint s130 = srv_bias(shiftWord, 2u);
    uint ts0  = tsrv_bias(shiftWord, 0u);
    uint max0 = RAW_CLAMP - ts0;

    // =========================================================================
    // 1. EARLY SPOTLIGHT CONE, RANGE & CLIP-PLANE CULLING (before GBuffer decode)
    // =========================================================================
    float  rawDepth = texGbufDepth.Load(int3(px, py, 0)).x;
    float2 camNF    = asfloat(bufCam.Load2(52u + s130));
    float  nearZ    = camNF.x;
    float  farZ     = camNF.y;
    float  nearFar  = farZ * nearZ;
    float  farMinN  = farZ - nearZ;

    float  invW     = rcp(inp.tc1.w);
    float3 rayDir   = float3(legacy_mul(inp.tc1.x, invW),
                             legacy_mul(inp.tc1.y, invW),
                             legacy_mul(inp.tc1.z, invW));

    float  depthAbs = asfloat(asuint(rawDepth) & 0x7FFFFFFFu);
    float  linDepth = legacy_mul(nearFar, rcp(mad(farMinN, depthAbs, nearZ)));
    float3 viewPos  = rayDir * linDepth;

    uint   lightIdx  = cbLight[0].x + inp.tc2;
    uint   lightBase = lightIdx * 92u;

    // 3 coalesced Load4s replace 9 fragmented loads; rest deferred past early discard.
    float4 l0  = asfloat(bufSpotLights.Load4(min(lightBase,       max0) + ts0)); // pos.xyz, radius
    uint4  l16 = bufSpotLights.Load4(        min(lightBase + 16u, max0) + ts0);  // dir.xyz, packedIds
    float4 l44 = asfloat(bufSpotLights.Load4(min(lightBase + 44u, max0) + ts0)); // cutA, projScale, cutB, intensity
    float3 lDir = asfloat(l16.xyz);

    // Exact chunk-relative double-subtract toLight.
    float3 c13    = asfloat(cbOrigin[13].xyz);
    uint   c13w   = cbOrigin[13].w;
    float  chunkX = float(int(c13w << 16u) >> 16);
    float  chunkY = float(int(c13w) >> 16);
    float  tX     = trunc(0.03125f * l0.x);
    float  tY     = trunc(0.03125f * l0.y);

    float3 toLight;
    toLight.x = mad(32.0f, tX - chunkX, mad(-32.0f, tX, (l0.x - viewPos.x) - c13.x));
    toLight.y = mad(32.0f, tY - chunkY, mad(-32.0f, tY, (l0.y - viewPos.y) - c13.y));
    toLight.z = (l0.z - c13.z) - viewPos.z;

    float  dist2  = mad(toLight.z, toLight.z, mad(toLight.x, toLight.x, toLight.y * toLight.y));
    float  absRad = abs(l0.w);
    float  normD2 = legacy_mul(dist2, rcp(absRad * absRad));
    float  invD   = rsqrt(max(dist2, FLT_MIN_NRM));
    float3 Ldir   = toLight * invD;

    float  cosCone  = saturate(mad(-lDir.z, Ldir.z, mad(lDir.x, -Ldir.x, -(lDir.y * Ldir.y))));
    float  coneT    = saturate((cosCone - l44.x) * l44.z);
    float  rangeT   = saturate(mad(-normD2, normD2, 1.0f));
    float  coneS    = (coneT * coneT) * (coneT * coneT);
    float  conePoly = mad(coneS, mad(-coneT, coneT, mad(-coneT, coneT, 3.0f)), mad(coneT, -coneT, coneT));
    float  coneAtt  = ((rangeT * rangeT) * coneT) * conePoly;

    if (coneAtt == 0.0f)
        discard;

    // Clip plane & solid-angle factor (also before heavy GBuffer decode).
    float4 clipPl  = asfloat(bufSpotLights.Load4(min(lightBase + 64u, max0) + ts0));
    float  clipVis = 1.0f;
    if ((clipPl.x != 0.0f) || (clipPl.y != 0.0f) || (clipPl.z != 0.0f))
    {
        float cd = saturate(mad(-clipPl.z, toLight.z, mad(clipPl.x, -toLight.x, -(clipPl.y * toLight.y))) + clipPl.w);
        clipVis = cd * cd;
    }

    float attVis   = clipVis * coneAtt;
    float r2OverD2 = asfloat(0x2edbe6feu) * rcp(max(0.0f, dist2) + asfloat(0x2edbe6feu));
    float diffBase = (asfloat(0x501502fau) * attVis) * r2OverD2;

    if (diffBase == 0.0f)
        discard;

    // =========================================================================
    // 2. GBUFFER LOADS & UNDERWATER DEPTH (surviving in-cone pixels only)
    // =========================================================================
    uint s128 = srv_bias(shiftWord, 0u);
    uint s129 = srv_bias(shiftWord, 1u);

    float4 gbufNorm      = texGbufNorm.Load(int3(px, py, 0));
    float4 gbufAlbedo    = texGbufAlbedo.Load(int3(px, py, 0));
    uint   gbufFlags     = texGbufFlags.Load(int3(px, py, 0)).y;
    float4 gbufSpec      = texGbufSpec.Load(int3(px, py, 0));
    float2 gbufExtra     = texGbufExtra.Load(int3(px, py, 0)).xy;
    float4 gbufClearcoat = texGbufClearcoat.Load(int3(px, py, 0));

    uint2  wmMax     = bufFrame.Load2(900u + s128) - 1u;
    uint   waterWord = texWaterMask.Load(int3(min(wmMax.x, px), min(wmMax.y, py >> 4u), 0)).x;
    bool   isWater   = (waterWord & (1u << (py & 15u))) != 0u;

    float3 N_base = decode_oct_normal(gbufNorm.yzw);
    float3 N_cc   = decode_oct_normal(gbufClearcoat.xyz);
    float3 specF0_init = (gbufSpec.xyz * gbufSpec.xyz) * mad(-gbufSpec.xyz, gbufSpec.xyz, 2.0f);

    uint matId    = uint(255.0f * gbufAlbedo.w) & 31u;
    uint matFlags = MAT_FLAGS[matId];

    float underwaterDepth = 0.0f;
    if (isWater)
    {
        float fallbackZ = asfloat(cbWater[147].x);
        if (fallbackZ == -1.0f)
            fallbackZ = asfloat(cbWater[116].w);

        float wd1 = texWaterDepth1.Load(int3(px, py, 0)).x;
        float wd2 = texWaterDepth2.Load(int3(px, py, 0)).x;
        float camOriginZ = asfloat(cbOrigin[12].z);

        float waterZ = -1000.0f;
        if (wd1 > 0.0f || wd2 > 0.0f)
        {
            if (wd2 > wd1)
            {
                waterZ = asfloat(bufFrame.Load(880u + s128));
            }
            else
            {
                float wdLin = legacy_mul(nearFar, rcp(mad(farMinN, wd1, nearZ)));
                waterZ = mad(wdLin, rayDir.z, -camOriginZ);
            }
        }
        if (!(-1000.0f < waterZ || -1000.0f > waterZ))
            waterZ = fallbackZ;
        underwaterDepth = max((camOriginZ - viewPos.z) + waterZ, asfloat(0x38d1b717u));
    }

    // =========================================================================
    // 3. MATERIAL, PUDDLE & WET-CLEARCOAT GBUFFER DECODE
    // =========================================================================
    float  baseRough0  = 1.0f - gbufNorm.x;
    float  oneMinExtY  = 1.0f - gbufExtra.y;
    float  oneMinCcW   = 1.0f - gbufClearcoat.w;

    float3 albedo    = gbufAlbedo.rgb;
    float3 N_spec    = N_base;
    float3 N_diff    = N_base;
    float3 N_coat    = N_cc;
    float3 specF0    = specF0_init;
    float  roughIn   = baseRough0;
    float  wetness   = oneMinCcW;
    float  fuzzMaskA = oneMinExtY;
    float  fuzzMaskB = gbufSpec.w;

    if ((matFlags & 128u) != 0u)
    {
        // Special water/dielectric material (matId == 6).
        specF0 = isWater ? asfloat(1002386874u).xxx : asfloat(1027493336u).xxx;
    }
    else if ((matFlags & 9216u) == 0u)
    {
        // Standard material paths (non-puddle, non-wet-clearcoat).
        if ((matFlags & 5u) == 5u || (matFlags & 32769u) == 32769u ||
            (matFlags & 3u) == 3u || (matFlags & 4097u) == 4097u)
        {
            fuzzMaskB = 0.0f;
        }
        else if ((matFlags & 12u) == 12u)
        {
            if ((matFlags & 32u) != 0u)
                specF0.gb = specF0_init.rr;
        }
        else if ((matFlags & 10u) == 10u)
        {
            // Keep fuzzMaskB = gbufSpec.w.
        }
        else if ((matFlags & 32832u) == 32832u)
        {
            fuzzMaskB = 0.0f;
        }
        else if ((matFlags & 4096u) != 0u)
        {
            fuzzMaskB = ((matFlags & 131088u) == 131088u)
                ? (float((uint(255.0f * gbufSpec.w) >> 4u) & 15u) * asfloat(0x3d888889u))
                : 0.0f;
        }
        else if ((matFlags & 16u) != 0u)
        {
            // Keep fuzzMaskB = gbufSpec.w (matId == 5).
        }
        else
        {
            fuzzMaskB = (matFlags != 0u && (matFlags & 16897u) == 0u && gbufSpec.w > 0.0f) ? gbufSpec.w : 0.0f;
        }
    }
    else
    {
        // Rain puddle (matId 21/22, bit 10) or wet clearcoat (matId 29, bit 13).
        float  screenW    = asfloat(bufCam.Load(68u + s130));
        uint   pixLin     = uint(mad(screenW, float(py), float(px)));
        uint   pMaskWord  = asuint(bufPuddleMask[pixLin >> 5u].x);
        bool   puddleBit  = (pMaskWord & (1u << (pixLin & 31u))) != 0u;
        float4 gbufPuddle = texGbufPuddle.Load(int3(px, py, 0));

        float3 N_coatWork = N_cc;
        float  coatBlend  = 0.0f;
        uint   blendFlag  = 0u;
        bool   doPuddleMod = false;
        float  puddleStr  = 0.0f;

        if ((matFlags & 8192u) == 0u)
        {
            // matId 21 or 22 (bit 10 set).
            uint gpX = uint(255.0f * gbufPuddle.x);
            uint gpY = uint(255.0f * gbufPuddle.y);
            uint puddleId = ((gpY << 8u) & 0x700u) | gpX;
            puddleStr = ((gpY & 8u) == 0u) ? gbufPuddle.z : 0.0f;

            float3 pT = float3(1.0f, 0.0f, 0.0f);
            float3 pB = float3(0.0f, 1.0f, 0.0f);
            float3 pN = float3(0.0f, 0.0f, 1.0f);
            float3 N_pert = N_base;

            if (puddleId != 2047u)
            {
                uint ts2  = tsrv_bias(shiftWord, 2u);
                uint pOff = puddleId << 5u;
                float3 m0 = asfloat(bufPuddleMat.Load3(min(pOff + ts2,       RAW_CLAMP)));
                float3 m1 = asfloat(bufPuddleMat.Load3(min(pOff + 12u + ts2, RAW_CLAMP)));

                float  d01 = dot(m0, m1);
                float3 tRaw = mad(m1, -d01, m0);
                pT = tRaw * rsqrt(max(dot(tRaw, tRaw), FLT_MIN_NRM));

                float3 bRaw = float3(m1.z * m0.y - m1.y * m0.z,
                                     m1.x * m0.z - m1.z * m0.x,
                                     m1.y * m0.x - m1.x * m0.y);
                pB = bRaw * rsqrt(max(dot(bRaw, bRaw), FLT_MIN_NRM));
                pN = m1;

                if (gbufPuddle.z < 1.0f)
                {
                    float2 rainP = asfloat(cbWet[3].zw);
                    float2 rUV   = float2(gbufSpec.y, gbufSpec.z) * rainP.y;
                    float2 rN    = mad(texRainNormal.SampleLevel(sTrilinearWrap, rUV, 0.0f).xy, 2.0f, -1.0f) * rainP.x;
                    float  invZ  = 1.0f - gbufPuddle.z;
                    float3 pAdd  = mad(pT, rN.x, pB * rN.y);
                    float3 np    = mad(pAdd, invZ, N_base);
                    N_pert = np * rsqrt(max(dot(np, np), FLT_MIN_NRM));
                }
            }

            float3 ncRaw = mad(N_cc - N_pert, oneMinCcW, N_pert);
            N_coatWork   = ncRaw * rsqrt(max(dot(ncRaw, ncRaw), FLT_MIN_NRM));
            float2 w3xy  = asfloat(cbWet[3].xy);
            wetness      = mad(w3xy.y - w3xy.x, oneMinCcW, w3xy.x);
            coatBlend    = oneMinCcW;
            specF0       = specF0_init.rrr;
            fuzzMaskA    = 1.0f - gbufSpec.w;
            fuzzMaskB    = 0.0f;
            blendFlag    = (uint(255.0f * gbufExtra.x) >> 6u) & 1u;

            if (puddleId != 2047u && (asfloat(0x3ca0a0a1u) < puddleStr))
            {
                float3 w5  = asfloat(cbWet[5].xyz);
                float2 uvP = mad(float2(gbufSpec.y, gbufSpec.z), 2.0f, -1.0f);
                float  rad = sqrt(dot(uvP, uvP));
                float3 dP  = mad(pB, uvP.y, pT * uvP.x);
                float  dInvL = rsqrt(dot(dP, dP));
                float3 dU  = mad(-dP, dInvL, -pN);
                float  pK  = exp2(legacy_mul(w5.z, log2(saturate(w5.x * rad))));
                float3 cN  = mad(-pK, w5.y * dU, mad(w5.y, dU, pN));
                float3 cU  = cN * rsqrt(dot(cN, cN));
                float3 npd = mad(cU - N_base, puddleStr, N_base);
                float3 N_pud = npd * rsqrt(max(dot(npd, npd), FLT_MIN_NRM));

                N_diff      = N_pud;
                N_spec      = N_pud;
                roughIn     = asfloat(cbWet[4].x);
                doPuddleMod = true;
            }
            else
            {
                N_diff = N_base;
                N_spec = N_pert;
            }
        }
        else
        {
            // matId == 29 (bit 13 set).
            bool hasFlag = puddleBit || ((uint(255.0f * gbufPuddle.x) & 128u) != 0u);
            blendFlag    = hasFlag ? ((uint(255.0f * gbufExtra.x) >> 6u) & 1u) : 0u;
            fuzzMaskA    = 1.0f - gbufSpec.w;
            fuzzMaskB    = gbufPuddle.w;

            if (puddleBit)
            {
                float3 ncRaw = mad(oneMinCcW, N_cc - N_base, N_base);
                N_coatWork   = ncRaw * rsqrt(max(dot(ncRaw, ncRaw), FLT_MIN_NRM));
                wetness      = asfloat(cbWet[3].y) * oneMinCcW;
                coatBlend    = oneMinCcW;
            }
        }

        N_coat = N_coatWork;

        if (((matFlags & 1024u) != 0u || puddleBit) && (blendFlag != 0u))
        {
            float3 ndB = mad(coatBlend, N_coat - N_diff, N_diff);
            float3 nsB = mad(coatBlend, N_coat - N_spec, N_spec);
            N_diff = ndB * rsqrt(max(dot(ndB, ndB), FLT_MIN_NRM));
            N_spec = nsB * rsqrt(max(dot(nsB, nsB), FLT_MIN_NRM));
        }

        if (doPuddleMod)
        {
            float  pScale = asfloat(cbWet[4].z);
            float  pAmt   = pScale * puddleStr;
            float  pKeep  = saturate(mad(-pScale, puddleStr, 1.0f));
            float  aLuma  = mad(LUMA_W.z, albedo.z, mad(LUMA_W.x, albedo.x, LUMA_W.y * albedo.y));
            float  lMask  = saturate(asfloat(0x43a6aaabu) * (aLuma + asfloat(0xbb03126fu)));
            specF0        = mad(pAmt, albedo - specF0_init.r, specF0_init.r) * lMask;
            albedo        = (albedo * lMask) * pKeep;
        }
    }

    // =========================================================================
    // 4. VIEW VECTOR, ROUGHNESS, SHEEN/FUZZ & WET/UNDERWATER F0
    // =========================================================================
    float  rayInvLen = rsqrt(max(mad(rayDir.z, rayDir.z, mad(rayDir.x, rayDir.x, rayDir.y * rayDir.y)), FLT_MIN_NRM));
    float3 Vdir      = rayDir * rayInvLen;

    float  NdotV_s = mad(-Vdir.z, N_spec.z, mad(-Vdir.x, N_spec.x, -(Vdir.y * N_spec.y)));
    float  NdotV_c = mad(-Vdir.z, N_coat.z, mad(-Vdir.x, N_coat.x, -(Vdir.y * N_coat.y)));
    float  NdotV   = max(asfloat(0x38d1b717u), abs(NdotV_s));

    uint   wetCfgWord = bufWetCfg.Load(504u + s129);
    float  wetHi      = f16tof32(wetCfgWord >> 16u);
    float  wetFactor  = saturate(legacy_mul(wetness, rcp_pos_inf(asfloat(0x3f010101u) - wetHi)));

    float  fuzzMask   = saturate(fuzzMaskA * fuzzMaskB);
    float  fuzzWeight = saturate(fuzzMask + fuzzMask);
    float  fuzzNum    = mad(fuzzWeight * fuzzWeight, asfloat(0x3dbb208eu), asfloat(0xbdc4f9d9u));
    float  fuzzDen    = asfloat(0x3e4ccccdu) * fuzzMask;
    float  fuzzExp    = exp2(fuzzNum * rcp(max(asfloat(0x38d1b717u), fuzzDen)));
    float  fuzzK      = (fuzzDen > 0.0f) ? ((0.25f * fuzzExp) * mad(fuzzExp, fuzzExp, 3.0f)) : 0.0f;

    float3 roughCfg  = asfloat(bufFrame.Load3(1588u + s128));
    float  rawRough  = saturate(roughCfg.x + roughIn);
    float  rough     = mad(roughCfg.z, roughCfg.y - rawRough, rawRough);
    float  alpha     = max(asfloat(0x3a83126fu), rough * rough);

    bool   hasCoat   = (wetFactor > 0.0f);
    float  coatRough = hasCoat ? mad(rough, -(wetFactor * wetFactor), rough) : 0.0f;

    float  specF0Mask = saturate(mad(16.5f, specF0.z, mad(16.5f, specF0.x, 16.5f * specF0.y)));

    if (hasCoat)
    {
        float3 wf0 = f0_dielectric_water(specF0);
        specF0     = mad(wetFactor, wf0 - specF0, specF0);
    }
    if (underwaterDepth > 0.0f)
    {
        specF0 = f0_dielectric_water(specF0);
    }

    // =========================================================================
    // 5. AREA DIFFUSE LUT, COOKIE ARRAY & PROJECTION / FLICKER TEXTURES
    // =========================================================================
    float  NdiffDotL = mad(N_diff.z, Ldir.z, mad(N_diff.x, Ldir.x, N_diff.y * Ldir.y));
    float  sqNdL     = sqrt(abs(NdiffDotL));
    float  lutU      = mad(select(NdiffDotL < 0.0f, -sqNdL, sqNdL), 0.5f, 0.5f);
    float  lutV      = sqrt(saturate(mad(rsqrt(r2OverD2), asfloat(0x3c257eb5u), asfloat(0xbc257eb5u))));
    float2 areaLut   = texAreaDiffLut.SampleLevel(sLinearClamp, float2(lutU, lutV), 0.0f).xy;

    float  diffAttA  = diffBase * areaLut.x;
    float  diffAttB  = diffBase * areaLut.y;
    float  specAtt   = legacy_mul(attVis, rcp(dist2));

    // Deferred light color + flicker UV load (coalesced Load3 at +80..88).
    uint3  l80      = bufSpotLights.Load3(min(lightBase + 80u, max0) + ts0);
    uint   lColWord = l80.x;
    float2 cookieUV = asfloat(l80.yz);
    float3 lColor   = float3(float(lColWord & 255u),
                             float((lColWord >> 8u) & 255u),
                             float((lColWord >> 16u) & 255u)) * RCP_255;

    uint cookieSlice = l16.w & 255u;
    if (cookieSlice != 255u)
    {
        float3 lTan   = asfloat(bufSpotLights.Load3(min(lightBase + 32u, max0) + ts0));
        float3 lBitan = float3(lTan.z * lDir.y - lTan.y * lDir.z,
                               lTan.x * lDir.z - lTan.z * lDir.x,
                               lTan.y * lDir.x - lTan.x * lDir.y);
        float  invPZ  = rcp(dot(lDir, Ldir) * l44.y);
        float  cU     = legacy_mul(dot(lBitan, Ldir) * l44.x, invPZ);
        float  cV     = legacy_mul(dot(lTan,   Ldir) * l44.x, invPZ);
        float3 cArr   = texCookieArray.SampleLevel(
                            sLinearClamp,
                            float3(mad(cU, 0.5f, 0.5f), mad(cV, -0.5f, 0.5f), float(cookieSlice)),
                            0.0f).xyz;
        lColor *= cArr;
    }

    // Projection / flicker texture: UVs depend solely on nointerpolation TEXCOORD2 (ddx==ddy==0 -> LOD 0).
    uint cookieTblIdx   = (l16.w >> 8u) & 65535u;
    uint cookieTblCount = bufWetCfg.Load(556u + s129);
    if (cookieTblIdx < cookieTblCount)
    {
        uint  ts1 = tsrv_bias(shiftWord, 1u);
        uint4 ct  = bufCookieTbl.Load4((cookieTblIdx << 4u) + ts1);
        float2 uv = asfloat(ct.xy) + cookieUV;

        Texture2D<float4> tCol  = ResourceDescriptorHeap[NonUniformResourceIndex(min(ct.z & 0x07FFFFFFu, NULL_SLOT))];
        Texture2D<float4> tMask = ResourceDescriptorHeap[NonUniformResourceIndex(min(ct.w & 0x07FFFFFFu, NULL_SLOT))];
        float3 cRgb = tCol.SampleLevel(sLinearWrap, uv, 0.0f).xyz;
        float  cMsk = tMask.SampleLevel(sLinearWrap, uv, 0.0f).x;
        lColor *= (cRgb * cMsk);
    }
    else if ((l80.y | l80.z) != 0u)
    {
        float3 cRgb = texCookieColDefault.SampleLevel(sLinearWrap, cookieUV, 0.0f).xyz;
        float  cMsk = texCookieMaskDefault.SampleLevel(sLinearWrap, cookieUV, 0.0f).x;
        lColor *= (cRgb * cMsk);
    }

    float3 lightRgb = lColor * l44.w;

    // =========================================================================
    // 6. BURLEY DIFFUSE, SHEEN/FUZZ, GGX SPECULAR & WET CLEARCOAT BRDF
    // =========================================================================
    float3 H_raw = Ldir - Vdir;
    float3 H     = H_raw * rsqrt(max(mad(H_raw.z, H_raw.z, mad(H_raw.x, H_raw.x, H_raw.y * H_raw.y)), FLT_MIN_NRM));

    float NspecDotH = saturate(mad(N_spec.z, H.z, mad(N_spec.x, H.x, N_spec.y * H.y)));
    float NcoatDotH = saturate(mad(N_coat.z, H.z, mad(N_coat.x, H.x, N_coat.y * H.y)));
    float LdotH     = saturate(mad(Ldir.z, H.z, mad(Ldir.x, H.x, Ldir.y * H.y)));
    float NspecDotL = saturate(mad(N_spec.z, Ldir.z, mad(N_spec.x, Ldir.x, N_spec.y * Ldir.y)));
    float NcoatDotL = saturate(mad(N_coat.z, Ldir.z, mad(N_coat.x, Ldir.x, N_coat.y * Ldir.y)));

    // Burley diffuse.
    float omV  = 1.0f - NdotV;
    float omV2 = omV * omV;
    float omV5 = (omV2 * omV2) * omV;

    float omL  = saturate(1.0f - NdiffDotL);
    float omL2 = omL * omL;
    float omL5 = (omL2 * omL2) * omL;

    float f90Sub  = (fuzzK == 0.0f) ? mad(alpha, 0.5f, -1.0f) : -0.5f;
    float burleyF = mad(omL5, f90Sub, 1.0f) * mad(f90Sub, omV5, 1.0f);
    float fd90Add = mad(LdotH * LdotH, alpha + alpha, -1.0f);
    float diffVal = mad(asfloat(0xbddc2d7du), alpha, RCP_PI) *
                    mad(mad(omL5 * omV5, fd90Add, mad(omL5, 1.0f, omV5)), (LdotH * LdotH) * (alpha + alpha), burleyF);

    float sheenVal = 0.0f;
    if (fuzzK > 0.0f)
    {
        float sT         = saturate((fuzzMask - 0.5f) * 2.0f);
        float g          = asfloat(0x3f666666u) * sT;
        float oneMinusG2 = mad(-g, g, 1.0f);
        diffVal         *= mad(asfloat(0xbf19999au), fuzzWeight, 1.0f);

        float negVdotL = mad(-Vdir.z, Ldir.z, mad(-Vdir.x, Ldir.x, -(Vdir.y * Ldir.y)));
        float hgDen    = mad(asfloat(0x3fe66666u) * sT, negVdotL, mad(g, g, 1.0f));
        float hgInv    = rcp(exp2(1.5f * log2(hgDen)));
        sheenVal       = (((RCP_PI * fuzzK) * mad(asfloat(0xbf5410bbu), sT, 1.0f)) * burleyF) *
                         mad(oneMinusG2, hgInv, 2.0f);
    }

    // Base GGX specular.
    float omLH  = 1.0f - LdotH;
    float omLH2 = omLH * omLH;
    float omLH4 = omLH2 * omLH2;
    float omLH5 = omLH4 * omLH;

    float a2     = alpha * alpha;
    float oneMa2 = mad(-alpha, alpha, 1.0f);
    float dDen   = mad(NspecDotH * alpha, NspecDotH * alpha, mad(-NspecDotH, NspecDotH, 1.0f));
    float dTerm  = alpha * rcp(dDen);
    float gV     = NspecDotL * sqrt(mad(NdotV * NdotV, oneMa2, a2));
    float gL     = NdotV * sqrt(mad(NspecDotL * NspecDotL, oneMa2, a2));
    float ggxK   = ((dTerm * dTerm) * (RCP_PI * NspecDotL)) * (0.5f * rcp(gL + gV));

    float3 fres     = mad(omLH5, specF0Mask - specF0, specF0);
    float3 specLobe = (fres * lightRgb) * ggxK;
    float3 diffLobe = diffVal * (1.0f - fres);

    // Optional wet clearcoat GGX lobe.
    if (hasCoat)
    {
        float ca      = max(asfloat(0x3a83126fu), coatRough * coatRough);
        float ca2     = ca * ca;
        float oneMca2 = mad(-ca, ca, 1.0f);
        float cdDen   = mad(NcoatDotH * ca, NcoatDotH * ca, mad(-NcoatDotH, NcoatDotH, 1.0f));
        float cdTerm  = ca * rcp(cdDen);
        float ncV     = min(1.0f, max(abs(NdotV_c), asfloat(0x38d1b717u)));
        float cgV     = NcoatDotL * sqrt(mad(ncV * ncV, oneMca2, ca2));
        float cgL     = ncV * sqrt(mad(NcoatDotL * NcoatDotL, oneMca2, ca2));
        float cGgxK   = ((cdTerm * cdTerm) * (RCP_PI * NcoatDotL)) * (0.5f * rcp(cgL + cgV));

        float cFres   = mad(omLH4, asfloat(0x3f7ae148u) * omLH, asfloat(0x3ca3d70au));
        float cWeight = cFres * wetFactor;
        float cTrans  = mad(-cFres, wetFactor, 1.0f);

        diffLobe *= cTrans;
        specLobe  = mad(cWeight * lightRgb, cGgxK, specLobe * cTrans);
    }

    // =========================================================================
    // 7. BENT-NORMAL OCCLUSION, INTERIOR MASK & FINAL EXPOSURE OUTPUT
    // =========================================================================
    bool  flagBit0 = (cbLight[1].z & 1u) != 0u;
    bool  skipBent = (l0.w < 0.0f) || flagBit0 || (((lColWord >> 24u) & 1u) != 0u);
    float bentOcc  = 1.0f;

    if (!skipBent)
    {
        float3 bRaw  = mad(texBentNormal.Load(int3(px, py, 0)).xyz, 2.0f, -1.0f);
        float  bLen2 = mad(bRaw.z, bRaw.z, mad(bRaw.x, bRaw.x, bRaw.y * bRaw.y));
        float  bInvL = rsqrt(bLen2);
        float  bLen  = saturate(sqrt(bLen2));

        if (bLen < 1.0f)
        {
            float3 bUnit = float3(legacy_mul(bRaw.x, bInvL),
                                  legacy_mul(bRaw.y, bInvL),
                                  legacy_mul(bRaw.z, bInvL));
            float3 bMix  = mad(bLen, N_diff - bUnit, bUnit);
            float3 bDir  = bMix * rsqrt(max(mad(bMix.z, bMix.z, mad(bMix.x, bMix.x, bMix.y * bMix.y)), FLT_MIN_NRM));
            float  bDotL = mad(bDir.z, Ldir.z, mad(bDir.x, Ldir.x, bDir.y * Ldir.y));

            float4 p31   = asfloat(cbBent[31]);
            float  occA  = min(1.0f, p31.y + saturate(legacy_mul(bLen - p31.x, rcp_pos_inf(1.0f - p31.x))));
            float  bVis  = 0.0f;
            if (bDotL != 0.0f)
            {
                float s = saturate(mad(-rcp_pos_inf(1.0f - p31.z), bLen - p31.z, 1.0f));
                bVis    = legacy_mul(bDotL, rcp_pos_inf(s));
            }
            float occB   = min(1.0f, p31.w + saturate(bVis));
            float occMin = min(occB, occA);
            bentOcc      = mad(fuzzWeight, 1.0f - occMin, occMin);
        }
    }

    float intMask  = 1.0f;
    float occFinal = bentOcc;
    if (flagBit0 && ((gbufFlags & 7u) != 2u))
    {
        float intTex = texInteriorMask.Load(int3(px, py, 0)).x;
        intMask      = max(((gbufFlags >> 3u) & 1u) != 0u ? 1.0f : 0.0f, intTex);
        occFinal     = intMask * bentOcc;
    }

    float  expScale  = asfloat(bufExp.Load(4u + srv_bias(shiftWord, 3u)));
    float  sheenVis  = (sheenVal * diffAttB) * intMask;
    float3 diffTotal = mad(diffLobe * diffAttA, occFinal, sheenVis);
    float3 specTotal = (specLobe * specAtt) * occFinal;

    float3 outRgb  = expScale * mad(diffTotal * lightRgb, albedo, specTotal);
    float3 lumaRgb = expScale * mad(diffTotal, lightRgb, specTotal);
    float  outA    = mad(LUMA_W.z, lumaRgb.z, mad(LUMA_W.x, lumaRgb.x, LUMA_W.y * lumaRgb.y));

    return float4(outRgb, outA);
}
