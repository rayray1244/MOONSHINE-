// 4e1ca5001eccbd27, pixel: PS_LinearDepthOpaque_f1f2249c
// Linear depth + slope-scaled bias + optional IGN LOD-fade dither pixel shader (opaque variant).
//
// Interface (100% statically promoted, ZERO b0 / t252 / t253):
//   - b128, space1: native root CBV (.cbvs, 2 DW): b128=(1, 11)
//
// Key lossless optimizations vs translated GFX10->DXIL (58 IR insts, 4 BBs, 1 PHI, 3x QuadReadLaneAt):
//   1. Replaces 3x QuadReadLaneAt + 3x bitcast + 2x fsub software quad-derivative sequence with native
//      hardware ddx_coarse/ddy_coarse (2 ops instead of 8, drops Wave level operations requirement).
//   2. Guards the 12-op IGN dither computation behind a draw-uniform `thresh < 1.0f` check (from cb128[26].w):
//      for non-fading opaque draws (`thresh >= 1.0f`, where `thresh >= frac_gcn(...)` is always true),
//      skips SV_Position reads and all IGN math completely.

cbuffer Cb128 : register(b128, space1)
{
    float4 cb128[27]; // (1, 11)
};

float frac_gcn(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3f7fffffu), f);
}

struct PSInput
{
    noperspective float4 pos : SV_Position; // reg 0 xyzw
    linear float3        tc0 : TEXCOORD0;   // reg 1 xyz
    linear float2        tc1 : TEXCOORD1;   // reg 2 xy (unused; preserves exact VS->PS signature)
};

float main(PSInput i) : SV_Depth
{
    float4 c26    = cb128[26]; // x=depthBias, y=slopeScale, w=ditherAlpha
    float  invFar = cb128[25].w;

    float dist     = sqrt(mad(i.tc0.z, i.tc0.z, mad(i.tc0.y, i.tc0.y, i.tc0.x * i.tc0.x)));
    float linD     = invFar * (c26.x + dist);
    float slope    = max(abs(ddx_coarse(linD)), abs(ddy_coarse(linD)));
    float outDepth = saturate(mad(slope, abs(c26.y), linD));

    float thresh = saturate(c26.w + c26.w);
    [branch] if (thresh < 1.0f)
    {
        float px   = i.pos.x + asfloat(0x42492d33u);
        float py   = i.pos.y + asfloat(0x42492d33u);
        float ign0 = frac_gcn(mad(asfloat(0x3bbf4590u), py, asfloat(0x3d897143u) * px));
        float ign  = frac_gcn(asfloat(0x4253ee82u) * ign0);
        outDepth   = select(thresh >= ign, outDepth, 1.0f);
    }

    return outDepth;
}
