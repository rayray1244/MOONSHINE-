// 2d0cace65bc05bb2, pixel: PS_HairStrandVBuffer_8e7634e5
// Hair strand visibility-buffer pixel shader with 2x2 subpixel mask + IGN alpha dither.
//
// Interface (100% promoted; zero t252/t253):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS,
//     ud[2].z = hairFlags (dw 10), ud[3].y = hairId (dw 13), 16 DW)
//     Uses #2811 opaque row-zero guard (works on NVIDIA and non-NVIDIA).
//   - t128, space1: promoted root raw SRV (.srvs, 2 DW): t128=(0,13,1524B)
//   - t0,   space2: promoted table raw SRV (.tsrvs, 1 DW): t0=(0,21,raw), shift in bits [31:30] of ud[0].x
//   - Total root signature: 19 DW <= 35 DW (saves 4 DW vs shift 16).
//
// Key lossless optimizations vs translated GFX10->DXIL:
//   1. Replaces 64-bit integer (i64) bit-packing chain with 100% bit-exact 32-bit shifts/ORs
//      (drops 64-bit integer shader requirement & split-register emulation).
//   2. Eliminates dead SV_Barycentrics.z read on the killed path (value was always discarded or
//      shifted out by 68 bits) and discards 2x2-culled pixels before loading frame index / running IGN.
//   3. Hoists draw-uniform SRV/UserData reads into wave-uniform registers (UR on Blackwell).

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

ByteAddressBuffer bufFrame   : register(t128, space1); // (0, 13) 1524 B, shift [1:0]
ByteAddressBuffer bufHairCfg : register(t0,   space2); // (0, 21) raw,    shift [31:30]

static const uint RAW_MAX_OFFSET = 2147483584u;

float frac_gcn(float x)
{
    float f = frac(x);
    return select(f >= 1.0f, asfloat(0x3f7fffffu), f);
}

struct PSInput
{
    noperspective float4 pos   : SV_Position; // reg 0 xyzw
    nointerpolation uint tc0   : TEXCOORD0;   // reg 1 x
    linear float         alpha : TEXCOORD6;   // reg 2 x
};

uint2 main(PSInput i) : SV_Target0
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow   = WaveReadLaneFirst(asuint(i.pos.w)) >> 31u;
    uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);
    uint hairFlags = WaveReadLaneFirst(ud[2u + zeroRow].z); // dw 10
    uint hairId    = WaveReadLaneFirst(ud[3u + zeroRow].y); // dw 13

    uint sh0      = (shiftWord >> 28u) & 12u;
    uint cfgOff   = min(hairId * 336u + 140u, RAW_MAX_OFFSET - sh0) + sh0;
    uint maskByte = WaveReadLaneFirst(bufHairCfg.Load(cfgOff)) >> 24u;

    uint px      = uint(i.pos.x);
    uint py      = uint(i.pos.y);
    uint quadBit = 1u << ((px & 1u) | ((py & 1u) << 1u));
    if ((maskByte & quadBit) == 0u)
    {
        discard;
        return uint2(0u, 0u);
    }

    uint  sh128 = (shiftWord & 3u) << 2u;
    uint  frame = WaveReadLaneFirst(bufFrame.Load(1520u + sh128));
    float seedF = float(((i.tc0 >> 23u) + frame + 37u) & 63u);

    float ny  = mad(asfloat(0x40b2d2d8u), seedF, i.pos.y);
    float nx  = mad(asfloat(0x40b2d2d8u), seedF, i.pos.x);
    float ign = frac_gcn(asfloat(0x4253ee82u) *
                         frac_gcn(mad(asfloat(0x3d897143u), nx, asfloat(0x3bbf4590u) * ny)));

    if (i.alpha < ign)
    {
        discard;
        return uint2(0u, 0u);
    }

    // 100% bit-exact 32-bit equivalent of the 64-bit VBuffer pack:
    //   depth24 -> <<13 | hairId -> <<23 | (tc0 & 0x7FFFFF) -> <<3 | hairFlags -> <<1
    uint d   = uint(mad(asfloat(0x4b7fffffu), saturate(i.pos.z), 0.5f));
    uint lo1 = hairId | (d << 13u);
    uint lo2 = (i.tc0 & 0x007fffffu) | (lo1 << 23u);
    uint hi2 = ((d >> 19u) << 23u) | (lo1 >> 9u);
    uint lo3 = hairFlags | (lo2 << 3u);
    uint hi3 = (hi2 << 3u) | (lo2 >> 29u);
    return uint2(lo3 << 1u, (hi3 << 1u) | (lo3 >> 31u));
}
