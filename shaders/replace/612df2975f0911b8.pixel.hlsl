// 612df2975f0911b8, pixel: TL_PS_NoDir_PBR_MATERIAL_EMISSIVE_42ad1e50
// Native Wave32-optimized, 100% bit-exact lossless promoted HLSL replacement.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245 / SamplerDescriptorHeap):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS, 16 DW on NV / 12 DW non-NV)
//   - b128..b131, space1: 4 native root CBVs (.cbvs, 8 DW) with direct static constant-bank indexing
//   - t128..t132, space1: 5 native root raw SRVs (.srvs, 10 DW)
//   - t0..t36,    space2: 37 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - s0..s4,     space0: 5 static immediate samplers (0 DW)
//   - ResourceDescriptorHeap[min(idx, NULL_SLOT)]: bindless light cookie / IES textures
//   - Total root signature: 35 DW <= 36 DW on NVIDIA (31 DW on non-NVIDIA).
//
// Key lossless optimizations vs translated GFX10->DXIL (4,832 IR insts, 197 BBs, 277 PHIs):
//   1. Native static CBV indexing on b128..b131 (keeps #2811 dynamic row-zero guard on b0 UserData).
//   2. Wave-uniform light-index hoisting (WaveReadLaneFirst) lets Blackwell place light struct fields
//      in Uniform Registers (UR) instead of per-lane VGPRs.
//   3. Collapses 6x GCN cube-face projection + inverse-projection round-trips (~330 insts) into direct
//      hardware TextureCube.SampleLevel(smp, dir, lod).
//   4. Replaces software integer division emulation in tiled shadow fine-atlas lookup with native u32 div.
//   5. Deduplicates the identical 235-inst caustics/ripple bilateral upsample block into a single pass
//      deferred until after the light loop (eliminates live worldXY/worldZ/near/far/rippleWeight VGPRs).
//   6. Factors SSS 3D-LUT evaluation out of the light loop (saves 4 live VGPRs across the light loop and
//      skips 2x texDiffLut3D.SampleLevel when no light contributes SSS).
//   7. Defers gbufAlbedo.rgb and texGbufEmissive RGB9E5 decode until post-loop (saves 6 live VGPRs across
//      the light loop and eliminates the duplicate bufExp exposure load).
//   8. Guards back-scatter Ltrans / rect back-normal work behind hasTrans (layerLobe > 0.0f).

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer Cb128 : register(b128, space1) { uint4 cb128[34];  }; // (0, 178)
cbuffer Cb129 : register(b129, space1) { uint4 cb129[173]; }; // (0, 177)
cbuffer Cb130 : register(b130, space1) { uint4 cb130[13];  }; // (1, 12)
cbuffer Cb131 : register(b131, space1) { uint4 cb131[2];   }; // (0, 180)

// Native promoted root raw SRVs (.srvs, space1; shift bits [9:0] in ud[0].x).
ByteAddressBuffer bufFrame   : register(t128, space1); // (0, 24) 2048 B, shift [1:0]
ByteAddressBuffer bufCam     : register(t129, space1); // (1,  4)   84 B, shift [3:2]
ByteAddressBuffer bufRim     : register(t130, space1); // (0, 44)  180 B, shift [5:4]
ByteAddressBuffer bufExp     : register(t131, space1); // (0, 21)   16 B, shift [7:6]
ByteAddressBuffer bufBentCfg : register(t132, space1); // (0, 22)  560 B, shift [9:8]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 37 contiguous entries = 1 root DW).
// Raw buffers t0..t7 pack 2-bit shifts at bits [31:16] of ud[0].x (zero overlap with [9:0]).
ByteAddressBuffer bufLights       : register(t0,  space2); // (0,  27) raw, stride 512, shift [31:30]
ByteAddressBuffer bufSpotCut      : register(t1,  space2); // (0,  10) raw, stride 8,   shift [29:28]
ByteAddressBuffer bufLightCol     : register(t2,  space2); // (0,  30) raw, stride 16,  shift [27:26]
ByteAddressBuffer bufShadowOff    : register(t3,  space2); // (1,   3) raw, stride 8,   shift [25:24]
ByteAddressBuffer bufEntityMat    : register(t4,  space2); // (0,   7) raw, stride 32,  shift [23:22]
ByteAddressBuffer bufEntityIdx    : register(t5,  space2); // (0,  42) raw, stride 48,  shift [21:20]
ByteAddressBuffer bufCausticSun   : register(t6,  space2); // (1,   0) raw, stride 340, shift [19:18]
ByteAddressBuffer bufCausticScale : register(t7,  space2); // (0,  29) raw, stride 12,  shift [17:16]

Texture2D<float4> texAreaDiffLut  : register(t8,  space2); // (0, 100)
Texture2D<uint4>  texShadowCoarse : register(t9,  space2); // (0, 121)
Texture2D<uint4>  texShadowFine   : register(t10, space2); // (0, 145)
Texture3D<uint4>  texLightGrid    : register(t11, space2); // (1,  10)
Texture2D<float4> texHalfDepth    : register(t12, space2); // (0, 110)
Texture2D<float4> texRipplePat    : register(t13, space2); // (0, 155)
Texture2D<float4> texRippleFlow   : register(t14, space2); // (0,  84)
Texture2D<float4> texDiffLut3D    : register(t15, space2); // (0,  93)
Texture2D<uint4>  texGbufFlags    : register(t16, space2); // (0,  54) tex2du (.y uint flags)
Texture2D<float4> texAmbFar2      : register(t17, space2); // (0,  55)
Texture2D<float4> texIndirDiff    : register(t18, space2); // (0,  57)
Texture2D<uint4>  texWaterMask    : register(t19, space2); // (0,  61)
Texture2D<float4> texAmbFar1      : register(t20, space2); // (0,  67)
Texture2D<float4> texGbufAlbedo   : register(t21, space2); // (0,  73)
Texture2D<float4> texWaterDepth2  : register(t22, space2); // (0,  83)
Texture2D<float4> texGbufSpecF0   : register(t23, space2); // (0,  94)
Texture2D<float4> texAmbNear1     : register(t24, space2); // (0, 116)
Texture2D<float4> texGbufDepth    : register(t25, space2); // (0, 124)
Texture2D<float4> texGbufEntity   : register(t26, space2); // (0, 125)
Texture2D<float4> texIndirSpec    : register(t27, space2); // (0, 126)
Texture2D<float4> texBrdfLut      : register(t28, space2); // (0, 132)
Texture2D<float4> texBentNormal   : register(t29, space2); // (0, 134)
Texture2D<float4> texGbufNorm     : register(t30, space2); // (0, 146)
Texture1D<float4> texWaterTrans   : register(t31, space2); // (0, 153)
Texture2D<float4> texAmbNear2     : register(t32, space2); // (0, 156)
Texture2D<float4> texInteriorMask : register(t33, space2); // (0, 160)
Texture2D<float4> texWaterDepth1  : register(t34, space2); // (0, 164)
Texture2D<float4> texCausticMask  : register(t35, space2); // (1,   9)
Texture2D<float4> texGbufEmissive : register(t36, space2); // (0, 158) RGB9E5 emissive

// Static immediate samplers (space0, 0 root DW).
SamplerState sLinearClampMipPt : register(s0, space0); // filter=20, clamp
SamplerState sLinearClamp      : register(s1, space0); // filter=21, clamp
SamplerState sLinearWrap       : register(s2, space0); // filter=21, wrap
SamplerState sLinearBorder     : register(s3, space0); // filter=21, border
SamplerState sPointClamp       : register(s4, space0); // filter=0,  clamp

static const uint  RAW_CLAMP   = 2147483584u;
static const float FLT_MIN_NRM = asfloat(0x00800000u); // 1.17549435e-38
static const float RCP_255     = asfloat(0x3b808081u); // 1.0 / 255.0
static const float RCP_PI      = asfloat(0x3ea2f983u); // 1.0 / pi
static const float3 LUMA_W     = float3(asfloat(0x3e59999au), asfloat(0x3f372474u), asfloat(0x3d93a92au));

struct PsOut
{
    float4 target0 : SV_Target0;
    uint   target1 : SV_Target1;
};

uint srv_bias(uint sw, uint idx)   { return ((sw >> (idx << 1u)) & 3u) << 2u; }
uint tsrv_bias(uint sw, uint treg) { return ((sw >> (30u - (treg << 1u))) & 3u) << 2u; }

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float frac_gcn(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3f7fffffu), f);
}

float unpack_f16_lo(uint u) { return f16tof32(u & 0xFFFFu); }
float unpack_f16_hi(uint u) { return f16tof32(u >> 16u); }

float3 sample_cube_heap(uint texIdx, SamplerState smp, float3 dir, float lod)
{
    TextureCube<float4> t = ResourceDescriptorHeap[min(texIdx, NULL_SLOT)];
    return t.SampleLevel(smp, dir, lod).xyz;
}

float3 sample_2d_heap(uint texIdx, SamplerState smp, float2 uv, float lod)
{
    Texture2D<float4> t = ResourceDescriptorHeap[min(texIdx, NULL_SLOT)];
    return t.SampleLevel(smp, uv, lod).xyz;
}

// Bit-exact polynomial acos(-x) used by rectangular area-light spherical-quad integral.
float acos_neg_poly(float x)
{
    float a = abs(x);
    float p = mad(a, asfloat(0xbb8edf71u), asfloat(0x3c9f7a3du));
    p = mad(p, a, asfloat(0xbd38da84u));
    p = mad(p, a, asfloat(0x3db42b3cu));
    p = mad(p, a, asfloat(0xbe5bae85u));
    p = mad(p, a, asfloat(0x3fc90fdbu));
    float s = sqrt(1.0f - a);
    return select(x < 0.0f, p * s, mad(-p, s, asfloat(0x40490fdbu)));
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

// Returns float2(frontDiffLut, backDiffLut).
float2 eval_area_diff_lut(float NdotL, float rsqrtSolidAngle)
{
    float s = sqrt(abs(NdotL));
    float u = mad(select(NdotL < 0.0f, -s, s), 0.5f, 0.5f);
    float v = sqrt(saturate(mad(rsqrtSolidAngle, asfloat(0x3c257eb5u), asfloat(0xbc257eb5u))));
    return texAreaDiffLut.SampleLevel(sLinearClampMipPt, float2(u, v), 0.0f).xy;
}

// Unified caustics & rain-ripple bilateral upsample (deduplicated single pass, run post-loop).
void eval_caustics_ripples(
    uint px, uint py, float px_f, float py_f,
    float2 screenSize, float2 invScreenSize,
    float linDepth,
    float3 N, float2 worldXY, float worldZ,
    uint sw,
    out float outRipple, out float outCaustic)
{
    outRipple  = 0.0f;
    outCaustic = 0.0f;

    float cScale = asfloat(cb128[29].z);
    float rScale = asfloat(cb128[29].w);
    if (cScale <= 0.0f && rScale <= 0.0f)
        return;

    float2 gUV = float2(px_f + 1.0f, py_f + 1.0f) * invScreenSize;
    uint4 g = asuint(texCausticMask.GatherRed(sLinearClampMipPt, gUV));

    float4 a4 = saturate(float4((g >> 6u)  & 31u) * asfloat(0x3d042108u));
    float4 b4 = saturate(float4((g >> 11u) & 31u) * asfloat(0x3d042108u));

    bool anyA = (a4.x > 0.0f) || (a4.y > 0.0f) || (a4.z > 0.0f) || (a4.w > 0.0f);
    bool anyB = (b4.x > 0.0f) || (b4.y > 0.0f) || (b4.z > 0.0f) || (b4.w > 0.0f);
    if (!anyA && !anyB)
        return;

    float2 camPlanes   = asfloat(bufCam.Load2(52u + srv_bias(sw, 1u)));
    float nearZ        = camPlanes.x;
    float farZ         = camPlanes.y;
    float farMinusNear = farZ - nearZ;
    float nearFar      = farZ * nearZ;

    uint maxX = uint(screenSize.x - 1.0f);
    uint maxY = uint(screenSize.y - 1.0f);
    uint x0 = min(maxX, px & ~1u);
    uint y0 = min(maxY, py & ~1u);
    uint x1 = min(maxX, (px & ~1u) + 2u);
    uint y1 = min(maxY, (py & ~1u) + 2u);

    float d11 = texHalfDepth.Load(int3(x1, y1, 0)).x;
    float d00 = texHalfDepth.Load(int3(x0, y0, 0)).x;
    float d01 = texHalfDepth.Load(int3(x0, y1, 0)).x;
    float d10 = texHalfDepth.Load(int3(x1, y0, 0)).x;

    float thresh = 0.125f * max(asfloat(0x3727c5acu), linDepth);
    float fx = frac_gcn(0.5f * px_f);
    float fy = frac_gcn(0.5f * py_f);
    float omx = 1.0f - fx;
    float omy = 1.0f - fy;

    float w11 = (fy * fx)   * select(abs(mad(nearFar, rcp(mad(farMinusNear, d11, nearZ)), -linDepth)) < thresh, 1.0f, 0.0f);
    float w00 = (omy * omx) * select(abs(mad(nearFar, rcp(mad(farMinusNear, d00, nearZ)), -linDepth)) < thresh, 1.0f, 0.0f);
    float w01 = (omx * fy)  * select(abs(mad(nearFar, rcp(mad(farMinusNear, d01, nearZ)), -linDepth)) < thresh, 1.0f, 0.0f);
    float w10 = (omy * fx)  * select(abs(mad(nearFar, rcp(mad(farMinusNear, d10, nearZ)), -linDepth)) < thresh, 1.0f, 0.0f);

    float4 c4 = saturate(float4(g & 63u) * asfloat(0x3c820821u));

    float wSum = (w01 + w11) + (w10 + w00);
    float invW = rcp(wSum);

    float cNum = mad(c4.z, w10, mad(c4.w, w00, mad(c4.x, w01, c4.y * w11)));
    float aNum = mad(a4.z, w10, mad(a4.w, w00, mad(a4.x, w01, a4.y * w11)));
    float bNum = mad(b4.z, w10, mad(b4.w, w00, mad(b4.x, w01, b4.y * w11)));

    float cAvg      = saturate(legacy_mul(cNum, invW));
    float oneMinusC = saturate(legacy_mul(-cNum, invW) + 1.0f);
    float aAvg      = saturate(legacy_mul(aNum, invW));
    float bAvg      = saturate(legacy_mul(bNum, invW));

    float cBias = cAvg + asfloat(0x3e4ccccdu);
    float cCurve = mad(rcp(cBias * cBias), asfloat(0x3d23d70au), asfloat(0xbcea4a8cu));
    float blendCurve = mad(asfloat(cb128[30].z), cCurve - oneMinusC, oneMinusC);

    outCaustic = (cScale * aAvg) * blendCurve;
    outRipple  = rScale * (oneMinusC * bAvg);

    if (outCaustic > 0.0f || outRipple > 0.0f)
    {
        float nzW = saturate((abs(N.z) - 0.5f) * 2.0f);
        float nxW = saturate((abs(N.x) - 0.5f) * 2.0f);
        float nyW = saturate((abs(N.y) - 0.5f) * 2.0f);

        float zScaled = legacy_mul(worldZ, exp2(mad(-asfloat(cb128[30].y), cAvg, -0.5f)));

        uint  s128     = srv_bias(sw, 0u);
        uint  frameIdx = bufFrame.Load(1520u + s128) & 63u;
        float timeVal  = asfloat(bufFrame.Load(1544u + s128));
        float frameOff = asfloat(0x40b2d2d8u) * float(frameIdx);

        float ign0 = frac_gcn(mad(asfloat(0x3d897143u), px_f + frameOff, asfloat(0x3bbf4590u) * (py_f + frameOff)));
        float ign  = frac_gcn(asfloat(0x4253ee82u) * ign0);
        float wXY  = nxW + nyW;
        float pick = (wXY + nzW) * ign;

        bool pickX  = (pick < nxW);
        bool pickXY = pickX || (pick < wXY);
        float projU = select(pickX,  worldXY.y, worldXY.x);
        float projV = select(pickXY, zScaled,   worldXY.y);

        float rippleScale = asfloat(cb129[118].y);
        float rippleMipK  = asfloat(cb129[118].w);
        float rippleGain  = asfloat(cb129[117].w);
        float rippleDist  = asfloat(cb129[172].w);
        float timeShift   = asfloat(0x3cc391d1u) * timeVal;

        float2 flowUV = float2(rippleScale * projU, mad(rippleScale, projV, timeShift)) * asfloat(0x3d99999au);
        float2 flow   = texRippleFlow.SampleLevel(sLinearWrap, flowUV, 0.0f).yz;

        float mipLod = max(0.0f, log2(mad(rippleDist * cAvg, rippleMipK, 1.0f)));
        float2 uvA = float2(mad(rippleScale, projU, 0.5f) - timeShift - flow.x,
                            mad(rippleScale, projV, 0.5f) - flow.y);
        float2 uvB = float2(mad(rippleScale, projU, timeShift) + flow.x,
                            mad(rippleScale, projV, flow.y));

        float pat = 0.5f * (texRipplePat.SampleLevel(sLinearWrap, uvA, mipLod).z +
                            texRipplePat.SampleLevel(sLinearWrap, uvB, mipLod).z);
        float mod = rippleGain * pat;
        outRipple  *= mod;
        outCaustic *= mod;
    }
}

PsOut main(float4 svPos : SV_Position)
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow   = WaveReadLaneFirst(asuint(svPos.w)) >> 31u;
    uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);

    uint px   = uint(svPos.x);
    uint py   = uint(svPos.y);
    float pxC = float(px) + 0.5f;
    float pyC = float(py) + 0.5f;

    // Early GBuffer loads (albedo.rgb and emissive are deferred post-loop to cut live VGPRs).
    float4 gbufNorm   = texGbufNorm.Load(int3(px, py, 0));
    float4 gbufEntity = texGbufEntity.Load(int3(px, py, 0));
    uint   gbufFlags  = texGbufFlags.Load(int3(px, py, 0)).y;
    float4 gbufSpecF0 = texGbufSpecF0.Load(int3(px, py, 0));
    float  rawDepth   = texGbufDepth.Load(int3(px, py, 0)).x;

    // Camera / projection constants from root SRVs (wave-uniform).
    uint s128 = srv_bias(shiftWord, 0u);
    uint s129 = srv_bias(shiftWord, 1u);
    float2 invScreen  = asfloat(bufCam.Load2(76u + s129));
    uint2  wmDims     = bufFrame.Load2(900u + s128);
    uint   frameFlags = bufFrame.Load(1804u + s128);

    uint waterWord    = texWaterMask.Load(int3(min(wmDims.x - 1u, px), min(wmDims.y - 1u, py >> 4u), 0)).x;
    bool isUnderwater = (waterWord & (1u << (py & 15u))) != 0u;

    // Non-overlapping 16B-aligned camera basis + near/far loads.
    float4 cam16 = asfloat(bufCam.Load4(16u + s129)); // 16,20,24,28
    float4 cam32 = asfloat(bufCam.Load4(32u + s129)); // 32,36,40,44
    float3 cam48 = asfloat(bufCam.Load3(48u + s129)); // 48,52,56

    float ndcX = mad(pxC + pxC, invScreen.x, -1.0f);
    float ndcY = mad(-(pyC + pyC), invScreen.y, 1.0f);
    float3 rayDir;
    rayDir.x = mad(cam16.x, ndcX, mad(ndcY, cam16.y, cam16.z));
    rayDir.y = mad(cam16.w, ndcX, mad(cam32.x, ndcY, cam32.y));
    rayDir.z = mad(cam32.z, ndcX, mad(cam32.w, ndcY, cam48.x));

    float3 N        = decode_oct_normal(gbufNorm.yzw);
    uint   entityID = (uint(255.0f * gbufEntity.w) << 8u) | uint(255.0f * gbufEntity.z);
    float3 specF0   = (gbufSpecF0.xyz * gbufSpecF0.xyz) * mad(-gbufSpecF0.xyz, gbufSpecF0.xyz, 2.0f);

    // Precompute entity sub-index & flags once when entityID != 65535 (eliminates 3-5 redundant loads).
    uint entitySubIdx = 0u;
    uint entityFlags  = 0u;
    bool hasEntity = (entityID != 65535u);
    if (hasEntity)
    {
        uint s4 = tsrv_bias(shiftWord, 4u);
        uint s5 = tsrv_bias(shiftWord, 5u);
        uint off5 = min(entityID * 48u + 12u, RAW_CLAMP - s5) + s5;
        entitySubIdx = bufEntityIdx.Load(off5) >> 16u;
        entityFlags  = bufEntityMat.Load((entitySubIdx << 5u) + 4u + s4);
    }

    // Entity wetness / transmission factor.
    bool flag21Zero = ((frameFlags & 0x200000u) == 0u);
    float entityFactor = 0.0f;
    if (!flag21Zero)
    {
        uint matClass = gbufFlags & 7u;
        if (matClass == 2u)
        {
            float gbufAlbedoW = texGbufAlbedo.Load(int3(px, py, 0)).w;
            entityFactor = float((uint(255.0f * gbufAlbedoW) >> 7u) & 1u);
        }
        else if (matClass == 0u || (gbufFlags & 3u) == 1u)
        {
            uint s4 = tsrv_bias(shiftWord, 4u);
            uint subIdx = entitySubIdx;
            if (!hasEntity)
            {
                uint s5 = tsrv_bias(shiftWord, 5u);
                uint off5 = min(entityID * 48u + 12u, RAW_CLAMP - s5) + s5;
                subIdx = bufEntityIdx.Load(off5) >> 16u;
            }
            uint matByte = bufEntityMat.Load((subIdx << 5u) + 24u + s4) & 255u;
            entityFactor = float(matByte) * RCP_255;
        }
    }

    // Linear depth & view-space position.
    float depth        = asfloat(asuint(rawDepth) & 0x7FFFFFFFu);
    float nearZ        = cam48.y;
    float farZ         = cam48.z;
    float farMinusNear = farZ - nearZ;
    float nearFar      = farZ * nearZ;
    float linDepth     = legacy_mul(nearFar, rcp(mad(farMinusNear, depth, nearZ)));
    float3 viewPos     = rayDir * linDepth;

    // Underwater column depth.
    float underwaterDepth = 0.0f;
    if (isUnderwater)
    {
        float fallbackZ = asfloat(cb129[147].x);
        if (fallbackZ == -1.0f)
            fallbackZ = asfloat(cb129[116].w);

        float wd1 = texWaterDepth1.Load(int3(px, py, 0)).x;
        float wd2 = texWaterDepth2.Load(int3(px, py, 0)).x;
        float waterZ = -1000.0f;
        if (wd1 > 0.0f || wd2 > 0.0f)
        {
            if (wd2 > wd1)
            {
                waterZ = asfloat(bufFrame.Load(880u + s128));
            }
            else
            {
                float wdLin = legacy_mul(nearFar, rcp(mad(farMinusNear, wd1, nearZ)));
                waterZ = mad(wdLin, rayDir.z, -asfloat(cb130[12].z));
            }
        }
        if (!(-1000.0f < waterZ || -1000.0f > waterZ))
            waterZ = fallbackZ;
        underwaterDepth = max((asfloat(cb130[12].z) - viewPos.z) + waterZ, asfloat(0x38d1b717u));
    }

    // World-space ambient / underwater extinction map.
    uint   ambFlags = cb129[115].w;
    float3 amb0 = asfloat(cb129[115].xyz);
    float3 amb1 = asfloat(cb129[116].xyz);
    if ((ambFlags & 8u) != 0u)
    {
        float2 worldXY = viewPos.xy - asfloat(cb130[12].xy);
        float4 r0 = asfloat(cb131[0]);
        float4 r1 = asfloat(cb131[1]);
        float2 uvNear = float2(legacy_mul(worldXY.x - r1.x, rcp(r1.z)),
                               mad(-(worldXY.y - r1.y), rcp(r1.w), 1.0f));
        float2 uvFar  = float2(legacy_mul(worldXY.x - r0.x, rcp(r0.z)),
                               mad(-(worldXY.y - r0.y), rcp(r0.w), 1.0f));

        float4 near1 = texAmbNear1.SampleLevel(sLinearClampMipPt, uvNear, 0.0f);
        float4 far1  = texAmbFar1.SampleLevel(sLinearClampMipPt,  uvFar,  0.0f);
        float4 near2 = texAmbNear2.SampleLevel(sLinearClampMipPt, uvNear, 0.0f);
        float4 far2  = texAmbFar2.SampleLevel(sLinearClampMipPt,  uvFar,  0.0f);

        float2 halfExt = r1.zw * 0.5f;
        float ex = saturate(legacy_mul(abs((worldXY.x - halfExt.x) - r1.x), rcp(halfExt.x)));
        float ey = saturate(legacy_mul(abs((worldXY.y - halfExt.y) - r1.y), rcp(halfExt.y)));
        float s  = saturate(asfloat(0x40a00001u) * (max(ex, ey) + asfloat(0xbf4ccccdu)));
        float w  = (s * s) * mad(-2.0f, s, 3.0f);

        float4 b0 = mad(w, far1 - near1, near1);
        float4 b1 = mad(w, far2 - near2, near2);
        amb0 = b0.xyz * b0.w;
        amb1 = b1.xyz * b1.w;

        if ((ambFlags & 40u) == 40u)
        {
            amb0 *= asfloat(cb129[115].xyz);
            amb1 *= asfloat(cb129[116].xyz);
        }
    }
    if ((ambFlags & 16u) != 0u)
    {
        float t = asfloat(cb129[112].w);
        amb0 = mad(t, asfloat(cb129[112].xyz) - amb0, amb0);
        amb1 = mad(t, asfloat(cb129[113].xyz) - amb1, amb1);
    }
    float3 waterExtinction = max(amb0, amb1);

    // Translucency / scatter-layer parameters (EMISSIVE material: guarded by gbufSpecF0.w > 0).
    float layerOpen = 1.0f;
    float layerG    = 0.0f;
    float layerLobe = 0.0f;
    if (gbufSpecF0.w > 0.0f)
    {
        float layer    = saturate((1.0f - gbufEntity.y) * gbufSpecF0.w);
        float thin     = asfloat(0x3e4ccccdu) * layer;
        float twoLayer = saturate(layer + layer);
        float e = exp2(rcp(max(asfloat(0x38d1b717u), thin)) *
                       mad(twoLayer * twoLayer, asfloat(0x3dbb208eu), asfloat(0xbdc4f9d9u)));
        layerLobe = select(thin > 0.0f, (0.25f * e) * mad(e, e, 3.0f), 0.0f);
        layerOpen = mad(asfloat(0xbf19999au), twoLayer, 1.0f);
        layerG    = asfloat(0x3f666666u) * saturate((layer - 0.5f) * 2.0f);
    }
    bool hasTrans = (layerLobe > 0.0f);

    // View vector, reflection vector, and roughness.
    float3 roughCfg   = asfloat(bufFrame.Load3(1588u + s128));
    float  rawRough   = saturate((1.0f - gbufNorm.x) + roughCfg.x);
    float  rough      = mad(roughCfg.z, roughCfg.y - rawRough, rawRough);
    float  alpha      = max(asfloat(0x3a83126fu), rough * rough);
    float  roughRemap = saturate(asfloat(0x3f8b2164u) * (rough + asfloat(0xbda3d70au)));

    float rayInvLen = rsqrt(mad(rayDir.z, rayDir.z, mad(rayDir.x, rayDir.x, rayDir.y * rayDir.y)));
    float3 Vdir = float3(legacy_mul(rayDir.x, rayInvLen),
                         legacy_mul(rayDir.y, rayInvLen),
                         legacy_mul(rayDir.z, rayInvLen));
    float VdotN_neg = mad(-Vdir.z, N.z, mad(-Vdir.x, N.x, -(Vdir.y * N.y)));
    float VdotN_pos = mad( Vdir.z, N.z, mad( Vdir.x, N.x,   Vdir.y * N.y));
    float NdotV     = max(asfloat(0x38d1b717u), abs(VdotN_neg));
    float NdotV2    = NdotV * NdotV;
    float ggxVTerm  = sqrt(mad(NdotV2, mad(-alpha, alpha, 1.0f), alpha * alpha));

    float twoVdotN = VdotN_pos * 2.0f;
    float3 Rdir = float3(mad(rayInvLen, rayDir.x, -(twoVdotN * N.x)),
                         mad(rayInvLen, rayDir.y, -(twoVdotN * N.y)),
                         mad(rayInvLen, rayDir.z, -(twoVdotN * N.z)));

    float specF0Mask = saturate(mad(16.5f, specF0.z, mad(16.5f, specF0.x, 16.5f * specF0.y)));

    // Underwater dielectric F0 adjustment.
    if (underwaterDepth > 0.0f)
    {
        float3 sq  = sqrt(specF0);
        float3 num = mad(asfloat(0x40151eb8u), sq, asfloat(0xbea8f5c4u));
        float3 den = mad(asfloat(0xbea8f5c4u), sq, asfloat(0x40151eb8u));
        float3 f   = saturate(float3(legacy_mul(num.x, rcp(den.x)),
                                     legacy_mul(num.y, rcp(den.y)),
                                     legacy_mul(num.z, rcp(den.z))));
        specF0 = f * f;
    }

    // Desaturation factor for flagged entities.
    float desatFactor = (hasEntity && (((entityFlags >> 2u) & 1u) != 0u)) ? asfloat(cb128[30].w) : 0.0f;

    // Interior mask.
    float interiorTex  = texInteriorMask.Load(int3(px, py, 0)).x;
    float interiorMask = max(select(((gbufFlags >> 3u) & 1u) != 0u, 1.0f, 0.0f), interiorTex);

    // =========================================================================
    // TILED LOCAL LIGHT LOOP
    // =========================================================================
    float3 diffAcc = 0.0f;
    float2 sssSum  = 0.0f;
    float3 specAcc = 0.0f;

    uint tileX    = px >> 3u;
    uint tileY    = py >> 3u;
    uint lightHdr = texLightGrid.Load(int4(tileX, tileY, 0, 0)).x;

    if (lightHdr != 0xFFFFFFFFu)
    {
        uint minBucket = WaveActiveMin(lightHdr & 0xFFFFu);
        uint maxBucket = WaveActiveMax(lightHdr >> 16u);

        if (minBucket <= maxBucket)
        {
            bool isMat1 = ((gbufFlags & 3u) == 1u);
            uint shadowHalfMode = cb128[8].z & 1u;
            uint shadowAtlasW   = cb128[5].x;
            uint maxBuckets     = min(maxBucket, minBucket + 127u);

            for (uint bucket = minBucket; bucket <= maxBuckets; ++bucket)
            {
                uint laneMask = texLightGrid.Load(int4(tileX, tileY, bucket + 1u, 0)).x;
                uint waveMask = WaveActiveBitOr(laneMask);

                while (waveMask != 0u)
                {
                    uint bit     = firstbitlow(waveMask);
                    uint bitMask = 1u << (bit & 31u);
                    waveMask    ^= bitMask;

                    if ((laneMask & bitMask) == 0u)
                        continue;

                    // Wave-uniform light index -> enables Blackwell UR register allocation for light records.
                    uint lightIdx  = WaveReadLaneFirst((bucket << 5u) + bit);
                    uint lightBase = lightIdx << 9u;
                    uint s0        = tsrv_bias(shiftWord, 0u);

                    // Step 1: Load l16 (base+16..28, l16.z == lFlags) for cheapest visibility cull first.
                    uint4 l16    = bufLights.Load4(min(lightBase + 16u + s0, RAW_CLAMP));
                    uint  lFlags = l16.z;

                    bool isBit17Zero = ((lFlags & 0x20000u) == 0u);
                    if (!isBit17Zero && !isMat1)
                        continue;

                    bool flag26 = ((lFlags >> 26u) & 1u) != 0u;
                    if (flag26 && (!isBit17Zero || isMat1))
                        continue;

                    float atten = 1.0f;
                    if (!flag21Zero)
                    {
                        if (((lFlags >> 22u) & 1u) != 0u) atten = entityFactor;
                        if (((lFlags >> 23u) & 1u) != 0u) atten = 1.0f - entityFactor;
                    }
                    if (((lFlags >> 20u) & 1u) != 0u) atten *= interiorMask;
                    if (((lFlags >> 21u) & 1u) != 0u) atten *= (1.0f - interiorMask);

                    // Load l0 (lPos.xyz + invRadSq in l0.w).
                    uint4  l0      = bufLights.Load4(min(lightBase + s0, RAW_CLAMP));
                    float3 lPos    = asfloat(l0.xyz);
                    float3 toLight = lPos - viewPos;

                    if ((lFlags & 0x01000000u) != 0u)
                    {
                        uint nPlanes = bufLights.Load(min(lightBase + 60u + s0, RAW_CLAMP)) >> 24u;
                        float clipVis = 1.0f;
                        uint nMax = min(nPlanes, 128u);
                        for (uint p = 0u; p < nMax; ++p)
                        {
                            float4 pl = asfloat(bufLights.Load4(min(lightBase + 160u + (p << 5u), RAW_CLAMP - s0) + s0));
                            float d = saturate(mad(-toLight.z, pl.z, mad(-toLight.x, pl.x, (-toLight.y) * pl.y)) + pl.w);
                            clipVis *= d * d;
                        }
                        if (((lFlags >> 27u) & 1u) != 0u)
                            clipVis = 1.0f - clipVis;
                        atten *= clipVis;
                    }

                    if (!(atten > 0.0f || atten < 0.0f))
                        continue;

                    // Step 2: Tiled shadow lookup with native integer division.
                    uint4 l80 = bufLights.Load4(min(lightBase + 80u + s0, RAW_CLAMP));
                    uint shadowIdx = l80.y & 511u;
                    float shadow = 1.0f;
                    if (shadowIdx != 511u)
                    {
                        uint s3 = tsrv_bias(shiftWord, 3u);
                        int2 sOff = asint(bufShadowOff.Load2((shadowIdx << 3u) + s3));
                        int sx = int(px) + sOff.x;
                        int sy = int(py) + sOff.y;
                        uint tileVal = texShadowCoarse.Load(int3(sx / 8, sy / 8, 0)).x;
                        if (tileVal <= 255u)
                        {
                            shadow = float(tileVal) * rcp(shadowHalfMode != 0u ? 15.0f : 255.0f);
                        }
                        else
                        {
                            uint fineIdx = tileVal - 256u;
                            uint tileRow = fineIdx / shadowAtlasW;
                            uint tileCol = fineIdx - tileRow * shadowAtlasW;
                            uint fx = tileCol * (shadowHalfMode != 0u ? 4u : 8u) +
                                      ((px >> shadowHalfMode) & (shadowHalfMode != 0u ? 3u : 7u));
                            uint fy = (tileRow << 3u) | (py & 7u);
                            uint packed = texShadowFine.Load(int3(fx, fy, 0)).x;
                            if (shadowHalfMode == 0u)
                            {
                                shadow = float(packed) * RCP_255;
                            }
                            else
                            {
                                uint nib = ((px & 1u) != 0u) ? ((packed >> 4u) & 15u) : (packed & 15u);
                                shadow = float(nib) * asfloat(0x3d888889u);
                            }
                        }
                    }

                    uint2 l96 = bufLights.Load2(min(lightBase + 96u + s0, RAW_CLAMP));
                    atten *= mad(RCP_255 * (shadow - 1.0f), float(l96.x >> 24u), 1.0f);
                    if (!(atten > 0.0f || atten < 0.0f))
                        continue;

                    // Step 3: Deferred loads (ONLY for unshadowed, visible lights!).
                    uint4 l64 = bufLights.Load4(min(lightBase | 64u, RAW_CLAMP - s0) + s0);
                    uint4 l32 = bufLights.Load4(min(lightBase + 32u + s0, RAW_CLAMP));
                    uint4 l48 = bufLights.Load4(min(lightBase + 48u + s0, RAW_CLAMP));

                    float roughBoost  = float(l64.w >> 24u) * RCP_255;
                    float lRough      = rough;
                    float lAlpha      = alpha;
                    float lGgxVTerm   = ggxVTerm;
                    float lRoughRemap = roughRemap;
                    if (roughBoost > 0.0f)
                    {
                        lRough      = mad(roughBoost, 1.0f - rough, rough);
                        lAlpha      = max(asfloat(0x3a83126fu), lRough * lRough);
                        lGgxVTerm   = sqrt(mad(NdotV2, mad(-lAlpha, lAlpha, 1.0f), lAlpha * lAlpha));
                        lRoughRemap = saturate(asfloat(0x3f8b2164u) * (lRough + asfloat(0xbda3d70au)));
                    }

                    // Orthonormal light basis.
                    float3 lDirRaw = float3(unpack_f16_lo(l16.y), unpack_f16_hi(l16.y), unpack_f16_lo(lFlags));
                    float3 lDir    = lDirRaw * rsqrt(max(dot(lDirRaw, lDirRaw), FLT_MIN_NRM));

                    float3 lTanRaw = float3(unpack_f16_lo(l32.x), unpack_f16_hi(l32.x), unpack_f16_lo(l32.y));
                    float3 lTan    = lTanRaw * rsqrt(max(dot(lTanRaw, lTanRaw), FLT_MIN_NRM));
                    float3 lBitan  = float3(lTan.z * lDir.y - lTan.y * lDir.z,
                                            lTan.x * lDir.z - lTan.z * lDir.x,
                                            lTan.y * lDir.x - lTan.x * lDir.y);

                    float lRadius   = unpack_f16_lo(l32.w);
                    uint  lightType = lFlags >> 30u;

                    float dist2  = mad(toLight.z, toLight.z, mad(toLight.x, toLight.x, toLight.y * toLight.y));
                    float invD   = rsqrt(max(dist2, FLT_MIN_NRM));
                    float3 Lcenter = toLight * invD;
                    float  toLightDotDir = mad(lDir.z, toLight.z, mad(lDir.x, toLight.x, lDir.y * toLight.y));
                    float  NdotLc = mad(N.z, Lcenter.z, mad(N.x, Lcenter.x, N.y * Lcenter.y));

                    uint  cookieIdx = l48.x & 0xFFFFFFu;
                    uint  iesIdx    = l64.w & 0xFFFFFFu;
                    bool  hasCookie = (cookieIdx != 0u);
                    bool  hasIes    = (iesIdx != 0u);

                    float invRadSq   = unpack_f16_lo(l0.w);
                    float distFadeA  = unpack_f16_lo(l48.w);
                    float distFadeB  = asfloat(l48.z);
                    float solidScale = asfloat(l80.z);

                    // Outputs of light-shape evaluation.
                    float  shapeDist2    = dist2;
                    float3 Ldiff         = Lcenter;
                    float3 Lspec         = Lcenter;
                    float3 Ltrans        = Lcenter;
                    float  specInvLen    = 1.0f;
                    float  specAtten     = 0.0f;
                    float  diffAtten     = 0.0f;
                    float  diffBackAtten = 0.0f;
                    float  diffAreaScale = 0.0f;
                    float3 cookieCol     = 1.0f;
                    float3 iesSpecCol    = 1.0f;
                    float3 iesDiffCol    = 1.0f;

                    if (lightType == 1u)
                    {
                        // === SPOT / DISK LIGHT ===
                        float radSq = lRadius * lRadius;
                        float diskOff = float(l64.x >> 24u) * RCP_255;
                        float3 diskCenter = mad(lDir, diskOff, lPos);
                        float3 toDisk = diskCenter - viewPos;
                        float  toDiskLen2 = dot(toDisk, toDisk);
                        float  toDiskDotDir = dot(lDir, toDisk);

                        float3 perp = mad(lDir, toLightDotDir, -toLight);
                        float  perpDist = sqrt(dot(perp, perp));
                        float  axialNeg = -toLightDotDir;
                        float  zRel     = axialNeg - diskOff;

                        uint  s1 = tsrv_bias(shiftWord, 1u);
                        float spotCut = asfloat(bufSpotCut.Load(min(lightIdx << 3u, RAW_CLAMP - s1) + s1));
                        float spotConeCos = saturate(mad(-lDir.z, Lcenter.z, mad(-lDir.x, Lcenter.x, -(lDir.y * Lcenter.y))));

                        float  r2OverD2 = legacy_mul(radSq, rcp(radSq + toDiskLen2));
                        float2 areaLut  = eval_area_diff_lut(NdotLc, rsqrt(r2OverD2));

                        float RdotDir = saturate(dot(lDir, Rdir)) + asfloat(0x3a83126fu);
                        float3 Rproj = mad(lDir, -RdotDir, Rdir);
                        float  tPlane = legacy_mul(toDiskDotDir, rcp(dot(lDir, Rproj)));
                        float3 diskHit = mad(Rproj, tPlane, -toDisk);
                        float  clampT = saturate(legacy_mul(lRadius, rsqrt(dot(diskHit, diskHit))));
                        float3 specVec = mad(clampT, diskHit, toDisk);
                        specInvLen = rsqrt(dot(specVec, specVec) + asfloat(0x358637bdu));

                        float rangeS = saturate(mad(-(invRadSq * dist2), invRadSq * dist2, 1.0f));
                        float distF  = saturate(mad(distFadeA, dist2, distFadeB));
                        float cutVis = select(axialNeg <= spotCut, 1.0f, 0.0f);

                        float coneT   = saturate(mad(spotConeCos, unpack_f16_lo(l16.w), unpack_f16_hi(l16.w)));
                        float coneS   = (coneT * coneT) * (coneT * coneT);
                        float conePol = mad(coneS, mad(-coneT, coneT, mad(-coneT, coneT, 3.0f)), mad(coneT, -coneT, coneT));

                        float penT   = saturate(max(0.0f, axialNeg - unpack_f16_hi(l80.w)) * unpack_f16_lo(l80.w));
                        float penA   = unpack_f16_lo(l64.y);
                        float penB   = unpack_f16_hi(l64.y);
                        float penW   = mad((penA - penB) * (penT * penT), mad(penT, -2.0f, 3.0f), penB);
                        float radT   = saturate(penW * perpDist);
                        float radAtt = mad(-(radT * radT), mad(radT, -2.0f, 3.0f), 1.0f);

                        float spotAtt = ((((cutVis * atten) * (rangeS * rangeS)) * distF) * coneT) * conePol * radAtt;
                        diffAreaScale = (solidScale * r2OverD2) * spotAtt;
                        specAtten     = (specInvLen * specInvLen) * spotAtt;
                        diffAtten     = diffAreaScale * areaLut.x;
                        diffBackAtten = diffAreaScale * areaLut.y;

                        Ldiff = toDisk * rsqrt(max(toDiskLen2, FLT_MIN_NRM));
                        Lspec = specVec * specInvLen;

                        if (hasTrans)
                        {
                            float  VdotDir = dot(lDir, Vdir);
                            float  bias    = saturate(mad(VdotDir, asfloat(0x3f8ccccdu), asfloat(0x3e4ccccdu))) + asfloat(0x3a83126fu);
                            float3 Vproj   = mad(lDir, -bias, Vdir);
                            float  tPlaneV = legacy_mul(zRel, rcp(dot(lDir, Vproj)));
                            float3 hitV    = mad(Vproj, tPlaneV, -toDisk);
                            float  clampTV = saturate(legacy_mul(lRadius, rsqrt(dot(hitV, hitV))));
                            float3 tv      = mad(clampTV, hitV, toDisk);
                            float  tv2     = dot(tv, tv);
                            Ltrans = (tv2 > asfloat(0x38d1b717u)) ? (tv * rsqrt(max(tv2, FLT_MIN_NRM))) : Lcenter;
                        }

                        if (hasCookie)
                        {
                            uint l112x = bufLights.Load(min(lightBase + 112u + s0, RAW_CLAMP));
                            float projZ = unpack_f16_hi(l32.z) * dot(lDir, Lcenter);
                            float projS = unpack_f16_lo(l32.z);
                            float invPZ = rcp(projZ);
                            float cU = legacy_mul(projS * dot(lBitan, Lcenter), invPZ);
                            float cV = legacy_mul(projS * dot(lTan,   Lcenter), invPZ);
                            float2 uv = float2(mad(0.5f * unpack_f16_lo(l112x), cU, 0.5f),
                                               mad(-0.5f * unpack_f16_hi(l112x), cV, 0.5f));
                            cookieCol = sample_2d_heap(cookieIdx, sLinearBorder, uv, 0.0f);
                        }
                        if (hasIes)
                        {
                            uint f2044 = bufFrame.Load(2044u + srv_bias(shiftWord, 0u));
                            float tR   = saturate(mad(lRadius, unpack_f16_hi(f2044), unpack_f16_lo(f2044)));
                            float sqR  = sqrt(lRoughRemap);
                            float iesMipScale = float((l16.x >> 18u) & 15u);
                            float iesSpecLod  = iesMipScale * mad(tR, lRoughRemap - sqR, sqR);

                            uint2 l116 = bufLights.Load2(min(lightBase + 116u + s0, RAW_CLAMP));
                            float iesSclX = unpack_f16_lo(l116.x);
                            float iesSclY = unpack_f16_hi(l116.x);
                            float iesOffX = unpack_f16_lo(l116.y);
                            float iesOffY = unpack_f16_hi(l116.y);

                            float invZ = rcp(1.0f + zRel);
                            float dLod = iesMipScale * saturate(zRel * unpack_f16_lo(l80.x));
                            float3 negToDisk = -toDisk;
                            float2 uvD = float2(mad(iesSclX * dot(lBitan, negToDisk), invZ, iesOffX),
                                                mad(-(iesSclY * dot(lTan, negToDisk)), invZ, iesOffY));
                            iesDiffCol = sample_2d_heap(iesIdx, sLinearClamp, uvD, dLod);

                            float2 uvS = float2(mad(dot(lBitan, diskHit), iesSclX, iesOffX),
                                                mad(-dot(lTan,  diskHit), iesSclY, iesOffY));
                            iesSpecCol = sample_2d_heap(iesIdx, sLinearClamp, uvS, iesSpecLod);
                        }
                    }
                    else if (lightType == 0u)
                    {
                        // === SPHERE / POINT LIGHT ===
                        float radSq = lRadius * lRadius;
                        float r2OverD2 = legacy_mul(radSq, rcp(dist2));
                        float2 areaLut = eval_area_diff_lut(NdotLc, rsqrt(r2OverD2));

                        float RdotL = dot(toLight, Rdir);
                        float3 cToR = mad(RdotL, Rdir, -toLight);
                        float  clampT = saturate(legacy_mul(lRadius, rsqrt(dot(cToR, cToR))));
                        float3 specVec = mad(clampT, cToR, toLight);
                        specInvLen = rsqrt(dot(specVec, specVec));

                        float rangeS = saturate(mad(-(invRadSq * dist2), invRadSq * dist2, 1.0f));
                        float distF  = saturate(mad(distFadeA, dist2, distFadeB));
                        float baseAtt = (atten * (rangeS * rangeS)) * distF;

                        diffAreaScale = (solidScale * r2OverD2) * baseAtt;
                        diffAtten     = diffAreaScale * areaLut.x;
                        diffBackAtten = diffAreaScale * areaLut.y;
                        specAtten     = (specInvLen * specInvLen) * baseAtt;
                        Lspec = float3(legacy_mul(specVec.x, specInvLen),
                                       legacy_mul(specVec.y, specInvLen),
                                       legacy_mul(specVec.z, specInvLen));

                        if (hasTrans)
                        {
                            float3 negV    = -Vdir;
                            float3 dV      = mad(dot(toLight, negV), negV, -toLight);
                            float  clampTV = saturate(legacy_mul(lRadius, rsqrt(dot(dV, dV))));
                            float3 tv      = mad(clampTV, dV, toLight);
                            Ltrans = tv * rsqrt(max(dot(tv, tv), FLT_MIN_NRM));
                        }

                        if (hasCookie || hasIes)
                        {
                            float3 cubeDir = float3(dot(lBitan, Lcenter), -dot(lTan, Lcenter), dot(lDir, Lcenter));
                            if (hasCookie)
                            {
                                cookieCol = sample_cube_heap(cookieIdx, sLinearClampMipPt, cubeDir, 0.0f);
                            }
                            if (hasIes)
                            {
                                float iesSpecLod = float((l16.x >> 18u) & 15u) * lRoughRemap;
                                iesDiffCol = sample_cube_heap(iesIdx, sLinearWrap, cubeDir, 40.0f * lRadius);
                                float3 blendDir = mad(lRough, Lcenter - Lspec, Lspec);
                                float  bDotL    = dot(blendDir, toLight);
                                float  tSph     = bDotL - sqrt(mad(bDotL, bDotL, radSq - dist2));
                                float3 hitPt    = mad(tSph, blendDir, -toLight);
                                float3 specCubeDir = float3(-dot(lBitan, hitPt), dot(lTan, hitPt), -dot(lDir, hitPt));
                                iesSpecCol = sample_cube_heap(iesIdx, sLinearWrap, specCubeDir, iesSpecLod);
                            }
                        }
                    }
                    else if (lightType == 2u)
                    {
                        // === CAPSULE / TUBE LIGHT ===
                        float lLen   = unpack_f16_hi(l32.w);
                        float radSq  = lRadius * lRadius;
                        float3 seg   = lDir * lLen;
                        float3 segStart = lPos - lDir * (lLen * 0.5f);
                        float3 pFromStart = viewPos - segStart;
                        float  tClose = saturate(legacy_mul(dot(seg, pFromStart), rcp(dot(seg, seg))));
                        float3 closePt = mad(tClose, seg, segStart);
                        float3 toClose = closePt - viewPos;
                        float  closeDist2 = dot(toClose, toClose);
                        float  closeInvD  = rsqrt(closeDist2);

                        Ldiff = float3(legacy_mul(toClose.x, closeInvD),
                                       legacy_mul(toClose.y, closeInvD),
                                       legacy_mul(toClose.z, closeInvD));
                        shapeDist2 = closeDist2;

                        float NdotC = dot(N, Ldiff);
                        float r2OverD2 = legacy_mul(radSq, rcp(closeDist2));
                        float2 areaLut = eval_area_diff_lut(NdotC, rsqrt(r2OverD2));

                        float3 Rblend = mad(lAlpha * lAlpha, toClose * closeInvD - Rdir, Rdir);
                        float3 toStart = segStart - viewPos;
                        float  segDotR = dot(seg, Rblend);
                        float  tSeg = saturate(legacy_mul(mad(segDotR, dot(Rblend, toStart), -dot(seg, toStart)),
                                                          rcp(mad(-segDotR, segDotR, lLen * lLen))));
                        float3 segPt = mad(seg, tSeg, toStart);
                        float3 perpR = mad(dot(segPt, Rblend), Rblend, -segPt);
                        float  clampR = saturate(rsqrt(dot(perpR, perpR) + asfloat(0x38d1b717u)) * lRadius);
                        float3 specVec = mad(clampR, perpR, segPt);
                        specInvLen = rsqrt(dot(specVec, specVec) + asfloat(0x38d1b717u));
                        Lspec = specVec * specInvLen;

                        float rangeS = saturate(mad(-(invRadSq * closeDist2), invRadSq * closeDist2, 1.0f));
                        float distF  = saturate(mad(closeDist2, distFadeA, distFadeB));
                        float baseAtt = (atten * (rangeS * rangeS)) * distF;

                        diffAreaScale = (solidScale * r2OverD2) * baseAtt;
                        diffAtten     = diffAreaScale * areaLut.x;
                        diffBackAtten = diffAreaScale * areaLut.y;
                        specAtten     = (specInvLen * specInvLen) * baseAtt;

                        if (hasTrans)
                        {
                            float3 negV    = -Vdir;
                            float  segDotV = dot(seg, negV);
                            float  tSegV   = saturate(legacy_mul(mad(segDotV, dot(toStart, negV), -dot(seg, toStart)),
                                                                 rcp(mad(-segDotV, segDotV, lLen * lLen))));
                            float3 segPtV  = mad(seg, tSegV, toStart);
                            float3 perpV   = mad(dot(segPtV, negV), negV, -segPtV);
                            float  clampRV = saturate(legacy_mul(lRadius, rsqrt(dot(perpV, perpV))));
                            float3 tv      = mad(clampRV, perpV, segPtV);
                            Ltrans = tv * rsqrt(max(dot(tv, tv), FLT_MIN_NRM));
                        }

                        if (hasCookie || hasIes)
                        {
                            float cookieBlend = float(l48.x >> 24u) * RCP_255;
                            float3 toCookie   = mad(cookieBlend, lPos - closePt, toClose);
                            float3 cubeDir    = float3(dot(lBitan, toCookie), -dot(lTan, toCookie), dot(lDir, toCookie));

                            if (hasCookie)
                            {
                                cookieCol = sample_cube_heap(cookieIdx, sLinearClampMipPt, cubeDir, 0.0f);
                            }
                            if (hasIes)
                            {
                                float iesSpecLod = float((l16.x >> 18u) & 15u) * lRoughRemap;
                                iesDiffCol = sample_cube_heap(iesIdx, sLinearWrap, cubeDir, 40.0f * lRadius);
                                float3 hitDir = mad(-(clampR * perpR), lRough, specVec) * specInvLen;
                                float  bDotS  = dot(hitDir, segPt);
                                float  tSph   = bDotS - sqrt(mad(bDotS, bDotS, radSq - dot(segPt, segPt)));
                                float3 hitPt  = mad(tSph, hitDir, viewPos - lPos);
                                float3 specCubeDir = float3(-dot(lBitan, hitPt), dot(lTan, hitPt), -dot(lDir, hitPt));
                                iesSpecCol = sample_cube_heap(iesIdx, sLinearWrap, specCubeDir, iesSpecLod);
                            }
                        }
                    }
                    else
                    {
                        // === RECTANGLE AREA LIGHT (lightType == 3) ===
                        if (toLightDotDir < 0.0f)
                        {
                            float halfW = lRadius;
                            float halfH = unpack_f16_hi(l32.w);
                            float rangeS  = saturate(mad(-(invRadSq * dist2), invRadSq * dist2, 1.0f));
                            float distF   = saturate(mad(distFadeA, dist2, distFadeB));
                            float baseAtt = distF * atten;

                            float localU = dot(-toLight, lTan);
                            float localV = dot(-toLight, lBitan);

                            float edgeU = select(localU >= 0.0f, halfW, -halfW);
                            float edgeV = select(localV >= 0.0f, halfH, -halfH);
                            float3 toEdgeU = mad(-edgeU, lTan,   mad(-localV, lBitan, -toLight));
                            float3 toEdgeV = mad(-edgeV, lBitan, mad(-localU, lTan,   -toLight));
                            float  cosU = dot(lTan,   toEdgeU * rsqrt(max(dot(toEdgeU, toEdgeU), FLT_MIN_NRM)));
                            float  cosV = dot(lBitan, toEdgeV * rsqrt(max(dot(toEdgeV, toEdgeV), FLT_MIN_NRM)));
                            if (localU >= 0.0f) cosU = -cosU;
                            if (localV >= 0.0f) cosV = -cosV;

                            float barnU = saturate(mad(cosU, unpack_f16_lo(l16.w), unpack_f16_hi(l16.w)));
                            float barnV = saturate(mad(cosV, unpack_f16_lo(l32.z), unpack_f16_hi(l32.z)));
                            float barnProd = (rangeS * barnU) * barnV;
                            float rectAtt  = ((baseAtt * mad(-2.0f, barnU, 3.0f)) * mad(barnV, -2.0f, 3.0f)) * (barnProd * barnProd);

                            // Four rectangle corners + exact spherical-quad solid angle (tightly scoped).
                            {
                                float3 eW = lTan * halfW;
                                float3 eH = lBitan * halfH;
                                float3 c0 = toLight + eW + eH;
                                float3 c1 = toLight + (eW - eH);
                                float3 c2 = toLight - (eW - eH);
                                float3 c3 = (toLight - eW) - eH;

                                float3 v0 = c0 * rsqrt(max(dot(c0, c0), FLT_MIN_NRM));
                                float3 v1 = c1 * rsqrt(max(dot(c1, c1), FLT_MIN_NRM));
                                float3 v2 = c2 * rsqrt(max(dot(c2, c2), FLT_MIN_NRM));
                                float3 v3 = c3 * rsqrt(max(dot(c3, c3), FLT_MIN_NRM));

                                float d0 = dot(N, v0);
                                float d1 = dot(N, v1);
                                float d2 = dot(N, v2);
                                float d3 = dot(N, v3);
                                float cornerN = saturate(d1) + saturate(d3) + saturate(d0) + saturate(d2);

                                float3 n01 = cross(v0, v1); n01 *= rsqrt(max(dot(n01, n01), FLT_MIN_NRM));
                                float3 n13 = cross(v1, v3); n13 *= rsqrt(max(dot(n13, n13), FLT_MIN_NRM));
                                float3 n32 = cross(v3, v2); n32 *= rsqrt(max(dot(n32, n32), FLT_MIN_NRM));
                                float3 n20 = cross(v2, v0); n20 *= rsqrt(max(dot(n20, n20), FLT_MIN_NRM));

                                float solidAngle = max(0.0f,
                                    ((asfloat(0xc0c90fdbu) + acos_neg_poly(dot(n13, n01))) +
                                     acos_neg_poly(dot(n01, n20))) +
                                    acos_neg_poly(dot(n20, n32)) +
                                    acos_neg_poly(dot(n32, n13)));

                                diffAreaScale = (solidScale * rectAtt) * solidAngle;
                                diffAtten     = (asfloat(0x3d22f983u) * diffAreaScale) * mad(4.0f, saturate(NdotLc), cornerN);
                                if (hasTrans)
                                {
                                    float cornerN_back = saturate(-d1) + saturate(-d3) + saturate(-d0) + saturate(-d2);
                                    diffBackAtten = (asfloat(0x3da2f983u) * diffAreaScale) * cornerN_back;
                                }
                            }

                            // Closest point on rectangle to reflection ray (runs AFTER v0..v3 / n01..n20 die).
                            float RdotDir = saturate(dot(lDir, Rdir)) + asfloat(0x3a83126fu);
                            float3 Rproj  = mad(lDir, -RdotDir, Rdir);
                            float  tPlane = legacy_mul(toLightDotDir, rcp(dot(lDir, Rproj)));
                            float3 hitPt  = mad(Rproj, tPlane, -toLight);
                            float  hitU   = dot(lTan, hitPt);
                            float  hitV   = dot(lBitan, hitPt);
                            float  clU    = clamp(hitU, -halfW, halfW);
                            float  clV    = clamp(hitV, -halfH, halfH);

                            float3 specVec = mad(lBitan, clV, mad(lTan, clU, toLight));
                            specInvLen = rsqrt(dot(specVec, specVec) + asfloat(0x358637bdu));
                            Lspec      = specVec * specInvLen;
                            specAtten  = ((specInvLen * specInvLen) * rectAtt) * saturate(-dot(lDir, Lspec));

                            if (hasTrans)
                            {
                                float  VdotDir = dot(lDir, Vdir);
                                float  bias    = saturate(mad(VdotDir, asfloat(0x3f8ccccdu), asfloat(0x3e4ccccdu))) + asfloat(0x3a83126fu);
                                float3 Vproj   = mad(lDir, -bias, Vdir);
                                float  tPlaneV = legacy_mul(toLightDotDir, rcp(dot(lDir, Vproj)));
                                float3 hitPtV  = mad(Vproj, tPlaneV, -toLight);
                                float  clUV    = clamp(dot(lTan, hitPtV), -halfW, halfW);
                                float  clVV    = clamp(dot(lBitan, hitPtV), -halfH, halfH);
                                float3 tv      = mad(lBitan, clVV, mad(lTan, clUV, toLight));
                                Ltrans = tv * rsqrt(max(dot(tv, tv), FLT_MIN_NRM));
                            }

                            if (hasCookie)
                            {
                                uint l112x = bufLights.Load(min(lightBase + 112u + s0, RAW_CLAMP));
                                float invD1 = 0.5f * rcp(1.0f - toLightDotDir);
                                float cU = unpack_f16_lo(l112x) * (unpack_f16_hi(l80.x) * localV);
                                float cV = unpack_f16_hi(l112x) * (unpack_f16_lo(l80.x) * localU);
                                float2 uv = float2(mad(cU, invD1, 0.5f), mad(-cV, invD1, 0.5f));
                                cookieCol = sample_2d_heap(cookieIdx, sLinearClampMipPt, uv, 0.0f);
                            }
                            if (hasIes)
                            {
                                uint2 l116 = bufLights.Load2(min(lightBase + 116u + s0, RAW_CLAMP));
                                float iesSclX = unpack_f16_lo(l116.x);
                                float iesSclY = unpack_f16_hi(l116.x);
                                float iesOffX = unpack_f16_lo(l116.y);
                                float iesOffY = unpack_f16_hi(l116.y);
                                float iesMipScale = float((l16.x >> 18u) & 15u);

                                float invD1 = rcp(1.0f - toLightDotDir);
                                float dLod  = iesMipScale * saturate((-0.5f * toLightDotDir) *
                                              (unpack_f16_hi(l80.x) + unpack_f16_lo(l80.x)));
                                float2 uvD  = float2(mad(iesSclX * localV, invD1, iesOffX),
                                                     mad(-(iesSclY * localU), invD1, iesOffY));
                                iesDiffCol  = sample_2d_heap(iesIdx, sLinearClamp, uvD, dLod);

                                float2 uvS  = float2(mad(hitV, iesSclX, iesOffX),
                                                     mad(-hitU, iesSclY, iesOffY));
                                iesSpecCol  = sample_2d_heap(iesIdx, sLinearClamp, uvS, iesMipScale * lRoughRemap);
                            }
                        }
                    }

                    // === LIGHT COLOR, COOKIE TINT, WATER ABSORPTION, AND PBR BRDF ===
                    uint s2 = tsrv_bias(shiftWord, 2u);
                    float4 lColRaw  = asfloat(bufLightCol.Load4(((l16.x & 511u) << 4u) + s2));
                    float3 lightRgb = lColRaw.xyz * lColRaw.w;
                    float  sssScale = f16tof32((l64.z << 5u) & 32736u);

                    if (hasCookie)
                    {
                        float3 ck = cookieCol;
                        uint ckTint = l64.x & 0xFFFFFFu;
                        if (ckTint != 0u)
                        {
                            float3 tint = float3(float(ckTint & 255u),
                                                 float((ckTint >> 8u) & 255u),
                                                 float(ckTint >> 16u));
                            ck = saturate(mad(RCP_255, tint, 1.0f - cookieCol.y)) * cookieCol.x;
                        }
                        float ckFade = saturate(mad(unpack_f16_lo(l48.y), shapeDist2, asfloat(l96.y)));
                        float3 ckBlended = mad(ckFade, 1.0f - ck, ck);
                        lightRgb *= ckBlended;
                        sssScale = (asfloat(0x3eaaaaabu) * sssScale) * ((ckBlended.x + ckBlended.y) + ckBlended.z);
                    }

                    if ((lFlags & 0x40000u) != 0u)
                    {
                        float  d   = sqrt(dist2);
                        float3 ext = exp2((asfloat(0xbfb8aa3bu) * waterExtinction) * d);
                        float  upC = max(-Lcenter.z, 0.0f);
                        lightRgb *= ext * (upC * upC * upC);
                    }

                    if (diffAreaScale > 0.0f)
                    {
                        float3 HdiffRaw = Ldiff - Vdir;
                        float3 HspecRaw = Lspec - Vdir;
                        float3 Hdiff = HdiffRaw * rsqrt(max(dot(HdiffRaw, HdiffRaw), FLT_MIN_NRM));
                        float3 Hspec = HspecRaw * rsqrt(max(dot(HspecRaw, HspecRaw), FLT_MIN_NRM));

                        float NdotLd = saturate(dot(N, Ldiff));
                        float NdotLs = saturate(dot(N, Lspec));
                        float LdotHd = saturate(dot(Ldiff, Hdiff));
                        float NdotHs = saturate(dot(N, Hspec));
                        float LdotHs = saturate(dot(Lspec, Hspec));

                        float sssAtt    = (lColRaw.w * diffAtten) * sssScale;
                        float specNormK = unpack_f16_hi(l64.z) * specInvLen;

                        float3 diffCol = lightRgb;
                        float3 specCol = lightRgb;
                        if (hasIes)
                        {
                            float iesTintW = float((l80.y >> 9u) & 255u) * RCP_255;
                            diffCol *= mad(iesTintW, iesDiffCol - 1.0f, 1.0f);
                            specCol *= iesSpecCol;
                        }
                        float specLuma = dot(specCol, LUMA_W);
                        specCol = mad(desatFactor, specLuma - specCol, specCol);

                        // Multi-scatter GGX specular + Burley/Disney diffuse + scatter-layer translucency.
                        float omNV = 1.0f - NdotV;  float omNV2 = omNV * omNV; float omNV5 = (omNV2 * omNV2) * omNV;
                        float omNL = 1.0f - NdotLd; float omNL2 = omNL * omNL; float omNL5 = (omNL2 * omNL2) * omNL;
                        float omLH = 1.0f - LdotHs; float omLH2 = omLH * omLH; float omLH5 = (omLH2 * omLH2) * omLH;

                        float a2 = lAlpha * lAlpha;
                        float oneMinusA2 = mad(-lAlpha, lAlpha, 1.0f);

                        float fdBase   = select(hasTrans, -0.5f, mad(lAlpha, 0.5f, -1.0f));
                        float fdTerm   = mad(fdBase, omNV5, 1.0f) * mad(omNL5, fdBase, 1.0f);
                        float fd90     = (LdotHd * LdotHd) * (lAlpha + lAlpha);
                        float fdMix    = mad(mad(LdotHd * LdotHd, lAlpha + lAlpha, -1.0f) * omNV5, omNL5, omNL5 + omNV5);
                        float diffBrdf = mad(asfloat(0xbddc2d7du), lAlpha, RCP_PI) * mad(fdMix, fd90, fdTerm);

                        float transTerm = 0.0f;
                        if (hasTrans)
                        {
                            diffBrdf *= layerOpen;
                            float cosV       = dot(-Vdir, Ltrans);
                            float phaseDen   = exp2(1.5f * log2(mad(layerG + layerG, cosV, mad(layerG, layerG, 1.0f))));
                            float phase      = mad(mad(-layerG, layerG, 1.0f), rcp(phaseDen), 2.0f);
                            float transBrdf  = (((RCP_PI * layerLobe) * mad(asfloat(0xbf6ba0d0u), layerG, 1.0f)) * fdTerm) * phase;
                            float transScale = float((l48.w >> 16u) & 255u) * (RCP_255 * diffBackAtten);
                            transTerm = transBrdf * transScale;
                        }

                        float nhDen  = mad(NdotHs * lAlpha, NdotHs * lAlpha, mad(-NdotHs, NdotHs, 1.0f));
                        float nhRat  = lAlpha * rcp(nhDen);
                        float ndf    = (nhRat * nhRat) * (RCP_PI * NdotLs);

                        float ggxL   = sqrt(mad(NdotLs * NdotLs, oneMinusA2, a2));
                        float vis    = 0.5f * rcp(mad(ggxL, NdotV, NdotLs * lGgxVTerm));

                        float areaNum  = (LdotHs + asfloat(0x3a83126fu)) * a2;
                        float areaNorm = areaNum * rcp(mad(0.25f * specNormK, mad(3.0f, lAlpha, specNormK), areaNum));
                        float specBrdf = (ndf * vis) * areaNorm;

                        float msA = mad(lAlpha, asfloat(0x3f3bc212u), asfloat(0xc02784cbu));
                        msA = mad(msA, lAlpha, asfloat(0x403168f1u));
                        msA = mad(msA, lAlpha, asfloat(0xbe4fa051u));
                        float msB = mad(NdotLs, asfloat(0x4090924fu), asfloat(0xc15b4140u));
                        msB = mad(msB, NdotLs, asfloat(0x417e370du));
                        msB = mad(msB, NdotLs, asfloat(0xc111d1a2u));
                        msB = mad(msB, NdotLs, asfloat(0x404615a0u));
                        float msE = mad(((asfloat(0xbfbacd9fu) * lAlpha) * msA) * NdotLs, msB, 1.0f);
                        float msK = rcp(msE) - 1.0f;

                        float3 F = mad(omLH5, specF0Mask - specF0, specF0);
                        float3 oneMinusF = 1.0f - F;
                        float3 specTerm  = (F * specBrdf) * mad(msK, specF0, 1.0f);

                        diffAcc = mad(diffCol, mad(oneMinusF * diffBrdf, diffAtten, transTerm), diffAcc);
                        sssSum += float2(sssAtt, omLH5 * sssAtt);
                        specAcc = mad(specCol * specTerm, specAtten, specAcc);
                    }
                }
            }
        }
    }

    // =========================================================================
    // POST-LIGHT-LOOP COMPOSITION
    // =========================================================================
    float  px_f      = float(px);
    float  py_f      = float(py);
    float2 expScales = asfloat(bufExp.Load2(srv_bias(shiftWord, 3u)));
    float4 cam68     = asfloat(bufCam.Load4(68u + srv_bias(shiftWord, 1u)));
    float2 screenUV  = float2(cam68.z * (px_f + 0.5f), cam68.w * (py_f + 0.5f));
    float2 worldXY   = viewPos.xy - asfloat(cb130[12].xy);
    float  worldZ    = viewPos.z  - asfloat(cb130[12].z);

    // Deferred caustics / rain ripples + sun caustics contribution.
    float rippleWeight, causticWeight;
    eval_caustics_ripples(
        px, py, px_f, py_f, cam68.xy, cam68.zw,
        linDepth, N, worldXY, worldZ, shiftWord,
        rippleWeight, causticWeight);

    if (causticWeight > 0.0f)
    {
        uint s6 = tsrv_bias(shiftWord, 6u);
        uint s7 = tsrv_bias(shiftWord, 7u);
        float  sunScale = asfloat(bufCausticScale.Load(84u + s7));
        float3 sunDir   = asfloat(bufCausticSun.Load3(272u + s6));
        float3 sunCol   = asfloat(bufCausticSun.Load3(300u + s6)) * sunScale;

        float transU = exp2(0.25f * log2(asfloat(0x3903126fu) * worldZ));
        float3 trans = texWaterTrans.SampleLevel(sLinearClampMipPt, transU, 0.0f).xyz;

        float szFlip = sunDir.z - (sunDir.z + sunDir.z);
        float NdotSun = saturate(mad(-szFlip, N.z, mad(-sunDir.x, N.x, (-sunDir.y) * N.y)));
        float oneMinusSz = 1.0f - abs(szFlip);
        float om2 = oneMinusSz * oneMinusSz;
        float fres = mad(asfloat(0x3f7ae148u) * oneMinusSz, om2 * om2, asfloat(0x3ca3d70au));
        float causticAmt = fres * ((RCP_PI * causticWeight) * NdotSun);
        diffAcc = mad(sunCol * trans, causticAmt, diffAcc);
    }

    // Deferred albedo.rgb & RGB9E5 emissive loads (shares expScales.x load!).
    float3 gbufAlbedoRgb = texGbufAlbedo.Load(int3(px, py, 0)).xyz;
    float4 emRaw         = texGbufEmissive.Load(int3(px, py, 0));

    float3 brdfLut   = texBrdfLut.SampleLevel(sLinearClamp, float2(NdotV, rough), 0.0f).xyz;
    float3 indirDiff = texIndirDiff.SampleLevel(sPointClamp, screenUV, 0.0f).xyz;
    float3 indirSpec = texIndirSpec.SampleLevel(sLinearClampMipPt, screenUV, 0.0f).xyz;

    float  invBrdfY    = rcp(brdfLut.y) - 1.0f;
    float3 f0Diff      = specF0Mask - specF0;
    float3 specMult    = mad(brdfLut.x, f0Diff, brdfLut.y * specF0) * mad(invBrdfY, specF0, 1.0f);
    float3 diffMult    = mad(-brdfLut.x, f0Diff, mad(-brdfLut.y, specF0, 1.0f)) * brdfLut.z;

    float3 envDiff     = (diffMult * indirSpec) * expScales.x;
    float3 rawSpec     = indirDiff * expScales.x;
    float  rawSpecLuma = dot(rawSpec, LUMA_W);
    float3 envSpec     = specMult * mad(desatFactor, rawSpecLuma - rawSpec, rawSpec);

    // Character / entity rim light modulation.
    bool doRim = ((gbufFlags & 3u) == 1u) || (hasEntity && (((entityFlags >> 1u) & 1u) != 0u));
    if (doRim)
    {
        uint s130 = srv_bias(shiftWord, 2u);
        float4 rim144 = asfloat(bufRim.Load4(144u + s130));
        float3 rim164 = asfloat(bufRim.Load3(164u + s130));
        float  rim24  = asfloat(bufRim.Load(24u + s130));
        float3 rimCol = asfloat(bufRim.Load3(s130));

        float rimDist  = saturate(legacy_mul(linDepth, rcp(rim144.x)));
        float rimPow   = exp2(legacy_mul(rim144.w, log2(saturate(1.0f - NdotV))));
        float rimUp    = saturate(rim164.z + N.z);
        float rimAmt   = rim24 * ((rimUp * mad(rim144.z - rim144.y, rimDist, rim144.y)) *
                                  mad(rim164.y - rim164.x, rimPow, rim164.x));
        float3 rimTint = rimCol * rimAmt;
        envDiff = mad(rimTint, envDiff, envDiff);
        envSpec = mad(rimTint, envSpec, envSpec);
    }

    // Combine direct + indirect + rain-ripple boost.
    float3 totalDiff = mad(envDiff, rippleWeight, envDiff + diffAcc);
    float3 totalSpec = envSpec + specAcc;

    // Bent-normal specular occlusion.
    float bentStrength = asfloat(bufBentCfg.Load(552u + srv_bias(shiftWord, 4u)));
    if (((gbufFlags & 7u) != 6u) && (bentStrength > 0.0f))
    {
        uint2 bentDims = cb128[33].xy;
        float3 bentRaw = texBentNormal.Load(int3(uint(float(bentDims.x) * screenUV.x),
                                                 uint(float(bentDims.y) * screenUV.y), 0)).xyz;
        float3 bentV = mad(bentRaw, 2.0f, -1.0f);
        float  bentLen2 = dot(bentV, bentV);
        float  bentLen  = saturate(sqrt(bentLen2));
        if (bentLen < 1.0f)
        {
            float bentInvLen = rsqrt(bentLen2);
            float3 bentDir = float3(legacy_mul(bentV.x, bentInvLen),
                                    legacy_mul(bentV.y, bentInvLen),
                                    legacy_mul(bentV.z, bentInvLen));
            float3 bentMix = mad(bentLen, mad(-bentInvLen, bentV, N), bentDir);
            bentMix *= rsqrt(max(dot(bentMix, bentMix), FLT_MIN_NRM));

            float rClamp = max(asfloat(0x3dcccccd), rough);
            float dR = abs(rClamp - bentLen);
            float sR = rClamp + bentLen;
            float cosB = dot(bentMix, Rdir) * rcp(max(asfloat(0x38d1b717u), bentLen));
            float acosApprox = mad(mad(cosB * cosB, asfloat(0xbf32b8b7u), asfloat(0xbf5f66e8u)),
                                   cosB, mad(dR, asfloat(0xc0490fdbu), asfloat(0x3fc90fdbu)));
            float coneDen = mad(asfloat(0x40490fdbu), sR, -asfloat(0x40490fdbu) * dR);
            float coneVis = saturate(legacy_mul(-acosApprox, rcp(coneDen)) + 1.0f);

            float3 bCfg = asfloat(cb128[4].yzw);
            float invSpan = rcp(bCfg.z - bCfg.y);
            if (isinf(invSpan))
                invSpan = abs(invSpan);
            float occ = saturate(invSpan * (coneVis - bCfg.y));
            float occStr = max(0.0f, mad(-bCfg.x, rough, bentStrength));
            totalSpec *= mad(occStr, occ - 1.0f, 1.0f);
        }
    }

    // Factored SSS 3D LUT (skipped entirely when no light contributes SSS).
    float3 sssAcc = 0.0f;
    if (sssSum.x != 0.0f || sssSum.y != 0.0f)
    {
        float lutZ  = max(0.0f, 15.0f * gbufAlbedoRgb.z);
        float lutZ0 = floor(lutZ);
        float lutZf = frac_gcn(lutZ);
        float lutU0 = mad(0.0625f, lutZ0, mad(gbufAlbedoRgb.x, 0.05859375f, 0.001953125f));
        float lutU1 = mad(0.0625f, lutZ0 + 1.0f, mad(gbufAlbedoRgb.x, 0.05859375f, 0.001953125f));
        float lutV  = mad(gbufAlbedoRgb.y, 0.9375f, 0.03125f);
        float3 lut0 = texDiffLut3D.SampleLevel(sLinearClamp, float2(lutU0, lutV), 0.0f).xyz;
        float3 lut1 = texDiffLut3D.SampleLevel(sLinearClamp, float2(lutU1, lutV), 0.0f).xyz;
        float3 diffLutCol = mad(lutZf, lut1 - lut0, lut0) * RCP_PI;
        if (hasTrans)
            diffLutCol *= layerOpen;
        sssAcc = diffLutCol * mad(specF0 - specF0Mask, sssSum.y, (1.0f - specF0) * sssSum.x);
    }

    // RGB9E5 emissive decode (exact 510u masks and bias -24).
    uint4 eb       = uint4(clamp(round(saturate(emRaw) * 255.0f), 0.0f, 255.0f));
    uint  emPacked = eb.x | (eb.y << 8u) | (eb.z << 16u) | (eb.w << 24u);
    float emExp    = exp2(float(int(emPacked >> 27u) - 24));
    float3 emissive = float3(
        legacy_mul(float(emPacked & 510u), emExp),
        legacy_mul(float((emPacked >> 9u) & 510u), emExp),
        legacy_mul(float((emPacked >> 18u) & 510u), emExp)) * expScales.x;

    totalSpec += sssAcc + emissive;

    // Entity highlight / selection pulse.
    if (hasEntity)
    {
        float pulseMask = (1.0f - asfloat(cb128[30].w)) * (float(entityFlags >> 24u) * RCP_255);
        if (asuint(pulseMask) != 0u)
        {
            uint   s4       = tsrv_bias(shiftWord, 4u);
            float  entPhase = asfloat(bufEntityMat.Load((entitySubIdx << 5u) + 20u + s4));
            uint   cbRow    = 14u + ((entityFlags >> 2u) & 14u);
            float3 pulseCol = asfloat(cb128[cbRow].xyz) * pulseMask;
            float  timeVal  = asfloat(bufFrame.Load(1544u + srv_bias(shiftWord, 0u)));
            float4 p11      = asfloat(cb128[11]);
            float3 p13      = asfloat(cb128[13].xyz);

            float distT = mad(p13.x, linDepth, p13.y);
            float distS = saturate((distT * distT) * mad(-2.0f, distT, 3.0f));
            float arg   = mad(p11.x, timeVal, entPhase + worldXY.x);
            float f     = mad(arg, asfloat(0x3e22f983u), -trunc(asfloat(0x3e22f983u) * arg));
            float sAbs  = abs(sin((f - round(f)) * asfloat(0x40c90fdbu)));
            float wave  = sAbs * rcp(max(asfloat(0x3c23d70au), mad(sAbs, 1.0f - p13.z, p13.z)));
            float dLuma = max(asfloat(0x3e4ccccdu), dot(totalDiff, LUMA_W));
            totalSpec = mad((p11.w * ((pulseCol * wave) * distS)), dLuma, totalSpec);
        }
    }

    // Final exposure, desaturation, albedo multiply, and R10G10B10F diffuse pack.
    float  tDiffLuma  = dot(totalDiff, LUMA_W);
    float3 diffFinal  = mad(desatFactor, tDiffLuma - totalDiff, totalDiff) * expScales.y;
    float3 specFinal  = totalSpec * expScales.y;

    PsOut o;
    o.target0.rgb = mad(diffFinal, gbufAlbedoRgb, specFinal);
    o.target0.a   = dot(mad(asfloat(cb128[4].x), diffFinal, specFinal), LUMA_W);

    uint hR = f32tof16(min(65504.0f, diffFinal.x));
    uint hG = f32tof16(min(65504.0f, diffFinal.y));
    uint hB = f32tof16(min(65504.0f, diffFinal.z));
    o.target1 = ((hR << 17u) & 0xFFC00000u) | ((hG << 7u) & 0x003FF000u) | ((hB >> 3u) & 0x00000FFCu);
    return o;
}
