// bff8660bf8e29c26, pixel: PS_LinearDepth_1b4b70ba
// Alpha-tested linear depth + slope-scaled bias + optional IGN LOD-fade dither pixel shader.
//
// Interface (100% statically promoted, ZERO t252 / t253):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS, ud[3].z = material byte offset)
//     Uses #2811 opaque row-zero guard (works on NVIDIA and non-NVIDIA).
//   - b128, space1: native root CBV (.cbvs, 2 DW): b128=(1, 11)
//   - t128, space1: native root raw SRV (.srvs, 2 DW): t128=(1, 1, 16 B), shift [1:0]
//   - t0,   space2: native table raw SRV (.tsrvs, 1 DW): t0=(0, 86, raw), shift [31:30]
//   - ResourceDescriptorHeap[min(idx, TITLE_LIMIT)]: material alpha texture
//   - SamplerDescriptorHeap[82]: title material sampler (promoted_samplers cleared for replacements)
//
// Key lossless optimizations vs translated GFX10->DXIL (110 IR insts, 7 BBs, 2 PHIs, 3x QuadReadLaneAt):
//   1. Guards the 12-op IGN dither computation behind a draw-uniform `thresh < 1.0f` check (cb128[26].w):
//      skips all IGN math when `thresh >= 1.0f` (where `thresh >= frac_gcn(...)` is always true).
//   2. Defers UserData loads (ud[0].x, ud[3].z) and TEXCOORD1 input read inside the draw-uniform
//      `alphaCutoff > 0.0f` branch, and hoists draw-uniform SRV/UserData reads into wave-uniform UR.
//   3. Early-outs entire alpha-culled waves (`!WaveActiveAnyTrue(keep)`) before TEXCOORD0 sqrt/depth work.
//   4. Replaces 3x QuadReadLaneAt + 3x bitcast + 2x fsub software quad-derivative sequence with native
//      hardware ddx_coarse/ddy_coarse in wave-uniform flow.

#pragma dxc diagnostic ignored "-Winline-asm"
#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

cbuffer Cb128 : register(b128, space1)
{
    float4 cb128[27]; // (1, 11)
};

ByteAddressBuffer bufScale  : register(t128, space1); // (1,  1) 16 B, shift [1:0]
ByteAddressBuffer bufTexIds : register(t0,   space2); // (0, 86) raw,  shift [31:30]

static const uint RAW_MAX_OFFSET   = 2147483584u;
static const uint TITLE_INDEX_MASK = 0x07ffffffu;

float frac_gcn(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3f7fffffu), f);
}

struct PSInput
{
    noperspective float4 pos : SV_Position; // reg 0 xyzw
    linear float3        tc0 : TEXCOORD0;   // reg 1 xyz
    linear float2        uv  : TEXCOORD1;   // reg 2 xy
};

float main(PSInput i) : SV_Depth
{
    float4 c26    = cb128[26]; // x=depthBias, y=slopeScale, z=alphaCutoff, w=ditherAlpha
    float  thresh = saturate(c26.w + c26.w);

    bool keep = true;
    [branch] if (thresh < 1.0f)
    {
        float px   = i.pos.x + asfloat(0x42492d33u);
        float py   = i.pos.y + asfloat(0x42492d33u);
        float ign0 = frac_gcn(mad(asfloat(0x3bbf4590u), py, asfloat(0x3d897143u) * px));
        float ign  = frac_gcn(asfloat(0x4253ee82u) * ign0);
        keep = (thresh >= ign);
    }

    [branch] if (c26.z > 0.0f)
    {
        // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
        uint zeroRow   = WaveReadLaneFirst(asuint(i.pos.w)) >> 31u;
        uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);
        uint matOff    = WaveReadLaneFirst(ud[3u + zeroRow].z);

        uint sh128 = (shiftWord & 3u) << 2u;
        uint sh0   = (shiftWord >> 28u) & 12u;

        uint  texId      = WaveReadLaneFirst(bufTexIds.Load(min(matOff, RAW_MAX_OFFSET - sh0) + sh0));
        float alphaScale = WaveReadLaneFirst(asfloat(bufScale.Load(sh128)));

        Texture2D<float4> tex  = ResourceDescriptorHeap[min(texId & TITLE_INDEX_MASK, TITLE_LIMIT)];
        SamplerState      samp = SamplerDescriptorHeap[82];

        float texAlpha  = tex.Sample(samp, i.uv).w;
        bool  alphaPass = (mad(alphaScale, texAlpha, -c26.z) > 0.0f);
        keep = select(alphaPass, keep, false);
    }

    [branch] if (!WaveActiveAnyTrue(keep))
    {
        return 1.0f;
    }

    float invFar = cb128[25].w;
    float dist   = sqrt(mad(i.tc0.z, i.tc0.z, mad(i.tc0.y, i.tc0.y, i.tc0.x * i.tc0.x)));
    float linD   = invFar * (c26.x + dist);
    float slope  = max(abs(ddx_coarse(linD)), abs(ddy_coarse(linD)));
    return select(keep, saturate(mad(slope, abs(c26.y), linD)), 1.0f);
}
