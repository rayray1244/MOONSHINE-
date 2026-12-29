// 3084ebdc38f9b9ec, pixel: PS_CascadeShadows_texture_a14f0f80
// Alpha-tested cascade shadow map pixel shader.
//
// Interface (100% promoted; zero t252/t253):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS, ud[3].z = material byte offset)
//     Uses #2811 opaque row-zero guard (works on NVIDIA and non-NVIDIA).
//   - t128..t129, space1: promoted root raw SRVs (.srvs, 4 DW): t128=(0,32,20B), t129=(1,1,16B)
//   - t0, space2: promoted table raw SRV (.tsrvs, 1 DW): t0=(0,58,raw), shift in bits [31:30] of ud[0].x
//   - ResourceDescriptorHeap[min(idx, TITLE_LIMIT)]: material alpha texture
//   - SamplerDescriptorHeap[67]: title material sampler (promoted_samplers cleared for replacements)
//   - Total root signature: 25 DW on NV (21 DW non-NV) <= 35 DW.
//
// Key lossless optimizations vs translated GFX10->DXIL:
//   1. Removes dead IsHelperLane() + 2x QuadOp + branch + duplicate discard sequence from console WQM lowering.
//   2. Hoists draw-uniform SRV/UserData reads into wave-uniform values (UR on Blackwell) and issues
//      t128 cutoff load concurrently before texture sample to hide memory latency.

#pragma dxc diagnostic ignored "-Winline-asm"
#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

ByteAddressBuffer bufCutoff : register(t128, space1); // (0, 32) 20 B, shift [1:0]
ByteAddressBuffer bufScale  : register(t129, space1); // (1,  1) 16 B, shift [3:2]
ByteAddressBuffer bufTexIds : register(t0,   space2); // (0, 58) raw,  shift [31:30]

static const uint RAW_MAX_OFFSET   = 2147483584u;
static const uint TITLE_INDEX_MASK = 0x07ffffffu;

struct PSInput
{
    noperspective float4 pos : SV_Position; // reg 0 xyzw
    linear float2        uv  : TEXCOORD0;   // reg 1 xy
    linear float4        col : COLOR0;      // reg 2 xyzw (.w used)
};

void main(PSInput i)
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow   = WaveReadLaneFirst(asuint(i.pos.w)) >> 31u;
    uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);
    uint matOff    = WaveReadLaneFirst(ud[3u + zeroRow].z);

    uint sh128 = (shiftWord & 3u) << 2u;
    uint sh129 = shiftWord & 12u;
    uint sh0   = (shiftWord >> 28u) & 12u;

    uint  texId      = WaveReadLaneFirst(bufTexIds.Load(min(matOff, RAW_MAX_OFFSET - sh0) + sh0));
    float alphaScale = WaveReadLaneFirst(asfloat(bufScale.Load(sh129)));
    float cutoff     = WaveReadLaneFirst(asfloat(bufCutoff.Load(16u + sh128)));

    Texture2D<float4> tex  = ResourceDescriptorHeap[min(texId & TITLE_INDEX_MASK, TITLE_LIMIT)];
    SamplerState      samp = SamplerDescriptorHeap[67];

    float texAlpha = tex.Sample(samp, i.uv).w;
    if (cutoff > (((i.col.w * alphaScale) * 2.0f) * texAlpha))
    {
        discard;
    }
}
