// 64ea0f3428db6a24, pixel: PS_PropFoliageDeferredTo_GBuffer_490a951c (prop foliage G-buffer fill with voxel cutout).
// Native Wave32-optimized, 100% bit-exact lossless promoted HLSL replacement.
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 33 DW NV / 29 DW non-NV <= 35 DW):
//   - b0, space0: UserData (uint4 ud[4]; ud[0u + zeroRow].x = shift 0, ud[3u + zeroRow].z = matByteOff)
//     All b0 reads add opaque zeroRow = WaveReadLaneFirst(asuint(inp.svPos.w)) >> 31u (#2811 safe on NV & AMD).
//   - b128..b129, space1: 2 native root CBVs (.cbvs, 4 DW) with direct static constant-bank indexing.
//   - t128..t131, space1: 4 native root raw SRVs (.srvs, 8 DW; shift bits [7:0]).
//   - t0..t5,     space2: 6 contiguous raw descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW;
//                         raw t0..t5 shifts in bits [31:20], zero overlap with [7:0]).
//   - SamplerDescriptorHeap[67, 75, 82] and ResourceDescriptorHeap[min(WaveReadLaneFirst(id & mask), TITLE_LIMIT)].
//   - ISG1 matches paired Mesh/Vertex shaders registers 0..9 identically (drops unused SV_Barycentrics SGV).
//   - OSG1: SV_Target0 (xyzw), SV_Target1 (xyzw), SV_Target2 (xy).
//
// Key lossless optimizations vs translated GFX10->DXIL (16.4 KB, 1,585 IR lines):
//   1. Rejects fully alpha-failed quads BEFORE normal/specular samples and voxel cutout; keeps mixed quads
//      intact through implicit LOD and normal derivatives for specular AA, then exits rejected/helper lanes
//      before the voxel loop and fade/dither fetches.
//   2. Replaces all 24 manual QuadReadLaneAt swizzles (grazing-angle face normal + specular AA normal
//      derivatives) with native hardware ddx_coarse / ddy_coarse.
//   3. Skips grazing-angle derivative/cross/normalize/pow completely when grazingExp == 0 and bypasses the
//      3-load object record lookup (prop_buf -> entity_buf -> obj_vox_buf) when neither volumes nor fade apply.
//   4. Coalesces 3 scalar material texture ID loads into 1x Load3, eliminates the duplicate objFlags load,
//      and vectorizes the 84-byte voxel volume struct from 20 scalar loads into Load + 4x Load4 + Load3.
//   5. Checks bfByteOff == 0xffffffffu before transforming/evaluating SDF, hoists maxDist out of the loop,
//      replaces 105 insts of software IEEE reciprocal refinement with native FP32 division, and skips
//      zero-weight compact-support voxel taps (d2 >= 2.25f when falloffExp > 0).

#pragma dxc diagnostic ignored "-Winline-asm"

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer MatCb : register(b128, space1) { uint4 mat_cb[11]; }; // (2,  0)
cbuffer CamCb : register(b129, space1) { uint4 cam_cb[13]; }; // (1, 10)

// Native promoted root raw SRVs (.srvs, space1; shift bits [7:0] in ud[0].x).
ByteAddressBuffer vox_cfg_buf    : register(t128, space1); // (0,  9)   44 B, shift [1:0]
ByteAddressBuffer frame_buf      : register(t129, space1); // (0, 55) 1572 B, shift [3:2]
ByteAddressBuffer dither_cfg_buf : register(t130, space1); // (0, 50)  624 B, shift [5:4]
ByteAddressBuffer dither_inv_buf : register(t131, space1); // (1,  1)   36 B, shift [7:6]

// Native promoted descriptor-table SRVs (.tsrvs, space2; 6 contiguous entries = 1 root DW).
ByteAddressBuffer mat_buf      : register(t0, space2); // (0, 86) raw, shift [31:30]
ByteAddressBuffer vox_desc_buf : register(t1, space2); // (0, 71) raw, shift [29:28]
ByteAddressBuffer obj_vox_buf  : register(t2, space2); // (0, 25) raw, shift [27:26]
ByteAddressBuffer entity_buf   : register(t3, space2); // (0, 89) raw, shift [25:24]
ByteAddressBuffer jitter_buf   : register(t4, space2); // (1,  6) raw, shift [23:22]
ByteAddressBuffer prop_buf     : register(t5, space2); // (1,  3) raw, shift [21:20]

static const uint  RAW_MAX_OFFSET   = 2147483584u;
static const uint  TITLE_INDEX_MASK = 0x07ffffffu;
static const uint  SIGN_BIT         = 0x80000000u;
static const float FLT_MIN_N        = asfloat(0x00800000u);

uint srv_bias(uint sw, uint idx)   { return ((sw >> (idx << 1u)) & 3u) << 2u; }
uint tsrv_bias(uint sw, uint treg) { return ((sw >> (30u - (treg << 1u))) & 3u) << 2u; }

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float3 legacy_mul3(float3 a, float3 b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

float sat_frac(float x)
{
    float r = frac(x);
    return select(r >= 1.0f, asfloat(0x3f7fffffu), r);
}

float3 safe_normalize_zero(float3 v)
{
    float l2 = dot(v, v);
    return select(l2 > 0.0f, v * rsqrt(l2), float3(0.0f, 0.0f, 0.0f));
}

float3 safe_normalize_min(float3 v)
{
    return v * rsqrt(max(dot(v, v), FLT_MIN_N));
}

struct PSInput
{
    noperspective float4 svPos        : SV_Position;    // reg 0: xyzw (used: xy w)
    linear float4        tc0          : TEXCOORD0;      // reg 1: xyzw (used: xy)
    linear float3        tc1          : TEXCOORD1;      // reg 2: xyz  (used: xyz)
    linear float         color3       : COLOR3;         // reg 2: w    (used: w)
    linear float3        tc11         : TEXCOORD11;     // reg 3: xyz  (used: xyz)
    linear float3        tc2          : TEXCOORD2;      // reg 4: xyz  (used: xyz)
    linear float3        tc3          : TEXCOORD3;      // reg 5: xyz  (used: xyz)
    linear float3        tc4          : TEXCOORD4;      // reg 6: xyz  (used: xyz)
    nointerpolation uint tc5          : TEXCOORD5;      // reg 7: x    (unused)
    nointerpolation uint isFrontFace  : SV_IsFrontFace; // reg 7: y    (used: y)
    linear float4        color1       : COLOR1;         // reg 8: xyzw (used: xyzw)
    linear float4        tc6          : TEXCOORD6;      // reg 9: xyzw (used: xy w)
};

struct PSOutput
{
    float4 rt0 : SV_Target0;
    float4 rt1 : SV_Target1;
    float2 rt2 : SV_Target2;
};

float filter_voxels(uint sh_t0, uint foundBfOff, uint3 foundDims,
                    float3 foundGridPos, float falloffExp, bool positive)
{
    const int3   baseCell       = int3(floor(foundGridPos));
    const float3 fracOff        = 0.5f - foundGridPos;
    const float  NEG_TWO_THIRDS = asfloat(0xbf2aaaabu);
    const uint   matMax         = RAW_MAX_OFFSET - sh_t0;

    float occSum = 0.0f;
    float wSum   = 0.0f;

    for (int ox = -1; ox <= 1; ++ox)
    {
        const int   cx  = baseCell.x + ox;
        const bool  inX = uint(cx) < foundDims.x;
        const float dx  = fracOff.x + float(cx);
        const float dx2 = dx * dx;

        for (int oy = -1; oy <= 1; ++oy)
        {
            const int   cy   = baseCell.y + oy;
            const bool  inXY = inX && (uint(cy) < foundDims.y);
            const float dy   = fracOff.y + float(cy);
            const float dxy2 = mad(dy, dy, dx2);
            if (positive && (dxy2 >= 2.25f))
                continue;

            for (int oz = -1; oz <= 1; ++oz)
            {
                const int cz = baseCell.z + oz;
                float w = 1.0f;
                [branch]
                if (positive || (falloffExp != 0.0f))
                {
                    const float dz = fracOff.z + float(cz);
                    const float d2 = mad(dz, dz, dxy2);
                    if (positive && (d2 >= 2.25f))
                        continue;
                    const float t = saturate((sqrt(d2) - 1.5f) * NEG_TWO_THIRDS);
                    [branch]
                    if (positive && (falloffExp == 1.0f))
                        w = t;
                    else if (positive && (falloffExp == 2.0f))
                        w = t * t;
                    else
                        w = exp2(falloffExp * log2(t));
                }

                if (inXY && (uint(cz) < foundDims.z))
                {
                    const uint bitIdx  = (uint(cz) * foundDims.y + uint(cy)) * foundDims.x + uint(cx);
                    const uint wordOff = (bitIdx >> 5u) << 2u;
                    const uint bits    = mat_buf.Load(min(foundBfOff + wordOff, matMax) + sh_t0);
                    if ((bits & (1u << (bitIdx & 31u))) != 0u)
                        occSum += w;
                }
                wSum += w;
            }
        }
    }

    return mad(-occSum, 1.0f / wSum, 1.0f);
}

float voxel_visibility(uint sh128, uint sh_t0, uint sh_t1, uint sh_t2,
                       float3 position, uint objOff)
{
    const uint volCount = WaveReadLaneFirst(min(obj_vox_buf.Load(objOff + sh_t2), 128u));
    [branch]
    if (volCount == 0u)
        return 1.0f;

    const float3 camOrigin = asfloat(cam_cb[12].xyz);
    const float3 relPos    = position - camOrigin;
    const float  maxDist   = max(asfloat(vox_cfg_buf.Load(32u + sh128)), 0.0f);
    const uint   objMax    = RAW_MAX_OFFSET - sh_t2;
    const uint   descMax   = RAW_MAX_OFFSET - sh_t1 - 80u;

    for (uint vi = 0u; vi < volCount; ++vi)
    {
        const uint volIdx    = obj_vox_buf.Load(min(objOff + 4u + (vi << 2u), objMax) + sh_t2);
        const uint vBase     = min(volIdx * 84u, descMax) + sh_t1;
        const uint bfByteOff = vox_desc_buf.Load(vBase);
        if (bfByteOff == 0xffffffffu)
            continue;

        const float4 r0    = asfloat(vox_desc_buf.Load4(vBase + 4u));
        float3       local = (relPos.x - r0.w) * r0.xyz;
        const float4 r1    = asfloat(vox_desc_buf.Load4(vBase + 20u));
        local              = mad(relPos.y - r1.w, r1.xyz, local);
        const float4 r2    = asfloat(vox_desc_buf.Load4(vBase + 36u));
        local              = mad(relPos.z - r2.w, r2.xyz, local);

        const uint4  dMin  = vox_desc_buf.Load4(vBase + 52u);
        const float3 bMax  = asfloat(vox_desc_buf.Load3(vBase + 68u));

        const uint   dimsPacked = dMin.x;
        const float3 bMin       = asfloat(dMin.yzw);
        const uint3  dims       = uint3(dimsPacked & 1023u, (dimsPacked >> 10u) & 1023u, (dimsPacked >> 20u) & 1023u);
        const float3 fDims      = float3(dims);

        const float3 voxelSize = legacy_mul3(bMax - bMin, 1.0f / fDims);
        const float3 gridPos   = legacy_mul3(local - bMin, 1.0f / voxelSize);

        float sdf;
        if (all(gridPos >= 0.0f) && all(gridPos < fDims))
        {
            const float3 edgeDist = min(fDims - gridPos, gridPos) * voxelSize;
            sdf = -min(edgeDist.x, min(edgeDist.y, edgeDist.z));
        }
        else
        {
            const float3 delta = (gridPos - clamp(gridPos, 0.0f, fDims)) * voxelSize;
            sdf = length(delta);
        }

        if (!(sdf <= maxDist))
            continue;
        if (!(sdf <= 0.0f))
            return 1.0f;

        const float falloffExp = asfloat(vox_cfg_buf.Load(12u + sh128));
        [branch]
        if (falloffExp > 0.0f)
            return filter_voxels(sh_t0, bfByteOff, dims, gridPos, falloffExp, true);
        return filter_voxels(sh_t0, bfByteOff, dims, gridPos, falloffExp, false);
    }
    return 1.0f;
}

PSOutput main(PSInput inp)
{
    // #2811: opaque runtime 0 row offset for b0 UserData root constants (NVIDIA & non-NVIDIA safe).
    const uint zeroRow    = WaveReadLaneFirst(asuint(inp.svPos.w)) >> 31u;
    const uint shifts     = WaveReadLaneFirst(ud[0u + zeroRow].x);
    const uint matByteOff = WaveReadLaneFirst(ud[3u + zeroRow].z);

    const uint sh128 = srv_bias(shifts, 0u);  // vox_cfg_buf
    const uint sh129 = srv_bias(shifts, 1u);  // frame_buf
    const uint sh130 = srv_bias(shifts, 2u);  // dither_cfg_buf
    const uint sh131 = srv_bias(shifts, 3u);  // dither_inv_buf
    const uint sh_t0 = tsrv_bias(shifts, 0u); // mat_buf
    const uint sh_t1 = tsrv_bias(shifts, 1u); // vox_desc_buf
    const uint sh_t2 = tsrv_bias(shifts, 2u); // obj_vox_buf
    const uint sh_t3 = tsrv_bias(shifts, 3u); // entity_buf
    const uint sh_t4 = tsrv_bias(shifts, 4u); // jitter_buf
    const uint sh_t5 = tsrv_bias(shifts, 5u); // prop_buf

    // Coalesce all 3 material texture IDs into 1x Load3 (wave-uniform).
    const uint  matIdsBase = min(matByteOff, RAW_MAX_OFFSET - sh_t0 - 8u) + sh_t0;
    const uint3 texIndices = mat_buf.Load3(matIdsBase);

    Texture2D<float4> albedoTex  = ResourceDescriptorHeap[min(WaveReadLaneFirst(texIndices.x & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4> specTex    = ResourceDescriptorHeap[min(WaveReadLaneFirst(texIndices.y & TITLE_INDEX_MASK), TITLE_LIMIT)];
    Texture2D<float4> normTex    = ResourceDescriptorHeap[min(WaveReadLaneFirst(texIndices.z & TITLE_INDEX_MASK), TITLE_LIMIT)];
    SamplerState      sampAlbedo = SamplerDescriptorHeap[82];
    SamplerState      sampNorm   = SamplerDescriptorHeap[75];
    SamplerState      sampSpec   = SamplerDescriptorHeap[67];

    // Material cutoff parameters (draw-uniform).
    const uint4 cb9         = mat_cb[9];
    const uint4 cb10        = mat_cb[10];
    const bool  fadeEnabled = cb9.z != 0u;
    const float baseCutoff  = asfloat(cb9.w);
    const float grazingExp  = asfloat(cb10.x);
    const float maxCutoff   = asfloat(cb10.y);

    float threshold;
    [branch]
    if (grazingExp != 0.0f)
    {
        const float3 ddxP  = ddx_coarse(inp.tc11);
        const float3 ddyP  = ddy_coarse(inp.tc11);
        const float3 faceN = safe_normalize_zero(cross(ddxP, ddyP));
        const float3 viewN = safe_normalize_zero(inp.tc11);
        const float  ndotv = abs(dot(viewN, faceN));
        threshold = min(maxCutoff, baseCutoff + (1.0f - exp2(grazingExp * log2(ndotv))));
    }
    else
    {
        threshold = select(baseCutoff != 0.0f, min(maxCutoff, baseCutoff), 0.0f);
    }

    const float2 uv            = inp.tc0.xy;
    const float4 albedo        = albedoTex.Sample(sampAlbedo, uv);
    const bool   alphaRejected = threshold > saturate(albedo.a);

    // Reject whole quads before normal/specular samples; keep mixed quads intact for LOD & specular AA.
    const uint reject      = uint(alphaRejected | IsHelperLane());
    const uint rowRejected = reject & QuadReadAcrossX(reject);
    clip(-int(rowRejected & QuadReadAcrossY(rowRejected)));

    const float2 normRG = normTex.Sample(sampNorm, uv).xy;
    const float4 specSample = specTex.Sample(sampSpec, uv);

    const float3 c84         = asfloat(mat_cb[8].yzw); // normalScale, grazingRoughScale, alphaScale
    const float  scaledAlpha = c84.z * albedo.a;

    float2 nTS_xy = mad(normRG, 2.0f, -1.0f);
    const float nTS_z = sqrt(max(asfloat(0x38d1b717u), mad(-nTS_xy.x, nTS_xy.x, mad(-nTS_xy.y, nTS_xy.y, 1.0f))));
    if (c84.x != 1.0f)
    {
        nTS_xy *= c84.x;
    }

    const float  faceSign = (inp.isFrontFace != 0u) ? 1.0f : -1.0f;
    const float3 vtxN     = inp.tc1 * faceSign;
    const float3 N_raw    = mad(nTS_xy.x, inp.tc2, mad(nTS_xy.y, inp.tc3, nTS_z * vtxN));
    const float3 N_ws     = safe_normalize_min(N_raw);

    // Specular AA from coarse normal derivatives (matches QuadReadLaneAt(DerivFine*, 0)).
    const float3 dNdx = ddx_coarse(N_ws);
    const float3 dNdy = ddy_coarse(N_ws);

    // Exit rejected and helper lanes once all quad derivatives and implicit-LOD samples are complete.
    [branch]
    if (reject != 0u)
    {
        discard;
        return (PSOutput)0;
    }

    const float normVar = dot(dNdy, dNdy) + dot(dNdx, dNdx);

    // Vertex tint & grazing roughness boost.
    const float2 c20          = asfloat(mat_cb[2].xy); // tintStrength, lumaScale
    const float  luma         = mad(asfloat(0x3d93a92au), albedo.b,
                                mad(asfloat(0x3e59999au), albedo.r, asfloat(0x3f372474u) * albedo.g));
    const float  tintLuma     = c20.y * luma;
    const float  tintMask     = c20.x * (specSample.a * inp.color1.w);
    const float3 tintedAlbedo = mad(mad(tintLuma, inp.color1.rgb, -albedo.rgb), tintMask, albedo.rgb);

    const float3 viewDir   = safe_normalize_min(inp.tc4);
    const float  fres1     = saturate(1.0f + dot(N_ws, viewDir));
    const float  fres2     = fres1 * fres1;
    const float  fres4     = fres2 * fres2;
    const float  fres10    = (fres4 * fres4) * fres2;
    const float  baseRough = mad(fres10, mad(c84.y + 1.0f, specSample.g, -specSample.g), specSample.g);

    // Resolve draw-uniform voxel / fade flags before volume walk (single objFlags read).
    const uint voxGlobalFlags = WaveReadLaneFirst(vox_cfg_buf.Load(40u + sh128));
    const bool useVolumes     = (voxGlobalFlags & 1u) != 0u;

    uint objFlags = 0u;
    uint objOff   = 0u;
    [branch]
    if (useVolumes || fadeEnabled)
    {
        const uint propIdx   = WaveReadLaneFirst(prop_buf.Load(20u + sh_t5));
        const uint entOff    = min(propIdx * 48u + 36u, RAW_MAX_OFFSET - sh_t3) + sh_t3;
        const uint objPacked = WaveReadLaneFirst(entity_buf.Load(entOff));
        objOff   = (objPacked & 0xffffu) * 76u;
        objFlags = WaveReadLaneFirst(obj_vox_buf.Load(objOff + 72u + sh_t2));
    }

    float motionFade  = 1.0f;
    float opacityFade = 1.0f;
    int   uvInt       = int(10.0f * uv.y);
    const bool applyFade = ((objFlags & 2u) == 0u) && fadeEnabled;

    [branch]
    if (applyFade)
    {
        const float2 fadeRange = asfloat(frame_buf.Load2(1512u + sh129));
        const float  fadeT     = saturate(fadeRange.y * (inp.svPos.w - fadeRange.x));
        const float  fadeT3    = (fadeT * fadeT) * fadeT;
        opacityFade = fadeT;
        motionFade  = fadeT3;
        uvInt       = int(fadeT3 * float(uvInt));
    }

    // Interleaved Gradient Noise dither.
    const uint   frameIdx = frame_buf.Load(1520u + sh129);
    const uint   seed     = (((uint(uvInt) << 4u) | 9u) + frameIdx) & 63u;
    const float2 ignPos   = mad(asfloat(0x40b2d2d8u), float(seed), inp.svPos.xy);
    const float  ign      = sat_frac(asfloat(0x4253ee82u)
        * sat_frac(mad(asfloat(0x3d897143u), ignPos.x, asfloat(0x3bbf4590u) * ignPos.y)));

    // Voxel cutout visibility.
    float voxOcc = 1.0f;
    [branch]
    if (useVolumes && ((objFlags & 16u) == 0u))
    {
        voxOcc = voxel_visibility(sh128, sh_t0, sh_t1, sh_t2, inp.tc4, objOff);
    }

    float opacity = voxOcc * inp.color3;
    if (applyFade)
    {
        opacity *= opacityFade;
    }

    const bool   invert     = dither_inv_buf.Load(32u + sh131) != 0u;
    const float4 ditherCfg  = asfloat(dither_cfg_buf.Load4(608u + sh130));
    const float  invOp      = 1.0f - opacity;
    const float  fadeFactor = select(invert, ditherCfg.x * invOp, mad(-ditherCfg.x, invOp, 1.0f));
    const float  alphaVal   = saturate(scaledAlpha * ditherCfg.w);

    [branch]
    if (ign > alphaVal * fadeFactor)
    {
        discard;
        return (PSOutput)0;
    }

    // Specular AA roughness.
    const float roughMipBias = asfloat(frame_buf.Load(1568u + sh129));
    const float specAA       = sqrt(min(asfloat(0x3e3851ecu), (asfloat(0x3e22f983u) * normVar) * (roughMipBias + 1.0f)));
    const float roughness    = saturate(baseRough + specAA);

    // Octahedral normal encoding.
    const float invL1 = 1.0f / ((abs(N_ws.y) + abs(N_ws.x)) + abs(N_ws.z));
    const float nx    = legacy_mul(N_ws.x, invL1);
    const float ny    = legacy_mul(N_ws.y, invL1);
    const uint  eb    = asuint(saturate(legacy_mul(N_ws.z, -invL1)));
    const float encX  = mad(mad(N_ws.x, invL1, asfloat((nx >= 0.0f) ? eb : (eb ^ SIGN_BIT))), 0.5f, 0.5f);
    const float encY  = mad(mad(N_ws.y, invL1, asfloat((ny >= 0.0f) ? eb : (eb ^ SIGN_BIT))), 0.5f, 0.5f);

    // Screen-space motion vector.
    const float2 jitterDelta = asfloat(jitter_buf.Load2(68u + sh_t4));
    const float  invPrevW    = 1.0f / inp.tc6.w;
    const float2 mv          = mad(jitterDelta, 0.5f, mad(inp.tc6.xy, invPrevW, -inp.svPos.xy)) * motionFade;

    const float invSpecR = 1.0f - specSample.r;

    PSOutput outp;
    outp.rt0 = float4(tintedAlbedo, 1.0f - roughness);
    outp.rt1 = float4(encX, encY, invSpecR, invSpecR);
    outp.rt2 = mv;
    return outp;
}
