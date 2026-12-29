// 398971d1222d8f95, pixel: PS_DeferredPedTexturedNC_b1a27fc2
// Pedestrian deferred PBR G-buffer fill (skin, clothing, tattoos, decals, wounds, wetness,
// sweat/wrinkles, anisotropic tangent frame, specular AA, 6 MRTs).
//
// Interface (100% statically promoted, ZERO t252 / t253 / t245, 33 root DW NV / 29 DW non-NV vs 35 stock):
//   - b0, space0:       UserData (uint4 ud[4]; ud[0u + zeroRow].x = shift 0, ud[3u + zeroRow].z = matOff)
//                       All b0 reads add opaque zeroRow = WaveReadLaneFirst(asuint(inp.pos.w)) >> 31u (#2811).
//   - b128..b133, sp1:  6 native root CBVs (.cbvs, 12 DW) with direct static constant-bank indexing.
//   - t0..t21, space2:  22 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW):
//                         t0..t14 = 15 raw buffers (shifts in bits [31:2] of ud[0].x, including
//                         5 promoted from t252: (1,5), (0,82), (1,0), (1,6), (1,1));
//                         t15..t20 = 6 Texture2D<float4>;
//                         t21      = Texture3D<float4> promoted from t252 (1,9).
//   - s0..s2, space0:   3 immediate static samplers (0 DW) + SamplerDescriptorHeap[75, 80, 82].
//   - ResourceDescriptorHeap[idx]: bindless material/decal/tattoo/detail textures.
//
// Key lossless optimizations vs translated GFX10->DXIL (12,056 LL lines, 10,466 insts, 392 raw loads, 35 DW):
//   1. Promotes all 6 remaining t252 slot_views ((1,5) 27x, (0,82) 8x, (1,9) tex3d 3x, (1,0) 3x,
//      (1,6) 2x, (1,1) 1x) into the 1-DW .tsrvs bundle, eliminating t252 (-2 root DW), all 44 t252
//      descriptor table loads, and all 44 raw-buffer heap handle opens.
//   2. Coalesces contiguous scalar RawBufferLoads across T0..T14 into Load2/Load3/Load4 transactions
//      and deduplicates dominated read-only buffer loads and GetDimensions size queries.
//   3. Uses opaque #2811 row-zero guard on b0 (works on NVIDIA and non-NVIDIA) with shift 0 in free
//      ud[0].x, static constant-bank indexing on b128..b133, and SamplerDescriptorHeap[75/80/82].

#pragma dxc diagnostic ignored "-Winline-asm"

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

// Native promoted root CBVs (.cbvs, space1).
cbuffer Cb128 : register(b128, space1) { uint4 cb128[16]; }; // (2, 0)
cbuffer Cb129 : register(b129, space1) { uint4 cb129[4];  }; // (1, 13)
cbuffer Cb130 : register(b130, space1) { uint4 cb130[8];  }; // (0, 192)
cbuffer Cb131 : register(b131, space1) { uint4 cb131[4];  }; // (1, 11)
cbuffer Cb132 : register(b132, space1) { uint4 cb132[12]; }; // (1, 10)
cbuffer Cb133 : register(b133, space1) { uint4 cb133[2];  }; // (1, 12)

// Native promoted descriptor-table SRVs (.tsrvs, space2; 22 contiguous entries = 1 DW bundle).
// Raw buffers t0..t14 pack 2-bit alignment shifts in bits [31:2] of ud[0].x (treg -> bits [31-2*r : 30-2*r]).
ByteAddressBuffer T0  : register(t0,  space2); // (1,   2) raw
ByteAddressBuffer T1  : register(t1,  space2); // (1,   3) raw
ByteAddressBuffer T2  : register(t2,  space2); // (0,   1) raw
ByteAddressBuffer T3  : register(t3,  space2); // (0,  24) raw
ByteAddressBuffer T4  : register(t4,  space2); // (0,  55) raw
ByteAddressBuffer T5  : register(t5,  space2); // (0,  86) raw
ByteAddressBuffer T6  : register(t6,  space2); // (0,   2) raw
ByteAddressBuffer T7  : register(t7,  space2); // (0,  22) raw
ByteAddressBuffer T8  : register(t8,  space2); // (0,  89) raw
ByteAddressBuffer T9  : register(t9,  space2); // (0,  50) raw
ByteAddressBuffer T10 : register(t10, space2); // (1,   5) raw (promoted from t252, 27x)
ByteAddressBuffer T11 : register(t11, space2); // (0,  82) raw (promoted from t252, 8x)
ByteAddressBuffer T12 : register(t12, space2); // (1,   0) raw (promoted from t252, 3x)
ByteAddressBuffer T13 : register(t13, space2); // (1,   6) raw (promoted from t252, 2x)
ByteAddressBuffer T14 : register(t14, space2); // (1,   1) raw (promoted from t252, 1x)

Texture2D<float4> T15 : register(t15, space2); // (1,   8) tex2d
Texture2D<float4> T16 : register(t16, space2); // (0,  93) tex2d
Texture2D<float4> T17 : register(t17, space2); // (0, 114) tex2d
Texture2D<float4> T18 : register(t18, space2); // (0, 121) tex2d
Texture2D<float4> T19 : register(t19, space2); // (0, 136) tex2d
Texture2D<float4> T20 : register(t20, space2); // (0, 150) tex2d
Texture3D<float4> T21 : register(t21, space2); // (1,   9) tex3d (promoted from t252, 3x)

// Immediate static samplers (space0, 0 DW).
SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);

static const uint RAW_MAX_OFFSET = 2147483584u;

uint tsrv_bias(uint sw, uint treg)
{
    return ((sw >> (30u - (treg << 1u))) & 3u) << 2u;
}

uint raw_addr(uint off, uint bias)
{
    return min(off, RAW_MAX_OFFSET - bias) + bias;
}

struct PsIn
{
    float4 pos  : SV_Position;
    float4 tc0  : TEXCOORD0;
    float4 tc1  : TEXCOORD1;
    float4 tc2  : TEXCOORD2;
    float4 tc3  : TEXCOORD3;
    float3 tc4  : TEXCOORD4;
    float  tc7  : TEXCOORD7;
    float3 tc5  : TEXCOORD5;
    float  tc8  : TEXCOORD8;
    float3 tc6  : TEXCOORD6;
    float  tc14 : TEXCOORD14;
    float4 tc11 : TEXCOORD11;
    float3 tc12 : TEXCOORD12;
    float  tc15 : TEXCOORD15;
    float3 tc13 : TEXCOORD13;
    float  tc16 : TEXCOORD16;
    float4 tc18 : TEXCOORD18;
    float3 tc19 : TEXCOORD19;
    float  col1 : COLOR1;
    uint   ff   : SV_IsFrontFace;
};

struct PsOut
{
    float4 rt0 : SV_Target0;
    float4 rt1 : SV_Target1;
    float4 rt2 : SV_Target2;
    float4 rt3 : SV_Target3;
    float2 rt4 : SV_Target4;
    float4 rt5 : SV_Target5;
};

PsOut main(PsIn inp)
{
    PsOut o = (PsOut)0;
    const uint zeroRow   = WaveReadLaneFirst(asuint(inp.pos.w)) >> 31u;
    const uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);

    const uint b0  = tsrv_bias(shiftWord,  0u);
    const uint b1  = tsrv_bias(shiftWord,  1u);
    const uint b2  = tsrv_bias(shiftWord,  2u);
    const uint b3  = tsrv_bias(shiftWord,  3u);
    const uint b4  = tsrv_bias(shiftWord,  4u);
    const uint b5  = tsrv_bias(shiftWord,  5u);
    const uint b6  = tsrv_bias(shiftWord,  6u);
    const uint b7  = tsrv_bias(shiftWord,  7u);
    const uint b8  = tsrv_bias(shiftWord,  8u);
    const uint b9  = tsrv_bias(shiftWord,  9u);
    const uint b10 = tsrv_bias(shiftWord, 10u);
    const uint b11 = tsrv_bias(shiftWord, 11u);
    const uint b12 = tsrv_bias(shiftWord, 12u);
    const uint b13 = tsrv_bias(shiftWord, 13u);
    const uint b14 = tsrv_bias(shiftWord, 14u);

    SamplerState smp75 = SamplerDescriptorHeap[75u];
    SamplerState smp80 = SamplerDescriptorHeap[80u];
    SamplerState smp82 = SamplerDescriptorHeap[82u];
    uint _dim_T10; T10.GetDimensions(_dim_T10);
    const uint sz_T10 = max(_dim_T10, b10) - b10;
    uint _dim_T11; T11.GetDimensions(_dim_T11);
    const uint sz_T11 = max(_dim_T11, b11) - b11;
    uint _dim_T12; T12.GetDimensions(_dim_T12);
    const uint sz_T12 = max(_dim_T12, b12) - b12;

    uint v226 = 0u;
    uint v227 = 0u;
    float v483 = 0.0f;
    float v484 = 0.0f;
    float v485 = 0.0f;
    float v513 = 0.0f;
    float v514 = 0.0f;
    float v515 = 0.0f;
    uint v531 = 0u;
    uint v532 = 0u;
    float v533 = 0.0f;
    float v534 = 0.0f;
    float v535 = 0.0f;
    float v536 = 0.0f;
    float v537 = 0.0f;
    float v724 = 0.0f;
    float v725 = 0.0f;
    float v726 = 0.0f;
    float v727 = 0.0f;
    float v728 = 0.0f;
    uint v851 = 0u;
    uint v852 = 0u;
    uint v853 = 0u;
    uint v854 = 0u;
    float v855 = 0.0f;
    float v856 = 0.0f;
    float v857 = 0.0f;
    float v858 = 0.0f;
    float v859 = 0.0f;
    float v860 = 0.0f;
    float v861 = 0.0f;
    float v862 = 0.0f;
    float v863 = 0.0f;
    float v864 = 0.0f;
    float v865 = 0.0f;
    uint v885 = 0u;
    uint v886 = 0u;
    uint v887 = 0u;
    uint v888 = 0u;
    float v889 = 0.0f;
    float v890 = 0.0f;
    float v891 = 0.0f;
    float v892 = 0.0f;
    float v893 = 0.0f;
    float v894 = 0.0f;
    float v895 = 0.0f;
    float v896 = 0.0f;
    float v897 = 0.0f;
    float v898 = 0.0f;
    float v899 = 0.0f;
    uint v900 = 0u;
    uint v945 = 0u;
    uint v946 = 0u;
    uint v947 = 0u;
    uint v948 = 0u;
    uint v949 = 0u;
    uint v950 = 0u;
    uint v951 = 0u;
    uint v952 = 0u;
    float v953 = 0.0f;
    float v954 = 0.0f;
    float v955 = 0.0f;
    float v956 = 0.0f;
    float v957 = 0.0f;
    float v958 = 0.0f;
    float v959 = 0.0f;
    float v960 = 0.0f;
    float v961 = 0.0f;
    float v962 = 0.0f;
    float v963 = 0.0f;
    float v964 = 0.0f;
    float v965 = 0.0f;
    float v966 = 0.0f;
    float v967 = 0.0f;
    float v968 = 0.0f;
    float v969 = 0.0f;
    float v1221 = 0.0f;
    float v1309 = 0.0f;
    float v1310 = 0.0f;
    float v1311 = 0.0f;
    float v1312 = 0.0f;
    float v1313 = 0.0f;
    float v1314 = 0.0f;
    float v1366 = 0.0f;
    float v1416 = 0.0f;
    float v1417 = 0.0f;
    float v1418 = 0.0f;
    float v1480 = 0.0f;
    float v1481 = 0.0f;
    float v1482 = 0.0f;
    float v1483 = 0.0f;
    float v1484 = 0.0f;
    float v1485 = 0.0f;
    float v1486 = 0.0f;
    float v1487 = 0.0f;
    float v1488 = 0.0f;
    float v1489 = 0.0f;
    float v1490 = 0.0f;
    float v1491 = 0.0f;
    float v1492 = 0.0f;
    float v1493 = 0.0f;
    float v1494 = 0.0f;
    uint v1497 = 0u;
    uint v1498 = 0u;
    uint v1499 = 0u;
    uint v1500 = 0u;
    uint v1501 = 0u;
    uint v1502 = 0u;
    uint v1503 = 0u;
    uint v1504 = 0u;
    float v1505 = 0.0f;
    float v1506 = 0.0f;
    float v1507 = 0.0f;
    float v1508 = 0.0f;
    float v1509 = 0.0f;
    float v1510 = 0.0f;
    float v1511 = 0.0f;
    float v1512 = 0.0f;
    float v1513 = 0.0f;
    float v1514 = 0.0f;
    float v1515 = 0.0f;
    float v1516 = 0.0f;
    float v1517 = 0.0f;
    float v1518 = 0.0f;
    float v1519 = 0.0f;
    float v1520 = 0.0f;
    float v1521 = 0.0f;
    uint v1530 = 0u;
    uint v1531 = 0u;
    uint v1532 = 0u;
    uint v1533 = 0u;
    uint v1534 = 0u;
    uint v1535 = 0u;
    uint v1536 = 0u;
    uint v1537 = 0u;
    uint v1538 = 0u;
    float v1539 = 0.0f;
    float v1540 = 0.0f;
    float v1541 = 0.0f;
    float v1542 = 0.0f;
    float v1543 = 0.0f;
    float v1544 = 0.0f;
    float v1545 = 0.0f;
    float v1546 = 0.0f;
    float v1547 = 0.0f;
    float v1548 = 0.0f;
    float v1549 = 0.0f;
    float v1550 = 0.0f;
    float v1551 = 0.0f;
    float v1552 = 0.0f;
    float v1553 = 0.0f;
    float v1554 = 0.0f;
    float v1555 = 0.0f;
    float v1617 = 0.0f;
    float v1618 = 0.0f;
    float v1619 = 0.0f;
    float v1620 = 0.0f;
    float v1621 = 0.0f;
    float v1622 = 0.0f;
    float v1623 = 0.0f;
    uint v1772 = 0u;
    uint v1773 = 0u;
    uint v1774 = 0u;
    float v1775 = 0.0f;
    float v1776 = 0.0f;
    float v1777 = 0.0f;
    float v1856 = 0.0f;
    uint v1873 = 0u;
    float v1874 = 0.0f;
    float v1875 = 0.0f;
    uint v1912 = 0u;
    uint v1913 = 0u;
    uint v1914 = 0u;
    float v1915 = 0.0f;
    float v1916 = 0.0f;
    float v1917 = 0.0f;
    uint v1966 = 0u;
    uint v1967 = 0u;
    uint v1968 = 0u;
    float v1969 = 0.0f;
    float v1970 = 0.0f;
    float v1971 = 0.0f;
    uint v2002 = 0u;
    uint v2003 = 0u;
    uint v2004 = 0u;
    float v2005 = 0.0f;
    float v2006 = 0.0f;
    float v2007 = 0.0f;
    float v2008 = 0.0f;
    float v2067 = 0.0f;
    uint v2089 = 0u;
    float v2090 = 0.0f;
    float v2091 = 0.0f;
    float v2092 = 0.0f;
    float v2093 = 0.0f;
    uint v2167 = 0u;
    float v2168 = 0.0f;
    float v2169 = 0.0f;
    float v2170 = 0.0f;
    uint v2210 = 0u;
    uint v2211 = 0u;
    uint v2212 = 0u;
    uint v2213 = 0u;
    uint v2214 = 0u;
    uint v2215 = 0u;
    uint v2216 = 0u;
    float v2217 = 0.0f;
    float v2218 = 0.0f;
    float v2219 = 0.0f;
    float v2220 = 0.0f;
    float v2221 = 0.0f;
    float v2222 = 0.0f;
    float v2223 = 0.0f;
    uint v2400 = 0u;
    uint v2401 = 0u;
    uint v2402 = 0u;
    uint v2403 = 0u;
    uint v2404 = 0u;
    uint v2405 = 0u;
    uint v2406 = 0u;
    float v2407 = 0.0f;
    uint v2433 = 0u;
    uint v2434 = 0u;
    uint v2435 = 0u;
    uint v2436 = 0u;
    uint v2437 = 0u;
    uint v2438 = 0u;
    uint v2439 = 0u;
    float v2440 = 0.0f;
    float v2481 = 0.0f;
    float v2482 = 0.0f;
    float v2483 = 0.0f;
    float v2484 = 0.0f;
    uint v2514 = 0u;
    uint v2515 = 0u;
    uint v2516 = 0u;
    uint v2517 = 0u;
    uint v2518 = 0u;
    uint v2519 = 0u;
    uint v2520 = 0u;
    float v2521 = 0.0f;
    float v2522 = 0.0f;
    float v2561 = 0.0f;
    uint v2576 = 0u;
    uint v2577 = 0u;
    uint v2578 = 0u;
    uint v2579 = 0u;
    uint v2580 = 0u;
    uint v2581 = 0u;
    uint v2582 = 0u;
    uint v2583 = 0u;
    uint v2584 = 0u;
    float v2585 = 0.0f;
    float v2586 = 0.0f;
    float v2587 = 0.0f;
    float v2588 = 0.0f;
    float v2589 = 0.0f;
    float v2590 = 0.0f;
    float v2591 = 0.0f;
    float v2628 = 0.0f;
    float v2629 = 0.0f;
    float v2630 = 0.0f;
    float v2676 = 0.0f;
    float v2677 = 0.0f;
    float v2678 = 0.0f;
    uint v2719 = 0u;
    uint v2720 = 0u;
    uint v2721 = 0u;
    uint v2722 = 0u;
    uint v2723 = 0u;
    float v2724 = 0.0f;
    float v2725 = 0.0f;
    float v2726 = 0.0f;
    float v2727 = 0.0f;
    float v2728 = 0.0f;
    uint v2862 = 0u;
    uint v2863 = 0u;
    float v2864 = 0.0f;
    uint v2877 = 0u;
    uint v2878 = 0u;
    float v2879 = 0.0f;
    uint v2927 = 0u;
    float v2928 = 0.0f;
    float v2929 = 0.0f;
    uint v2967 = 0u;
    uint v2968 = 0u;
    uint v2969 = 0u;
    uint v2970 = 0u;
    uint v2971 = 0u;
    uint v2972 = 0u;
    uint v2973 = 0u;
    uint v2974 = 0u;
    uint v2975 = 0u;
    uint v2976 = 0u;
    float v2977 = 0.0f;
    float v2978 = 0.0f;
    float v2979 = 0.0f;
    float v2980 = 0.0f;
    float v2981 = 0.0f;
    uint v3010 = 0u;
    uint v3011 = 0u;
    uint v3012 = 0u;
    uint v3013 = 0u;
    float v3014 = 0.0f;
    float v3015 = 0.0f;
    float v3016 = 0.0f;
    uint v3147 = 0u;
    float v3148 = 0.0f;
    uint v3161 = 0u;
    float v3162 = 0.0f;
    uint v3194 = 0u;
    uint v3195 = 0u;
    float v3196 = 0.0f;
    float v3197 = 0.0f;
    float v3198 = 0.0f;
    uint v3299 = 0u;
    uint v3300 = 0u;
    uint v3303 = 0u;
    uint v3304 = 0u;
    uint v3405 = 0u;
    uint v3406 = 0u;
    uint v3407 = 0u;
    uint v3408 = 0u;
    uint v3409 = 0u;
    uint v3410 = 0u;
    uint v3411 = 0u;
    uint v3412 = 0u;
    uint v3413 = 0u;
    uint v3414 = 0u;
    uint v3415 = 0u;
    uint v3416 = 0u;
    uint v3417 = 0u;
    uint v3418 = 0u;
    uint v3419 = 0u;
    uint v3451 = 0u;
    uint v3452 = 0u;
    uint v3453 = 0u;
    uint v3454 = 0u;
    uint v3455 = 0u;
    float v3456 = 0.0f;
    float v3457 = 0.0f;
    float v3458 = 0.0f;
    float v3459 = 0.0f;
    float v3508 = 0.0f;
    float v3509 = 0.0f;
    float v3510 = 0.0f;
    float v3520 = 0.0f;
    float v3521 = 0.0f;
    float v3522 = 0.0f;
    float v3523 = 0.0f;
    float v3524 = 0.0f;
    float v3525 = 0.0f;
    float v3526 = 0.0f;
    float v3568 = 0.0f;
    float v3569 = 0.0f;
    float v3570 = 0.0f;
    float v3593 = 0.0f;
    float v3594 = 0.0f;
    float v3595 = 0.0f;
    float v3596 = 0.0f;
    float v3636 = 0.0f;
    float v3637 = 0.0f;
    float v3638 = 0.0f;
    float v3656 = 0.0f;
    float v3657 = 0.0f;
    float v3658 = 0.0f;
    float v3659 = 0.0f;
    float v3709 = 0.0f;
    float v3710 = 0.0f;
    float v3711 = 0.0f;
    uint v3737 = 0u;
    uint v3738 = 0u;
    uint v3739 = 0u;
    uint v3740 = 0u;
    uint v3741 = 0u;
    float v3742 = 0.0f;
    float v3743 = 0.0f;
    float v3744 = 0.0f;
    uint v3779 = 0u;
    uint v3780 = 0u;
    uint v3781 = 0u;
    uint v3782 = 0u;
    uint v3783 = 0u;
    uint v3785 = 0u;
    uint v3786 = 0u;
    uint v3787 = 0u;
    uint v3788 = 0u;
    uint v3789 = 0u;
    uint v3891 = 0u;
    uint v3892 = 0u;
    uint v3893 = 0u;
    uint v3894 = 0u;
    uint v3895 = 0u;
    uint v3896 = 0u;
    uint v3897 = 0u;
    uint v3898 = 0u;
    uint v3899 = 0u;
    uint v3900 = 0u;
    uint v3901 = 0u;
    uint v3902 = 0u;
    uint v3903 = 0u;
    uint v3904 = 0u;
    uint v3905 = 0u;
    uint v3937 = 0u;
    uint v3938 = 0u;
    uint v3939 = 0u;
    uint v3940 = 0u;
    float v3941 = 0.0f;
    float v3942 = 0.0f;
    float v3943 = 0.0f;
    float v3944 = 0.0f;
    float v3993 = 0.0f;
    float v3994 = 0.0f;
    float v3995 = 0.0f;
    float v4005 = 0.0f;
    float v4006 = 0.0f;
    float v4007 = 0.0f;
    float v4008 = 0.0f;
    float v4009 = 0.0f;
    float v4010 = 0.0f;
    float v4011 = 0.0f;
    float v4053 = 0.0f;
    float v4054 = 0.0f;
    float v4055 = 0.0f;
    float v4078 = 0.0f;
    float v4079 = 0.0f;
    float v4080 = 0.0f;
    float v4081 = 0.0f;
    float v4121 = 0.0f;
    float v4122 = 0.0f;
    float v4123 = 0.0f;
    float v4141 = 0.0f;
    float v4142 = 0.0f;
    float v4143 = 0.0f;
    float v4144 = 0.0f;
    float v4194 = 0.0f;
    float v4195 = 0.0f;
    float v4196 = 0.0f;
    uint v4222 = 0u;
    uint v4223 = 0u;
    uint v4224 = 0u;
    uint v4225 = 0u;
    float v4226 = 0.0f;
    float v4227 = 0.0f;
    float v4228 = 0.0f;
    uint v4261 = 0u;
    uint v4262 = 0u;
    uint v4263 = 0u;
    uint v4264 = 0u;
    uint v4265 = 0u;
    uint v4266 = 0u;
    uint v4267 = 0u;
    float v4268 = 0.0f;
    float v4269 = 0.0f;
    float v4270 = 0.0f;
    float v4271 = 0.0f;
    float v4272 = 0.0f;
    float v4273 = 0.0f;
    uint v4274 = 0u;
    float v4275 = 0.0f;
    float v4276 = 0.0f;
    uint v4438 = 0u;
    uint v4439 = 0u;
    uint v4440 = 0u;
    uint v4441 = 0u;
    uint v4442 = 0u;
    uint v4443 = 0u;
    uint v4444 = 0u;
    float v4445 = 0.0f;
    float v4446 = 0.0f;
    float v4447 = 0.0f;
    float v4448 = 0.0f;
    uint v4475 = 0u;
    uint v4476 = 0u;
    uint v4477 = 0u;
    uint v4478 = 0u;
    uint v4479 = 0u;
    uint v4480 = 0u;
    uint v4481 = 0u;
    float v4482 = 0.0f;
    float v4614 = 0.0f;
    float v4615 = 0.0f;
    float v4616 = 0.0f;
    float v4747 = 0.0f;
    float v4748 = 0.0f;
    float v4749 = 0.0f;
    uint v4902 = 0u;
    uint v4903 = 0u;
    uint v4904 = 0u;
    uint v4905 = 0u;
    float v4906 = 0.0f;
    float v4907 = 0.0f;
    float v4908 = 0.0f;
    uint v4946 = 0u;
    uint v4947 = 0u;
    uint v4948 = 0u;
    uint v4949 = 0u;
    uint v4950 = 0u;
    uint v4951 = 0u;
    uint v4952 = 0u;
    float v4953 = 0.0f;
    float v4954 = 0.0f;
    float v4955 = 0.0f;
    uint v4997 = 0u;
    uint v4998 = 0u;
    uint v4999 = 0u;
    uint v5000 = 0u;
    uint v5001 = 0u;
    uint v5002 = 0u;
    uint v5003 = 0u;
    float v5004 = 0.0f;
    float v5005 = 0.0f;
    uint v5058 = 0u;
    uint v5059 = 0u;
    uint v5060 = 0u;
    uint v5061 = 0u;
    uint v5062 = 0u;
    uint v5063 = 0u;
    uint v5064 = 0u;
    uint v5065 = 0u;
    float v5066 = 0.0f;
    uint v5090 = 0u;
    uint v5091 = 0u;
    uint v5092 = 0u;
    uint v5093 = 0u;
    uint v5094 = 0u;
    uint v5095 = 0u;
    uint v5096 = 0u;
    uint v5097 = 0u;
    uint v5098 = 0u;
    uint v5099 = 0u;
    uint v5100 = 0u;
    uint v5101 = 0u;
    uint v5102 = 0u;
    uint v5103 = 0u;
    uint v5104 = 0u;
    uint v5105 = 0u;
    float v5106 = 0.0f;
    float v5107 = 0.0f;
    float v5108 = 0.0f;
    float v5109 = 0.0f;
    float v5110 = 0.0f;
    float v5111 = 0.0f;
    uint v5112 = 0u;
    float v5113 = 0.0f;
    float v5114 = 0.0f;
    uint v5121 = 0u;
    uint v5122 = 0u;
    uint v5123 = 0u;
    uint v5124 = 0u;
    uint v5125 = 0u;
    uint v5126 = 0u;
    uint v5127 = 0u;
    uint v5128 = 0u;
    uint v5129 = 0u;
    uint v5130 = 0u;
    uint v5131 = 0u;
    uint v5132 = 0u;
    uint v5133 = 0u;
    uint v5134 = 0u;
    uint v5135 = 0u;
    uint v5136 = 0u;
    uint v5137 = 0u;
    float v5138 = 0.0f;
    float v5139 = 0.0f;
    float v5140 = 0.0f;
    float v5141 = 0.0f;
    float v5142 = 0.0f;
    float v5143 = 0.0f;
    uint v5144 = 0u;
    float v5145 = 0.0f;
    float v5146 = 0.0f;
    uint v5179 = 0u;
    uint v5180 = 0u;
    uint v5181 = 0u;
    uint v5182 = 0u;
    uint v5183 = 0u;
    uint v5185 = 0u;
    uint v5186 = 0u;
    uint v5187 = 0u;
    uint v5188 = 0u;
    uint v5189 = 0u;
    uint v5190 = 0u;
    uint v5191 = 0u;
    uint v5192 = 0u;
    uint v5193 = 0u;
    uint v5194 = 0u;
    uint v5195 = 0u;
    uint v5196 = 0u;
    uint v5197 = 0u;
    uint v5198 = 0u;
    uint v5199 = 0u;
    uint v5200 = 0u;
    uint v5201 = 0u;
    uint v5202 = 0u;
    float v5203 = 0.0f;
    float v5204 = 0.0f;
    float v5205 = 0.0f;
    float v5206 = 0.0f;
    float v5207 = 0.0f;
    float v5208 = 0.0f;
    uint v5209 = 0u;
    float v5210 = 0.0f;
    float v5211 = 0.0f;
    uint v5325 = 0u;
    uint v5326 = 0u;
    uint v5327 = 0u;
    uint v5328 = 0u;
    uint v5329 = 0u;
    uint v5330 = 0u;
    uint v5331 = 0u;
    uint v5332 = 0u;
    uint v5333 = 0u;
    uint v5334 = 0u;
    uint v5335 = 0u;
    uint v5336 = 0u;
    uint v5337 = 0u;
    uint v5338 = 0u;
    uint v5339 = 0u;
    uint v5340 = 0u;
    uint v5341 = 0u;
    uint v5342 = 0u;
    float v5374 = 0.0f;
    float v5375 = 0.0f;
    float v5376 = 0.0f;
    float v5377 = 0.0f;
    float v5426 = 0.0f;
    float v5427 = 0.0f;
    float v5428 = 0.0f;
    float v5438 = 0.0f;
    float v5439 = 0.0f;
    float v5440 = 0.0f;
    float v5441 = 0.0f;
    float v5442 = 0.0f;
    float v5443 = 0.0f;
    float v5444 = 0.0f;
    float v5486 = 0.0f;
    float v5487 = 0.0f;
    float v5488 = 0.0f;
    float v5511 = 0.0f;
    float v5512 = 0.0f;
    float v5513 = 0.0f;
    float v5514 = 0.0f;
    float v5554 = 0.0f;
    float v5555 = 0.0f;
    float v5556 = 0.0f;
    float v5574 = 0.0f;
    float v5575 = 0.0f;
    float v5576 = 0.0f;
    float v5577 = 0.0f;
    float v5627 = 0.0f;
    float v5628 = 0.0f;
    float v5629 = 0.0f;
    float v5655 = 0.0f;
    float v5656 = 0.0f;
    float v5657 = 0.0f;
    float v5658 = 0.0f;
    float v5684 = 0.0f;
    float v5685 = 0.0f;
    float v5704 = 0.0f;
    float v5705 = 0.0f;
    float v5706 = 0.0f;
    float v5713 = 0.0f;
    float v5714 = 0.0f;
    float v5715 = 0.0f;
    uint v5716 = 0u;
    float v5717 = 0.0f;
    float v5718 = 0.0f;
    float v5745 = 0.0f;
    float v5746 = 0.0f;
    float v5747 = 0.0f;
    float v5756 = 0.0f;
    float v5757 = 0.0f;
    float v5758 = 0.0f;
    float v5783 = 0.0f;
    float v5784 = 0.0f;
    float v6201 = 0.0f;
    float v6202 = 0.0f;
    uint v6203 = 0u;
    float v6211 = 0.0f;
    float v6212 = 0.0f;
    float v6217 = 0.0f;
    float v6218 = 0.0f;
    float v6219 = 0.0f;
    float v6220 = 0.0f;
    float v6221 = 0.0f;
    float v6222 = 0.0f;
    float v6223 = 0.0f;
    float v6224 = 0.0f;
    float v6225 = 0.0f;
    float v6226 = 0.0f;
    uint v6227 = 0u;
    float v6228 = 0.0f;
    float v6229 = 0.0f;
    float v6293 = 0.0f;
    float v6306 = 0.0f;
    float v6325 = 0.0f;
    float v6330 = 0.0f;
    uint v6360 = 0u;
    uint v6361 = 0u;
    uint v6362 = 0u;
    float v6363 = 0.0f;
    float v6364 = 0.0f;
    float v6365 = 0.0f;
    float v6366 = 0.0f;
    float v6367 = 0.0f;
    float v6368 = 0.0f;
    uint v6369 = 0u;
    float v6370 = 0.0f;
    float v6371 = 0.0f;
    float v6500 = 0.0f;
    float v6513 = 0.0f;
    float v6526 = 0.0f;
    float v6559 = 0.0f;
    float v6560 = 0.0f;
    float v6600 = 0.0f;
    float v6624 = 0.0f;
    float v6625 = 0.0f;
    float v6626 = 0.0f;
    float v6627 = 0.0f;
    float v6628 = 0.0f;
    float v6629 = 0.0f;
    uint v6630 = 0u;
    float v6631 = 0.0f;
    float v6632 = 0.0f;
    uint v6716 = 0u;
    uint v6717 = 0u;
    uint v6718 = 0u;
    uint v6719 = 0u;
    uint v6720 = 0u;
    uint v6721 = 0u;
    float v6722 = 0.0f;
    float v6723 = 0.0f;
    uint v6766 = 0u;
    uint v6767 = 0u;
    uint v6768 = 0u;
    uint v6769 = 0u;
    float v6770 = 0.0f;
    float v6771 = 0.0f;
    float v6772 = 0.0f;
    uint v6873 = 0u;
    uint v6874 = 0u;
    uint v6877 = 0u;
    uint v6878 = 0u;
    uint v6978 = 0u;
    uint v6979 = 0u;
    uint v6980 = 0u;
    float v6981 = 0.0f;
    uint v6982 = 0u;
    uint v6983 = 0u;
    uint v6984 = 0u;
    uint v6985 = 0u;
    uint v6986 = 0u;
    uint v6987 = 0u;
    uint v6988 = 0u;
    uint v6989 = 0u;
    uint v6990 = 0u;
    uint v6991 = 0u;
    uint v6992 = 0u;
    uint v7024 = 0u;
    uint v7025 = 0u;
    uint v7026 = 0u;
    uint v7027 = 0u;
    uint v7028 = 0u;
    float v7029 = 0.0f;
    float v7030 = 0.0f;
    float v7031 = 0.0f;
    float v7032 = 0.0f;
    float v7081 = 0.0f;
    float v7082 = 0.0f;
    float v7083 = 0.0f;
    float v7093 = 0.0f;
    float v7094 = 0.0f;
    float v7095 = 0.0f;
    float v7096 = 0.0f;
    float v7097 = 0.0f;
    float v7098 = 0.0f;
    float v7099 = 0.0f;
    float v7141 = 0.0f;
    float v7142 = 0.0f;
    float v7143 = 0.0f;
    float v7166 = 0.0f;
    float v7167 = 0.0f;
    float v7168 = 0.0f;
    float v7169 = 0.0f;
    float v7209 = 0.0f;
    float v7210 = 0.0f;
    float v7211 = 0.0f;
    float v7229 = 0.0f;
    float v7230 = 0.0f;
    float v7231 = 0.0f;
    float v7232 = 0.0f;
    float v7280 = 0.0f;
    float v7281 = 0.0f;
    float v7282 = 0.0f;
    uint v7308 = 0u;
    uint v7309 = 0u;
    uint v7310 = 0u;
    uint v7311 = 0u;
    uint v7312 = 0u;
    float v7313 = 0.0f;
    float v7314 = 0.0f;
    float v7315 = 0.0f;
    uint v7350 = 0u;
    uint v7351 = 0u;
    uint v7352 = 0u;
    float v7353 = 0.0f;
    uint v7354 = 0u;
    uint v7356 = 0u;
    uint v7357 = 0u;
    uint v7358 = 0u;
    uint v7359 = 0u;
    float v7360 = 0.0f;
    uint v7461 = 0u;
    uint v7462 = 0u;
    uint v7463 = 0u;
    float v7464 = 0.0f;
    uint v7465 = 0u;
    uint v7466 = 0u;
    uint v7467 = 0u;
    uint v7468 = 0u;
    uint v7469 = 0u;
    uint v7470 = 0u;
    uint v7471 = 0u;
    uint v7472 = 0u;
    uint v7473 = 0u;
    uint v7474 = 0u;
    uint v7475 = 0u;
    uint v7507 = 0u;
    uint v7508 = 0u;
    uint v7509 = 0u;
    uint v7510 = 0u;
    float v7511 = 0.0f;
    float v7512 = 0.0f;
    float v7513 = 0.0f;
    float v7514 = 0.0f;
    float v7563 = 0.0f;
    float v7564 = 0.0f;
    float v7565 = 0.0f;
    float v7575 = 0.0f;
    float v7576 = 0.0f;
    float v7577 = 0.0f;
    float v7578 = 0.0f;
    float v7579 = 0.0f;
    float v7580 = 0.0f;
    float v7581 = 0.0f;
    float v7623 = 0.0f;
    float v7624 = 0.0f;
    float v7625 = 0.0f;
    float v7648 = 0.0f;
    float v7649 = 0.0f;
    float v7650 = 0.0f;
    float v7651 = 0.0f;
    float v7691 = 0.0f;
    float v7692 = 0.0f;
    float v7693 = 0.0f;
    float v7711 = 0.0f;
    float v7712 = 0.0f;
    float v7713 = 0.0f;
    float v7714 = 0.0f;
    float v7762 = 0.0f;
    float v7763 = 0.0f;
    float v7764 = 0.0f;
    uint v7790 = 0u;
    uint v7791 = 0u;
    uint v7792 = 0u;
    uint v7793 = 0u;
    float v7794 = 0.0f;
    float v7795 = 0.0f;
    float v7796 = 0.0f;
    uint v7831 = 0u;
    uint v7832 = 0u;
    uint v7833 = 0u;
    uint v7834 = 0u;
    float v7835 = 0.0f;
    uint v7836 = 0u;
    uint v7838 = 0u;
    uint v7839 = 0u;
    uint v7840 = 0u;
    uint v7841 = 0u;
    float v7842 = 0.0f;
    uint v7843 = 0u;
    uint v7956 = 0u;
    uint v7957 = 0u;
    uint v7958 = 0u;
    uint v7959 = 0u;
    uint v7960 = 0u;
    float v7961 = 0.0f;
    uint v7962 = 0u;
    uint v7963 = 0u;
    uint v7964 = 0u;
    uint v7965 = 0u;
    uint v7966 = 0u;
    uint v7967 = 0u;
    uint v7968 = 0u;
    uint v7969 = 0u;
    uint v7970 = 0u;
    uint v7971 = 0u;
    uint v7972 = 0u;
    uint v7973 = 0u;
    float v8005 = 0.0f;
    float v8006 = 0.0f;
    float v8007 = 0.0f;
    float v8008 = 0.0f;
    float v8057 = 0.0f;
    float v8058 = 0.0f;
    float v8059 = 0.0f;
    float v8069 = 0.0f;
    float v8070 = 0.0f;
    float v8071 = 0.0f;
    float v8072 = 0.0f;
    float v8073 = 0.0f;
    float v8074 = 0.0f;
    float v8075 = 0.0f;
    float v8117 = 0.0f;
    float v8118 = 0.0f;
    float v8119 = 0.0f;
    float v8142 = 0.0f;
    float v8143 = 0.0f;
    float v8144 = 0.0f;
    float v8145 = 0.0f;
    float v8185 = 0.0f;
    float v8186 = 0.0f;
    float v8187 = 0.0f;
    float v8205 = 0.0f;
    float v8206 = 0.0f;
    float v8207 = 0.0f;
    float v8208 = 0.0f;
    float v8256 = 0.0f;
    float v8257 = 0.0f;
    float v8258 = 0.0f;
    float v8284 = 0.0f;
    float v8285 = 0.0f;
    float v8286 = 0.0f;
    float v8287 = 0.0f;
    float v8313 = 0.0f;
    float v8314 = 0.0f;
    float v8333 = 0.0f;
    float v8334 = 0.0f;
    float v8335 = 0.0f;
    float v8342 = 0.0f;
    float v8343 = 0.0f;
    float v8344 = 0.0f;
    uint v8345 = 0u;
    float v8346 = 0.0f;
    float v8347 = 0.0f;
    float v8374 = 0.0f;
    float v8375 = 0.0f;
    float v8376 = 0.0f;
    float v8384 = 0.0f;
    float v8385 = 0.0f;
    float v8386 = 0.0f;
    float v8411 = 0.0f;
    float v8412 = 0.0f;
    float v8829 = 0.0f;
    float v8830 = 0.0f;
    uint v8831 = 0u;
    float v8839 = 0.0f;
    float v8840 = 0.0f;
    float v8845 = 0.0f;
    float v8846 = 0.0f;
    float v8847 = 0.0f;
    float v8848 = 0.0f;
    float v8849 = 0.0f;
    float v8850 = 0.0f;
    float v8851 = 0.0f;
    float v8852 = 0.0f;
    float v8853 = 0.0f;
    float v8854 = 0.0f;
    uint v8855 = 0u;
    float v8856 = 0.0f;
    float v8857 = 0.0f;
    float v8865 = 0.0f;
    float v8866 = 0.0f;
    float v8867 = 0.0f;
    float v8868 = 0.0f;
    float v8869 = 0.0f;
    float v8870 = 0.0f;
    float v8871 = 0.0f;
    float v8872 = 0.0f;
    float v8873 = 0.0f;
    float v8874 = 0.0f;
    uint v8875 = 0u;
    float v8947 = 0.0f;
    float v8948 = 0.0f;
    float v8949 = 0.0f;
    float v8950 = 0.0f;
    float v8951 = 0.0f;
    float v8952 = 0.0f;
    float v8953 = 0.0f;
    float v8954 = 0.0f;
    float v8955 = 0.0f;
    float v8956 = 0.0f;
    float v8957 = 0.0f;
    float v8958 = 0.0f;
    float v8959 = 0.0f;
    float v9064 = 0.0f;
    float v9065 = 0.0f;
    float v9066 = 0.0f;
    float v9067 = 0.0f;
    float v9068 = 0.0f;
    float v9069 = 0.0f;
    float v9070 = 0.0f;
    float v9071 = 0.0f;
    float v9072 = 0.0f;
    float v9073 = 0.0f;
    float v9074 = 0.0f;
    float v9155 = 0.0f;
    float v9277 = 0.0f;
    float v9278 = 0.0f;
    float v9279 = 0.0f;
    float v9282 = 0.0f;
    float v9283 = 0.0f;
    float v9284 = 0.0f;
    float v9285 = 0.0f;
    float v9286 = 0.0f;
    float v9287 = 0.0f;
    float v9288 = 0.0f;
    float v9289 = 0.0f;
    float v9290 = 0.0f;
    float v9291 = 0.0f;
    float v9292 = 0.0f;
    float v9295 = 0.0f;
    float v9296 = 0.0f;
    float v9297 = 0.0f;
    float v9298 = 0.0f;
    float v9299 = 0.0f;
    float v9300 = 0.0f;
    float v9301 = 0.0f;
    float v9302 = 0.0f;
    float v9303 = 0.0f;
    float v9304 = 0.0f;
    float v9305 = 0.0f;
    float v9306 = 0.0f;
    uint v9353 = 0u;
    uint v9354 = 0u;
    uint v9355 = 0u;
    uint v9368 = 0u;
    uint v9410 = 0u;
    uint v9411 = 0u;
    uint v9412 = 0u;
    uint v9424 = 0u;
    uint v9458 = 0u;
    uint v9459 = 0u;
    uint v9460 = 0u;
    uint v9472 = 0u;
    uint v9503 = 0u;
    uint v9504 = 0u;
    uint v9505 = 0u;
    uint v9517 = 0u;
    float v9543 = 0.0f;
    float v9544 = 0.0f;
    float v9545 = 0.0f;
    float v9546 = 0.0f;
    float v9716 = 0.0f;
    float v9729 = 0.0f;
    float v9740 = 0.0f;
    float v9807 = 0.0f;
    float v9808 = 0.0f;
    float v9809 = 0.0f;
    uint v9810 = 0u;
    uint v9811 = 0u;
    uint v9812 = 0u;
    float v9963 = 0.0f;
    float v9964 = 0.0f;
    uint v10239 = 0u;
    float v10249 = 0.0f;
    float v10250 = 0.0f;
    float v10421 = 0.0f;
    float v10422 = 0.0f;
    float v10423 = 0.0f;
    float v10424 = 0.0f;
    float v10425 = 0.0f;
    float v10426 = 0.0f;
    float v10427 = 0.0f;
    float v10428 = 0.0f;
    float v10429 = 0.0f;
    float v10430 = 0.0f;
    float v10431 = 0.0f;
    float v10432 = 0.0f;
    float v10433 = 0.0f;
    float v10434 = 0.0f;
    float v10435 = 0.0f;
    float v10436 = 0.0f;
    float v10437 = 0.0f;
    float v10438 = 0.0f;
    float v10439 = 0.0f;
    float v10440 = 0.0f;
    float v10441 = 0.0f;
    float v10442 = 0.0f;

    uint v10 = ud[3u + zeroRow].z;
    uint4 rl_1 = T5.Load4(raw_addr(v10, b5));
    float v28 = asfloat(rl_1.x);
    uint v29 = asuint(v28);
    uint rl_4 = T14.Load(raw_addr(20u, b14));
    float v49 = asfloat(rl_4);
    uint v50 = asuint(v49);
    float v54 = asfloat(rl_1.y);
    uint v55 = asuint(v54);
    float v59 = asfloat(rl_1.z);
    uint v60 = asuint(v59);
    float v64 = asfloat(rl_1.w);
    uint v65 = asuint(v64);
    uint4 rl_2 = T5.Load4(raw_addr(v10 + 16u, b5));
    float v69 = asfloat(rl_2.x);
    uint v70 = asuint(v69);
    float v74 = asfloat(rl_2.y);
    uint v75 = asuint(v74);
    float v80 = asfloat(rl_2.z);
    uint v81 = asuint(v80);
    float v85 = asfloat(rl_2.w);
    uint v86 = asuint(v85);
    uint v90 = cb128[8u].x;
    uint v91 = cb128[8u].y;
    uint4 rl_3 = T5.Load4(raw_addr(v10 + 32u, b5));
    float v97 = asfloat(rl_3.x);
    uint v98 = asuint(v97);
    float v102 = asfloat(rl_3.y);
    uint v103 = asuint(v102);
    float v108 = asfloat(rl_3.z);
    uint v109 = asuint(v108);
    uint v111 = (v50 * 48u);
    uint v113 = (v111 | 4u);
    uint rl_5 = T8.Load(raw_addr(v111 + 28u, b8));
    float v122 = asfloat(rl_5);
    uint v123 = asuint(v122);
    float v127 = asfloat(rl_3.w);
    uint v128 = asuint(v127);
    uint rl_6 = T8.Load(raw_addr(v113, b8));
    float v132 = asfloat(rl_6);
    uint v133 = asuint(v132);
    uint v135 = cb128[4u].w;
    uint v137 = cb128[6u].x;
    uint v138 = cb128[6u].z;
    float v139 = asfloat(v90);
    bool v140 = (v139 < 0.0f);
    bool v141 = (v139 > 0.0f);
    bool v142 = or(v140, v141);
    float v143 = asfloat(v91);
    bool v144 = (v143 < 0.0f);
    bool v145 = (v143 > 0.0f);
    bool v146 = or(v144, v145);
    uint v147 = (v123 >> 16u);
    bool v148 = and(v146, v142);
    float v194 = inp.tc18.z;
    float v195 = inp.tc18.w;
    float v196 = inp.tc11.x;
    float v197 = inp.tc11.y;
    float v198 = inp.tc2.x;
    float v199 = inp.tc2.y;
    float v200 = inp.tc2.z;
    float v201 = inp.tc2.w;
    float v202 = inp.tc0.x;
    float v203 = inp.tc0.y;
    if (v148)
    {
        {
            uint _p0 = v91;
            uint _p1 = v90;
            v226 = _p0;
            v227 = _p1;
        }
    }
    else
    {
        uint v205 = (v147 * 416u);
        uint2 rl_7 = T2.Load2(raw_addr(v205 + 332u, b2));
        float v211 = asfloat(rl_7.x);
        float v212 = asfloat(rl_7.y);
        uint v214 = cb128[10u].z;
        uint v215 = cb128[10u].w;
        float v216 = asfloat(v215);
        float v217 = mad(v211, v216, -1.0f);
        float v218 = asfloat(v214);
        float v219 = mad(v211, v218, -1.0f);
        float v220 = mad(v217, v212, 1.0f);
        uint v221 = asuint(v220);
        float v222 = mad(v219, v212, 1.0f);
        uint v223 = asuint(v222);
        {
            uint _p0 = v221;
            uint _p1 = v223;
            v226 = _p0;
            v227 = _p1;
        }
    }
    uint v228 = (v133 & 65535u);
    float v229 = inp.tc1.y;
    float v230 = (v229 * v229);
    float v231 = inp.tc5.y;
    float v232 = (v231 * v231);
    uint v233 = (v98 & 134217727u);
    uint v234 = min(v233, 606782u);
    Texture2D<float4> _th_237 = ResourceDescriptorHeap[v234]; float4 tx_237 = _th_237.Sample(smp75, float2(v202, v203));
    float v238 = tx_237.x;
    float v239 = tx_237.y;
    uint v240 = (v29 & 134217727u);
    uint v241 = min(v240, 606782u);
    Texture2D<float4> _th_244 = ResourceDescriptorHeap[v241]; uint dw_244, dh_244, dl_244; _th_244.GetDimensions(0u, dw_244, dh_244, dl_244);
    uint v245 = dw_244;
    uint v246 = dh_244;
    uint v247 = dl_244;
    uint v248 = (v245 - 1u);
    uint v249 = (v246 - 1u);
    uint v250 = (v247 - 1u);
    uint v251 = (v248 << 30u);
    uint v252 = (v248 >> 2u) & 16383u;
    uint v253 = (v249 << 14u);
    uint v254 = (v252 | v253);
    uint v255 = (v250 << 16u);
    uint v256 = (2415923116u | v255);
    uint v257 = (v75 & 134217727u);
    uint v258 = min(v257, 606782u);
    Texture2D<float4> _th_263 = ResourceDescriptorHeap[v258]; float4 tx_263 = _th_263.Sample(s0, float2(v202, v203));
    float v264 = tx_263.x;
    float v265 = tx_263.y;
    float v266 = tx_263.z;
    float v267 = inp.tc5.x;
    float v268 = mad(v267, v267, v232);
    float v269 = inp.tc1.x;
    float v270 = mad(v269, v269, v230);
    float v271 = inp.tc5.z;
    float v272 = mad(v271, v271, v268);
    float v273 = inp.tc1.z;
    float v274 = mad(v273, v273, v270);
    float v275 = rsqrt(v272);
    uint v276 = (v103 & 134217727u);
    uint v277 = min(v276, 606782u);
    Texture2D<float4> _th_282 = ResourceDescriptorHeap[v277]; float4 tx_282 = _th_282.GatherGreen(s1, float2(v202, v203));
    float v283 = tx_282.x;
    float v284 = tx_282.y;
    float v285 = tx_282.z;
    float v286 = tx_282.w;
    Texture2D<float4> _th_287 = ResourceDescriptorHeap[v277]; float4 tx_287 = _th_287.Sample(s0, float2(v202, v203));
    float v288 = tx_287.x;
    Texture2D<float4> _th_289 = ResourceDescriptorHeap[v241]; float4 tx_289 = _th_289.Sample(s0, float2(v202, v203));
    float v290 = tx_289.x;
    float v291 = tx_289.y;
    float v292 = tx_289.z;
    uint v293 = (v86 & 134217727u);
    uint v294 = min(v293, 606782u);
    Texture2D<float4> _th_297 = ResourceDescriptorHeap[v294]; float4 tx_297 = _th_297.Sample(smp82, float2(v202, v203));
    float v298 = tx_297.x;
    float v299 = tx_297.y;
    float v300 = tx_297.z;
    float v301 = max(v274, asfloat(0x00800000u));
    float v302 = rsqrt(v301);
    float v303 = asfloat(v135);
    bool v304 = (v303 < 1.0f);
    bool v305 = (v303 > 1.0f);
    bool v306 = or(v304, v305);
    float v307 = (v275 * v231);
    bool v308 = (v231 == 0.0f);
    float v309 = select(v308, 0.0f, v307);
    float v310 = (v275 * v267);
    bool v311 = (v267 == 0.0f);
    float v312 = select(v311, 0.0f, v310);
    float v313 = (v275 * v271);
    bool v314 = (v271 == 0.0f);
    float v315 = select(v314, 0.0f, v313);
    uint v316 = (v128 << 5u);
    float v317 = (v302 * v229);
    float v318 = (v302 * v269);
    float v319 = (v302 * v273);
    float v320 = (v309 * v317);
    float v321 = mad(v312, v318, v320);
    uint v323 = cb128[1u].x;
    uint v324 = cb128[1u].y;
    uint v326 = cb128[0u].z;
    float v327 = mad(v315, v319, v321);
    uint v329 = cb129[0u].z;
    uint v330 = cb129[0u].w;
    float v331 = (v327 * v317);
    float v332 = (v327 * v318);
    float v333 = (v327 * v319);
    float v334 = (-v331);
    float v335 = mad(v275, v231, v334);
    float v336 = (-v332);
    float v337 = mad(v275, v267, v336);
    float v338 = (-v333);
    float v339 = mad(v275, v271, v338);
    float v340 = inp.tc6.y;
    float v341 = (v340 * v340);
    float v342 = (v335 * v335);
    float v343 = inp.tc6.x;
    float v344 = mad(v343, v343, v341);
    float v345 = asfloat(v326);
    bool v346 = (v345 > 0.0f);
    float v347 = mad(v337, v337, v342);
    float v348 = inp.tc6.z;
    float v349 = mad(v348, v348, v344);
    float v350 = mad(v339, v339, v347);
    float v351 = max(v349, asfloat(0x00800000u));
    float v352 = rsqrt(v351);
    float v353 = max(v350, asfloat(0x00800000u));
    float v354 = rsqrt(v353);
    float v355 = (v352 * v340);
    float v356 = (v335 * v354);
    float v357 = (v337 * v354);
    float v358 = (v339 * v354);
    float v359 = (v340 * v356);
    float v360 = mad(v343, v357, v359);
    float v361 = mad(v348, v358, v360);
    float v362 = mad(v239, 2.0f, -1.0f);
    float v363 = mad(v238, 2.0f, -1.0f);
    float v364 = (-1.0f + v266);
    float v365 = (-v362);
    float v366 = mad(v365, v362, 1.0f);
    float v367 = (v303 * v362);
    float v368 = (v303 * v363);
    float v369 = mad(v345, v364, 1.0f);
    float v370 = (-v363);
    float v371 = mad(v370, v363, v366);
    float v372 = select(v306, v367, v362);
    float v373 = select(v306, v368, v363);
    float v374 = (v352 * v343);
    float v375 = (v352 * v348);
    float v376 = max(asfloat(0x38d1b717u), v371);
    float v377 = (-v356);
    float v378 = mad(v361, v377, v340);
    float v379 = asfloat(v227);
    float v380 = (v379 * v202);
    float v381 = sqrt(v376);
    float v382 = min(v284, v286);
    float v383 = max(v284, v286);
    float v384 = (v317 * v381);
    float v385 = (v318 * v381);
    float v386 = (v319 * v381);
    float v387 = mad(v355, v372, v384);
    float v388 = mad(v374, v372, v385);
    float v389 = mad(v375, v372, v386);
    float v390 = (v378 * v378);
    float v391 = mad(v309, v373, v387);
    float v392 = (-v357);
    float v393 = mad(v361, v392, v343);
    float v394 = mad(v312, v373, v388);
    float v395 = mad(v315, v373, v389);
    float v396 = (-v358);
    float v397 = mad(v361, v396, v348);
    float v398 = (v391 * v391);
    float v399 = mad(v393, v393, v390);
    uint v400 = (v329 & 255u);
    float v401 = float(v400);
    float v402 = mad(v394, v394, v398);
    float v403 = mad(v397, v397, v399);
    float v404 = (asfloat(0x3b808081u) * v401);
    float v405 = asfloat(v138);
    float v406 = inp.tc0.z;
    float v407 = min(v405, v406);
    float v408 = max(v283, v285);
    float v409 = max(v408, v383);
    float v410 = mad(v395, v395, v402);
    float v411 = max(v403, asfloat(0x00800000u));
    float v412 = rsqrt(v411);
    bool v413 = (0.0f == v404);
    float v414 = asfloat(v226);
    float v415 = (v414 * v203);
    float v416 = asfloat(v137);
    float v417 = (v264 - v416);
    float v418 = saturate(v417);
    float v419 = select(v346, v369, 1.0f);
    float v420 = max(v410, asfloat(0x00800000u));
    float v421 = rsqrt(v420);
    float v422 = (v397 * v412);
    float v423 = (v378 * v412);
    float v424 = (v393 * v412);
    float v425 = min(v283, v285);
    float v426 = min(v425, v382);
    float v427 = (v395 * v421);
    float v428 = (v391 * v421);
    float v429 = (v394 * v421);
    if (v413)
    {
        {
            float _p0 = v298;
            float _p1 = v299;
            float _p2 = v300;
            v483 = _p0;
            v484 = _p1;
            v485 = _p2;
        }
    }
    else
    {
        float v431 = sqrt(v298);
        float v432 = (-0.5f + v292);
        float v433 = (1.0f - v431);
        float v434 = saturate(v433);
        float v435 = (v431 + v431);
        float v436 = round(v431);
        uint v438 = cb130[7u].z;
        float v439 = asfloat(v438);
        float v440 = mad(v439, v432, 0.5f);
        float v441 = (1.0f - v440);
        float v442 = saturate(v441);
        float v443 = (-v435);
        float v444 = mad(v443, v440, -1.0f);
        float v445 = (-v442);
        float v446 = mad(v445, v434, 1.0f);
        float v447 = mad(2.0f, v446, v444);
        float v448 = (v435 * v440);
        float v449 = mad(v447, v436, v448);
        float v450 = (-v298);
        float v451 = mad(v449, v449, v450);
        float v452 = sqrt(v300);
        float v453 = mad(v451, v404, v298);
        float v454 = (v440 + v440);
        float v455 = (1.0f - v452);
        float v456 = saturate(v455);
        float v457 = (-v454);
        float v458 = mad(v457, v452, -1.0f);
        float v459 = (v454 * v452);
        float v460 = mad(v445, v456, 1.0f);
        float v461 = mad(2.0f, v460, v458);
        float v462 = round(v452);
        float v463 = mad(v461, v462, v459);
        float v464 = (-v300);
        float v465 = mad(v463, v463, v464);
        float v466 = mad(v465, v404, v300);
        float v467 = sqrt(v299);
        float v468 = (v467 + v467);
        float v469 = (1.0f - v467);
        float v470 = saturate(v469);
        float v471 = round(v467);
        float v472 = (v468 * v440);
        float v473 = mad(v445, v470, 1.0f);
        float v474 = (-v468);
        float v475 = mad(v474, v440, -1.0f);
        float v476 = mad(2.0f, v473, v475);
        float v477 = mad(v476, v471, v472);
        float v478 = (-v299);
        float v479 = mad(v477, v477, v478);
        float v480 = mad(v479, v404, v299);
        {
            float _p0 = v453;
            float _p1 = v480;
            float _p2 = v466;
            v483 = _p0;
            v484 = _p1;
            v485 = _p2;
        }
    }
    uint v487 = cb128[9u].w;
    bool v488 = (v487 == 0u);
    if (v488)
    {
        {
            float _p0 = v483;
            float _p1 = v484;
            float _p2 = v485;
            v513 = _p0;
            v514 = _p1;
            v515 = _p2;
        }
    }
    else
    {
        uint v490 = (v147 * 416u);
        uint v492 = (v81 & 134217727u);
        uint v493 = min(v492, 606782u);
        Texture2D<float4> _th_496 = ResourceDescriptorHeap[v493]; float4 tx_496 = _th_496.Sample(smp82, float2(v202, v203));
        float v497 = tx_496.x;
        float v498 = tx_496.y;
        float v499 = tx_496.z;
        uint rl_8 = T2.Load(raw_addr(v490 + 392u, b2));
        float v504 = asfloat(rl_8);
        float v505 = (v497 - v483);
        float v506 = (v498 - v484);
        float v507 = (v499 - v485);
        float v508 = mad(v504, v505, v483);
        float v509 = mad(v504, v506, v484);
        float v510 = mad(v504, v507, v485);
        {
            float _p0 = v508;
            float _p1 = v509;
            float _p2 = v510;
            v513 = _p0;
            v514 = _p1;
            v515 = _p2;
        }
    }
    uint v517 = cb129[2u].x;
    uint v518 = cb129[2u].y;
    uint v519 = cb129[2u].z;
    uint v520 = cb129[2u].w;
    bool v521 = (int(v517) < 0);
    if (v521)
    {
        {
            uint _p0 = v316;
            uint _p1 = v251;
            uint _p2 = v254;
            uint _p3 = v256;
            float _p4 = 0.0f;
            float _p5 = v513;
            float _p6 = v514;
            float _p7 = v515;
            float _p8 = v427;
            float _p9 = v429;
            float _p10 = v428;
            float _p11 = 0.0f;
            float _p12 = 0.0f;
            float _p13 = 0.0f;
            float _p14 = 1.0f;
            uint _p15 = 0u;
            v885 = _p0;
            v886 = _p1;
            v887 = _p2;
            v888 = _p3;
            v889 = _p4;
            v890 = _p5;
            v891 = _p6;
            v892 = _p7;
            v893 = _p8;
            v894 = _p9;
            v895 = _p10;
            v896 = _p11;
            v897 = _p12;
            v898 = _p13;
            v899 = _p14;
            v900 = _p15;
        }
    }
    else
    {
        uint v523 = (v329 & 65280u);
        bool v524 = (v523 == 0u);
        if (v524)
        {
            {
                uint _p0 = v316;
                uint _p1 = v251;
                uint _p2 = v254;
                uint _p3 = v256;
                float _p4 = 0.0f;
                float _p5 = 1.0f;
                float _p6 = v384;
                float _p7 = v372;
                float _p8 = v385;
                float _p9 = v386;
                float _p10 = v373;
                float _p11 = 0.0f;
                float _p12 = 0.0f;
                float _p13 = 0.0f;
                float _p14 = 1.0f;
                v851 = _p0;
                v852 = _p1;
                v853 = _p2;
                v854 = _p3;
                v855 = _p4;
                v856 = _p5;
                v857 = _p6;
                v858 = _p7;
                v859 = _p8;
                v860 = _p9;
                v861 = _p10;
                v862 = _p11;
                v863 = _p12;
                v864 = _p13;
                v865 = _p14;
            }
        }
        else
        {
            uint v526 = (v329 >> 25u) & 1u;
            uint v527 = (v329 >> 8u) & 255u;
            uint v528 = (2u - v526);
            uint v529 = (v527 + 4294967295u);
            {
                uint _p0 = 0u;
                uint _p1 = 0u;
                float _p2 = 0.0f;
                float _p3 = 0.0f;
                float _p4 = 0.0f;
                float _p5 = 0.0f;
                float _p6 = 0.0f;
                v531 = _p0;
                v532 = _p1;
                v533 = _p2;
                v534 = _p3;
                v535 = _p4;
                v536 = _p5;
                v537 = _p6;
            }
            while (true) // loop %530
            {
                float v538 = float(int(v532));
                uint v539 = (v518 & 134217727u);
                uint v540 = min(v539, 606782u);
                Texture2DArray<float4> _th_545 = ResourceDescriptorHeap[v540]; float4 tx_545 = _th_545.Sample(s0, float3(v194, v195, v538));
                float v546 = tx_545.x;
                float v547 = tx_545.y;
                float v548 = tx_545.z;
                bool v549 = (0.0f < v546);
                bool v550 = (0.0f < v547);
                bool v551 = (0.0f < v548);
                bool v552 = or(v550, v549);
                bool v553 = or(v551, v552);
                bool v554 = (!v553);
                if (v554)
                {
                    {
                        float _p0 = v533;
                        float _p1 = v534;
                        float _p2 = v535;
                        float _p3 = v536;
                        float _p4 = v537;
                        v724 = _p0;
                        v725 = _p1;
                        v726 = _p2;
                        v727 = _p3;
                        v728 = _p4;
                    }
                }
                else
                {
                    uint v556 = (v519 & 134217727u);
                    uint v557 = min(v556, 606782u);
                    Texture2DArray<float4> _th_562 = ResourceDescriptorHeap[v557]; float4 tx_562 = _th_562.SampleLevel(s1, float3(v194, v195, v538), 0.0f);
                    float v563 = tx_562.x;
                    float v564 = tx_562.y;
                    float v565 = tx_562.z;
                    float v566 = mad(255.0f, v564, -1.0f);
                    float v567 = mad(255.0f, v563, -1.0f);
                    float v568 = mad(255.0f, v565, -1.0f);
                    uint v569 = uint(int(v566));
                    uint v570 = uint(int(v567));
                    uint v571 = uint(int(v568));
                    uint v572 = uint(min(int(v529), int(v569)));
                    uint v573 = uint(min(int(v529), int(v570)));
                    uint v574 = uint(min(int(v529), int(v571)));
                    uint v575 = uint(max(0, int(v572)));
                    uint v576 = uint(max(0, int(v573)));
                    bool v577 = (0 > int(v573));
                    uint v578 = uint(max(0, int(v574)));
                    uint v579 = (v575 >> 1u);
                    uint v580 = (v576 >> 1u);
                    bool v581 = or(v550, v549);
                    bool v582 = or(v551, v581);
                    bool v583 = and(v577, v582);
                    bool v584 = (0 > int(v572));
                    uint v585 = (v578 >> 1u);
                    uint v586 = (v527 + v579);
                    uint v587 = (v527 + v580);
                    float v588 = select(v583, 0.0f, 1.0f);
                    float v589 = (v588 * v546);
                    bool v590 = and(v584, v582);
                    bool v591 = (0 > int(v574));
                    uint v592 = (v586 << 2u);
                    uint rl_9 = T1.Load(raw_addr(v592, b1));
                    float v599 = asfloat(rl_9);
                    uint v600 = asuint(v599);
                    uint v601 = (v587 << 2u);
                    uint rl_10 = T1.Load(raw_addr(v601, b1));
                    float v605 = asfloat(rl_10);
                    uint v606 = asuint(v605);
                    uint v607 = (v527 + v585);
                    float v608 = select(v590, 0.0f, 1.0f);
                    float v609 = (v608 * v547);
                    bool v610 = and(v591, v582);
                    uint v611 = (v576 << 2u);
                    uint rl_11 = T1.Load(raw_addr(v611, b1));
                    float v615 = asfloat(rl_11);
                    uint v616 = asuint(v615);
                    uint v617 = (v607 << 2u);
                    uint rl_12 = T1.Load(raw_addr(v617, b1));
                    float v621 = asfloat(rl_12);
                    uint v622 = asuint(v621);
                    uint v623 = (v576 << 4u);
                    float v624 = select(v610, 0.0f, 1.0f);
                    float v625 = (v624 * v548);
                    uint v626 = (v575 << 2u);
                    uint rl_13 = T1.Load(raw_addr(v626, b1));
                    float v630 = asfloat(rl_13);
                    uint v631 = asuint(v630);
                    uint v632 = (v578 << 2u);
                    uint rl_14 = T1.Load(raw_addr(v632, b1));
                    float v636 = asfloat(rl_14);
                    uint v637 = asuint(v636);
                    uint v638 = (v575 << 4u);
                    uint v639 = (16u & v623);
                    uint v640 = (v578 << 4u);
                    uint v641 = (16u & v638);
                    uint v642 = (16u & v640);
                    uint v643 = (8u | v641);
                    uint v644 = (8u | v639);
                    uint v645 = (v600 >> (v641 & 31u)) & 255u;
                    float v646 = float(v645);
                    uint v647 = (v600 >> (v643 & 31u)) & 255u;
                    float v648 = float(v647);
                    uint v649 = (v606 >> (v639 & 31u)) & 255u;
                    float v650 = float(v649);
                    float v651 = (asfloat(0x3b808081u) * v646);
                    uint v652 = (v606 >> (v644 & 31u)) & 255u;
                    float v653 = float(v652);
                    float v654 = mad(asfloat(0xbb808081u), v609, -0.0f);
                    float v655 = mad(v654, v648, 1.0f);
                    float v656 = (v651 * v609);
                    float v657 = (asfloat(0x3b808081u) * v650);
                    float v658 = (v655 * v609);
                    float v659 = mad(asfloat(0xbb808081u), v589, -0.0f);
                    float v660 = mad(v659, v653, 1.0f);
                    uint v661 = (8u | v642);
                    float v662 = mad(v657, v589, v656);
                    float v663 = (asfloat(0x3b808081u) * v658);
                    float v664 = (v660 * v589);
                    uint v665 = (v631 & 255u);
                    float v666 = float(v665);
                    uint v667 = (v616 & 255u);
                    float v668 = float(v667);
                    float v669 = (asfloat(0x3b808081u) * v664);
                    float v670 = (v663 * v666);
                    uint v671 = (v622 >> (v661 & 31u)) & 255u;
                    float v672 = float(v671);
                    uint v673 = (v631 >> 8u) & 255u;
                    float v674 = float(v673);
                    uint v675 = (v622 >> (v642 & 31u)) & 255u;
                    float v676 = float(v675);
                    float v677 = mad(v669, v668, v670);
                    float v678 = mad(asfloat(0xbb808081u), v625, -0.0f);
                    float v679 = mad(v678, v672, 1.0f);
                    uint v680 = (v631 >> 16u) & 255u;
                    float v681 = float(v680);
                    uint v682 = (v616 >> 8u) & 255u;
                    float v683 = float(v682);
                    float v684 = (v663 * v674);
                    uint v685 = (v631 >> 24u);
                    float v686 = float(v685);
                    float v687 = (v679 * v625);
                    float v688 = (v663 * v681);
                    float v689 = (asfloat(0x3b808081u) * v676);
                    float v690 = mad(v669, v683, v684);
                    uint v691 = (v616 >> 16u) & 255u;
                    float v692 = float(v691);
                    uint v693 = (v616 >> 24u);
                    float v694 = float(v693);
                    float v695 = (asfloat(0x3b808081u) * v687);
                    float v696 = (v663 * v686);
                    uint v697 = (v637 >> 8u) & 255u;
                    float v698 = float(v697);
                    float v699 = mad(v669, v692, v688);
                    float v700 = (v669 * v694);
                    uint v701 = (v637 >> 24u);
                    float v702 = float(v701);
                    uint v703 = (v637 & 255u);
                    float v704 = float(v703);
                    uint v705 = (v637 >> 16u) & 255u;
                    float v706 = float(v705);
                    float v707 = mad(v689, v625, v662);
                    float v708 = mad(v695, v698, v690);
                    float v709 = saturate(v708);
                    float v710 = (v695 * v702);
                    float v711 = mad(v695, v704, v677);
                    float v712 = saturate(v711);
                    float v713 = mad(v695, v706, v699);
                    float v714 = saturate(v713);
                    float v715 = (v707 + v537);
                    float v716 = (v709 + v536);
                    float v717 = max(v700, v696);
                    float v718 = max(v717, v710);
                    float v719 = (v712 + v535);
                    float v720 = (v714 + v534);
                    float v721 = max(v718, v533);
                    {
                        float _p0 = v721;
                        float _p1 = v720;
                        float _p2 = v719;
                        float _p3 = v716;
                        float _p4 = v715;
                        v724 = _p0;
                        v725 = _p1;
                        v726 = _p2;
                        v727 = _p3;
                        v728 = _p4;
                    }
                }
                uint v729 = (v532 + 1u);
                bool v730 = (v729 == v528);
                uint v731 = (v531 + 1u);
                bool v732 = (v731 >= 128u);
                bool v733 = or(v730, v732);
                if (v733)
                {
                    break;
                }
                else
                {
                    {
                        uint _p0 = v731;
                        uint _p1 = v729;
                        float _p2 = v724;
                        float _p3 = v725;
                        float _p4 = v726;
                        float _p5 = v727;
                        float _p6 = v728;
                        v531 = _p0;
                        v532 = _p1;
                        v533 = _p2;
                        v534 = _p3;
                        v535 = _p4;
                        v536 = _p5;
                        v537 = _p6;
                    }
                    continue;
                }
            }
            uint v735 = (v109 & 134217727u);
            uint v736 = min(v735, 606782u);
            Texture2D<float4> _th_739 = ResourceDescriptorHeap[v736]; uint dw_739, dh_739, dl_739; _th_739.GetDimensions(0u, dw_739, dh_739, dl_739);
            uint v740 = dw_739;
            uint v741 = dh_739;
            uint v742 = dl_739;
            uint v743 = (v740 - 1u);
            uint v744 = (v741 - 1u);
            uint v745 = (v742 - 1u);
            uint v746 = (v743 << 30u);
            uint v747 = (v743 >> 2u) & 16383u;
            uint v748 = (v744 << 14u);
            uint v749 = (v747 | v748);
            uint v750 = (v745 << 16u);
            uint v751 = (2415923116u | v750);
            uint v752 = (v128 & 134217727u);
            uint v753 = min(v752, 606782u);
            float v756 = saturate(v728);
            float v757 = (-0.5f + v239);
            uint v759 = cb130[2u].y;
            uint v761 = cb130[7u].w;
            Texture2D<float4> _th_762 = ResourceDescriptorHeap[v736]; float4 tx_762 = _th_762.Sample(smp75, float2(v202, v203));
            float v763 = tx_762.x;
            float v764 = tx_762.y;
            Texture2D<float4> _th_767 = ResourceDescriptorHeap[v753]; float4 tx_767 = _th_767.Sample(s0, float2(v194, v195));
            float v768 = tx_767.x;
            uint v769 = (v520 & 134217727u);
            uint v770 = min(v769, 606782u);
            Texture2DArray<float4> _th_773 = ResourceDescriptorHeap[v770]; float4 tx_773 = _th_773.Sample(s0, float3(v194, v195, 0.0f));
            float v774 = tx_773.x;
            float v775 = tx_773.y;
            Texture2DArray<float4> _th_776 = ResourceDescriptorHeap[v770]; float4 tx_776 = _th_776.Sample(s0, float3(v194, v195, 1.0f));
            float v777 = tx_776.x;
            float v778 = tx_776.y;
            Texture2DArray<float4> _th_779 = ResourceDescriptorHeap[v770]; float4 tx_779 = _th_779.Sample(s0, float3(v194, v195, 2.0f));
            float v780 = tx_779.x;
            float v781 = tx_779.y;
            uint v782 = (v65 & 134217727u);
            uint v783 = min(v782, 606782u);
            Texture2D<float4> _th_786 = ResourceDescriptorHeap[v783]; float4 tx_786 = _th_786.Sample(s0, float2(v194, v195));
            float v787 = tx_786.x;
            float v788 = tx_786.y;
            float v789 = tx_786.z;
            float v790 = (-1.0f + v763);
            float v791 = (-1.0f + v764);
            float v792 = (-v756);
            float v793 = mad(v792, v768, 1.0f);
            float v794 = (v790 + v774);
            float v795 = (v791 + v775);
            float v796 = (v726 * v768);
            float v797 = (v791 + v778);
            float v798 = (v727 * v768);
            float v799 = (v791 + v781);
            float v800 = mad(v795, v796, 0.5f);
            float v801 = mad(v794, v796, 0.5f);
            float v802 = (v790 + v777);
            float v803 = (v790 + v780);
            float v804 = (v725 * v768);
            float v805 = mad(v797, v798, v800);
            float v806 = mad(v802, v798, v801);
            float v807 = mad(v799, v804, v805);
            float v808 = mad(v803, v804, v806);
            float v809 = (-0.5f + v238);
            float v810 = mad(v807, 2.0f, -1.0f);
            float v811 = mad(v793, v757, v807);
            float v812 = mad(v808, 2.0f, -1.0f);
            float v813 = mad(v793, v809, v808);
            float v814 = mad(v788, 2.0f, -1.0f);
            float v815 = mad(v787, 2.0f, -1.0f);
            float v816 = mad(v811, 2.0f, -1.0f);
            float v817 = abs(v810);
            float v818 = abs(v812);
            float v819 = (v817 + v818);
            float v820 = mad(v813, 2.0f, -1.0f);
            float v821 = (v814 * v727);
            float v822 = (-v816);
            float v823 = mad(v822, v816, 1.0f);
            float v824 = log2(v819);
            float v825 = asfloat(v135);
            float v826 = (v825 * v816);
            float v827 = mad(v815, v726, v821);
            float v828 = (v825 * v820);
            float v829 = (-v820);
            float v830 = mad(v829, v820, v823);
            float v831 = select(v306, v826, v816);
            float v832 = select(v306, v828, v820);
            float v833 = max(asfloat(0x38d1b717u), v830);
            float v834 = asfloat(v761);
            float v835 = (v834 * v824);
            bool v836 = (v834 == 0.0f);
            float v837 = select(v836, 0.0f, v835);
            float v838 = sqrt(v833);
            float v839 = mad(v789, 2.0f, -1.0f);
            float v840 = exp2(v837);
            float v841 = saturate(v840);
            float v842 = mad(v839, v725, v827);
            float v843 = (v838 * v319);
            float v844 = (v838 * v317);
            float v845 = (v838 * v318);
            float v846 = asfloat(v759);
            float v847 = (-v846);
            float v848 = mad(v847, v841, 1.0f);
            {
                uint _p0 = 0u;
                uint _p1 = v746;
                uint _p2 = v749;
                uint _p3 = v751;
                float _p4 = v724;
                float _p5 = v848;
                float _p6 = v844;
                float _p7 = v831;
                float _p8 = v845;
                float _p9 = v843;
                float _p10 = v832;
                float _p11 = v842;
                float _p12 = v810;
                float _p13 = v812;
                float _p14 = v793;
                v851 = _p0;
                v852 = _p1;
                v853 = _p2;
                v854 = _p3;
                v855 = _p4;
                v856 = _p5;
                v857 = _p6;
                v858 = _p7;
                v859 = _p8;
                v860 = _p9;
                v861 = _p10;
                v862 = _p11;
                v863 = _p12;
                v864 = _p13;
                v865 = _p14;
            }
        }
        float v866 = mad(v861, v356, v857);
        float v867 = mad(v861, v357, v859);
        float v868 = mad(v861, v358, v860);
        float v869 = (v856 * v513);
        float v870 = (v856 * v514);
        float v871 = mad(v858, v423, v866);
        float v872 = mad(v858, v424, v867);
        float v873 = mad(v858, v422, v868);
        float v874 = (v856 * v515);
        float v875 = (v871 * v871);
        float v876 = mad(v872, v872, v875);
        float v877 = mad(v873, v873, v876);
        float v878 = max(v877, asfloat(0x00800000u));
        float v879 = rsqrt(v878);
        float v880 = (v872 * v879);
        float v881 = (v871 * v879);
        float v882 = (v873 * v879);
        {
            uint _p0 = v851;
            uint _p1 = v852;
            uint _p2 = v853;
            uint _p3 = v854;
            float _p4 = v855;
            float _p5 = v869;
            float _p6 = v870;
            float _p7 = v874;
            float _p8 = v882;
            float _p9 = v880;
            float _p10 = v881;
            float _p11 = v862;
            float _p12 = v863;
            float _p13 = v864;
            float _p14 = v865;
            uint _p15 = v135;
            v885 = _p0;
            v886 = _p1;
            v887 = _p2;
            v888 = _p3;
            v889 = _p4;
            v890 = _p5;
            v891 = _p6;
            v892 = _p7;
            v893 = _p8;
            v894 = _p9;
            v895 = _p10;
            v896 = _p11;
            v897 = _p12;
            v898 = _p13;
            v899 = _p14;
            v900 = _p15;
        }
    }
    float v901 = saturate(v896);
    uint v902 = (v147 * 416u);
    float v903 = (v889 + v889);
    float v905 = log2(v901);
    float v906 = (-v896);
    float v907 = saturate(v906);
    float v908 = (-1.0f + v291);
    float v909 = (asfloat(0x3e8f5c29u) * v905);
    uint rl_15 = T2.Load(raw_addr(v902 + 388u, b2));
    float v914 = asfloat(rl_15);
    float v916 = exp2(v909);
    uint rl_16 = T2.Load(raw_addr(v902 + 412u, b2));
    float v919 = asfloat(rl_16);
    uint v921 = cb133[0u].x;
    uint v923 = cb130[6u].x;
    uint v924 = cb130[6u].y;
    uint v925 = cb130[6u].z;
    uint v926 = cb130[6u].w;
    float v927 = (v916 - v907);
    float v928 = (asfloat(0x3f333333u) * v914);
    float v929 = (asfloat(0x3f19999au) * v919);
    bool v930 = (v921 == 0u);
    float v931 = max(v903, v928);
    float v932 = asfloat(v923);
    float v933 = mad(v932, v908, 1.0f);
    float v934 = mad(asfloat(0x3f4ccccdu), v927, v931);
    float v935 = (v933 * v290);
    float v936 = (v929 * v934);
    float v937 = max(v936, -1.0f);
    float v938 = min(v937, 1.0f);
    float v939 = inp.pos.x;
    float v940 = inp.pos.y;
    if (v930)
    {
        {
            uint _p0 = v885;
            uint _p1 = 0u;
            uint _p2 = v886;
            uint _p3 = v887;
            uint _p4 = v888;
            uint _p5 = 0u;
            uint _p6 = 0u;
            uint _p7 = 0u;
            uint _p8 = 0u;
            float _p9 = 0.0f;
            float _p10 = 0.0f;
            float _p11 = 0.0f;
            float _p12 = 0.0f;
            float _p13 = 0.0f;
            float _p14 = 0.0f;
            float _p15 = 0.0f;
            float _p16 = 0.0f;
            float _p17 = 0.0f;
            float _p18 = 0.0f;
            float _p19 = 0.0f;
            float _p20 = 0.0f;
            float _p21 = 0.0f;
            float _p22 = 0.0f;
            float _p23 = 0.0f;
            float _p24 = 0.0f;
            float _p25 = 0.0f;
            v1530 = _p0;
            v1531 = _p1;
            v1532 = _p2;
            v1533 = _p3;
            v1534 = _p4;
            v1535 = _p5;
            v1536 = _p6;
            v1537 = _p7;
            v1538 = _p8;
            v1539 = _p9;
            v1540 = _p10;
            v1541 = _p11;
            v1542 = _p12;
            v1543 = _p13;
            v1544 = _p14;
            v1545 = _p15;
            v1546 = _p16;
            v1547 = _p17;
            v1548 = _p18;
            v1549 = _p19;
            v1550 = _p20;
            v1551 = _p21;
            v1552 = _p22;
            v1553 = _p23;
            v1554 = _p24;
            v1555 = _p25;
        }
    }
    else
    {
        float v942 = inp.tc11.z;
        float v943 = inp.tc11.w;
        {
            uint _p0 = 0u;
            uint _p1 = 0u;
            uint _p2 = v886;
            uint _p3 = v887;
            uint _p4 = v888;
            uint _p5 = 0u;
            uint _p6 = 0u;
            uint _p7 = 0u;
            float _p8 = 0.0f;
            float _p9 = 0.0f;
            float _p10 = 0.0f;
            float _p11 = 0.0f;
            float _p12 = 0.0f;
            float _p13 = 0.0f;
            float _p14 = 0.0f;
            float _p15 = 0.0f;
            float _p16 = 0.0f;
            float _p17 = 0.0f;
            float _p18 = 0.0f;
            float _p19 = 0.0f;
            float _p20 = 0.0f;
            float _p21 = 0.0f;
            float _p22 = 0.0f;
            float _p23 = 0.0f;
            float _p24 = 0.0f;
            v945 = _p0;
            v946 = _p1;
            v947 = _p2;
            v948 = _p3;
            v949 = _p4;
            v950 = _p5;
            v951 = _p6;
            v952 = _p7;
            v953 = _p8;
            v954 = _p9;
            v955 = _p10;
            v956 = _p11;
            v957 = _p12;
            v958 = _p13;
            v959 = _p14;
            v960 = _p15;
            v961 = _p16;
            v962 = _p17;
            v963 = _p18;
            v964 = _p19;
            v965 = _p20;
            v966 = _p21;
            v967 = _p22;
            v968 = _p23;
            v969 = _p24;
        }
        uint v979 = 0u;
        while (true) // loop %944
        {
            uint v970 = (v952 << 7u);
            uint v971 = (v970 | 28u);
            uint2 rl_17 = T0.Load2(raw_addr(v971, b0));
            float v978 = asfloat(rl_17.x);
            v979 = asuint(v978);
            float v980 = asfloat(rl_17.y);
            uint v981 = asuint(v980);
            uint v982 = (v970 | 12u);
            uint rl_18 = T0.Load(raw_addr(v982, b0));
            float v986 = asfloat(rl_18);
            uint v987 = asuint(v986);
            bool v988 = (v981 == 0u);
            bool v989 = (v987 == 0u);
            bool v990 = (v979 == 0u);
            bool v991 = or(v989, v988);
            bool v992 = or(v990, v991);
            if (v992)
            {
                {
                    uint _p0 = v987;
                    uint _p1 = v946;
                    uint _p2 = v947;
                    uint _p3 = v948;
                    uint _p4 = v949;
                    uint _p5 = v981;
                    uint _p6 = v950;
                    uint _p7 = v951;
                    float _p8 = v953;
                    float _p9 = v954;
                    float _p10 = v955;
                    float _p11 = v956;
                    float _p12 = v957;
                    float _p13 = v958;
                    float _p14 = v959;
                    float _p15 = v960;
                    float _p16 = v961;
                    float _p17 = v962;
                    float _p18 = v963;
                    float _p19 = v964;
                    float _p20 = v965;
                    float _p21 = v966;
                    float _p22 = v967;
                    float _p23 = v968;
                    float _p24 = v969;
                    v1497 = _p0;
                    v1498 = _p1;
                    v1499 = _p2;
                    v1500 = _p3;
                    v1501 = _p4;
                    v1502 = _p5;
                    v1503 = _p6;
                    v1504 = _p7;
                    v1505 = _p8;
                    v1506 = _p9;
                    v1507 = _p10;
                    v1508 = _p11;
                    v1509 = _p12;
                    v1510 = _p13;
                    v1511 = _p14;
                    v1512 = _p15;
                    v1513 = _p16;
                    v1514 = _p17;
                    v1515 = _p18;
                    v1516 = _p19;
                    v1517 = _p20;
                    v1518 = _p21;
                    v1519 = _p22;
                    v1520 = _p23;
                    v1521 = _p24;
                }
            }
            else
            {
                uint v994 = (v970 + 44u);
                uint v996 = (v981 & 134217727u);
                uint v997 = min(v996, 606782u);
                Texture2D<float4> _th_1002 = ResourceDescriptorHeap[v997]; float4 tx_1002 = _th_1002.SampleLevel(s2, float2(v196, v197), 0.0f);
                float v1003 = tx_1002.x;
                float v1004 = tx_1002.y;
                uint2 rl_19 = T0.Load2(raw_addr(v970 + 44u, b0));
                float v1010 = asfloat(rl_19.x);
                float v1011 = asfloat(rl_19.y);
                uint2 rl_22 = T0.Load2(raw_addr(v970 + 120u, b0));
                float v1016 = asfloat(rl_22.x);
                uint v1017 = asuint(v1016);
                float v1018 = asfloat(rl_22.y);
                uint v1019 = asuint(v1018);
                uint rl_23 = T4.Load(raw_addr(1520u, b4));
                float v1024 = asfloat(rl_23);
                uint v1025 = asuint(v1024);
                float v1026 = (asfloat(0x405db3d0u) * v1010);
                float v1027 = (v1026 * v197);
                uint v1028 = (v1017 & 1u);
                bool v1029 = (v1028 == 0u);
                float v1030 = (asfloat(0xbf13cd3au) * v1027);
                float v1031 = (asfloat(0x3f93cd3au) * v1027);
                float v1032 = mad(v1026, v196, v1030);
                float v1033 = frac(v1031);
                bool v1034 = (v1033 >= 1.0f);
                float v1035 = select(v1034, asfloat(0x3f7fffffu), v1033);
                uint v1036 = (v1017 >> 2u) & 1u;
                bool v1037 = (v1036 == 1u);
                float v1038 = frac(v1032);
                bool v1039 = (v1038 >= 1.0f);
                float v1040 = select(v1039, asfloat(0x3f7fffffu), v1038);
                uint v1041 = (v1017 >> 3u) & 1u;
                float v1042 = (1.0f - v1040);
                bool v1043 = (v1041 == 1u);
                uint v1044 = (v1025 + 5u);
                float v1045 = (v1042 - v1035);
                uint v1046 = (v1044 & 63u);
                float v1047 = float(v1046);
                bool v1048 = (-0.0f < v1045);
                float v1049 = mad(asfloat(0x40b2d2d8u), v1047, v940);
                float v1050 = mad(asfloat(0x40b2d2d8u), v1047, v939);
                float v1051 = select(v1048, 0.0f, 1.0f);
                float v1052 = mad(v1051, -2.0f, 1.0f);
                float v1053 = (v1045 * v1052);
                float v1054 = mad(v1052, v1035, v1051);
                float v1055 = mad(v1052, v1040, v1051);
                float v1056 = log2(v1053);
                float v1057 = log2(v1054);
                float v1058 = log2(v1055);
                float v1059 = (v1011 * v1056);
                bool v1060 = (v1011 == 0.0f);
                float v1061 = select(v1060, 0.0f, v1059);
                float v1062 = (v1011 * v1057);
                float v1063 = select(v1060, 0.0f, v1062);
                float v1064 = exp2(v1061);
                float v1065 = (v1011 * v1058);
                float v1066 = select(v1060, 0.0f, v1065);
                float v1067 = exp2(v1063);
                float v1068 = (v1064 * v1053);
                bool v1069 = (v1053 == 0.0f);
                float v1070 = select(v1069, 0.0f, v1068);
                float v1071 = exp2(v1066);
                float v1072 = (asfloat(0x3bbf4590u) * v1049);
                float v1073 = mad(v1067, v1054, v1070);
                float v1074 = mad(asfloat(0x3d897143u), v1050, v1072);
                float v1075 = mad(v1071, v1055, v1073);
                float v1076 = frac(v1074);
                bool v1077 = (v1076 >= 1.0f);
                float v1078 = select(v1077, asfloat(0x3f7fffffu), v1076);
                float v1079 = (1.0f / v1075);
                float v1080 = (asfloat(0x4253ee82u) * v1078);
                float v1081 = frac(v1080);
                bool v1082 = (v1081 >= 1.0f);
                float v1083 = select(v1082, asfloat(0x3f7fffffu), v1081);
                uint v1084 = uint(int(v1051));
                float v1085 = (v1073 * v1079);
                bool v1086 = (v1073 == 0.0f);
                float v1087 = select(v1086, 0.0f, v1085);
                bool v1088 = (v1083 > v1087);
                uint v1089 = (1u - v1084);
                uint v1090 = select(v1088, v1089, v1084);
                float v1091 = (v1070 * v1079);
                bool v1092 = (v1070 == 0.0f);
                float v1093 = select(v1092, 0.0f, v1091);
                bool v1094 = (v1083 > v1093);
                uint v1095 = select(v1094, v1089, v1084);
                uint v1096 = select(v1088, v1084, v1095);
                float v1097 = floor(v1032);
                float v1098 = floor(v1031);
                float v1099 = (1.0f / v1026);
                uint v1100 = uint(int(v1097));
                uint v1101 = uint(int(v1098));
                uint v1102 = (v1100 + v1090);
                uint v1103 = (v1101 + v1096);
                float v1105 = float(int(v1102));
                float v1106 = float(int(v1103));
                float v1107 = mad(0.5f, v1106, v1105);
                float v1108 = (asfloat(0x3f5db3d7u) * v1106);
                float v1109 = (asfloat(0x429c774cu) * v1106);
                float v1110 = (v1107 * v1099);
                bool v1111 = (v1107 == 0.0f);
                float v1112 = select(v1111, 0.0f, v1110);
                float v1113 = (v1108 * v1099);
                bool v1114 = (v1108 == 0.0f);
                float v1115 = select(v1114, 0.0f, v1113);
                float v1116 = mad(asfloat(0x414fd639u), v1105, v1109);
                float v1117 = (-v1107);
                float v1118 = mad(v1099, v1117, v196);
                float v1119 = (-v1108);
                float v1120 = mad(v1099, v1119, v197);
                uint v1121 = (v987 & 134217727u);
                uint v1122 = min(v1121, 606782u);
                Texture2D<float4> _th_1125 = ResourceDescriptorHeap[v1122]; float4 tx_1125 = _th_1125.Sample(s2, float2(v1112, v1115));
                float v1126 = tx_1125.x;
                float v1127 = tx_1125.y;
                float v1128 = (asfloat(0x3e22f983u) * v1116);
                uint4 rl_20 = T0.Load4(raw_addr(v970 + 88u, b0));
                float v1132 = asfloat(rl_20.x);
                uint v1133 = asuint(v1132);
                float v1134 = asfloat(rl_20.y);
                uint v1135 = asuint(v1134);
                float v1136 = trunc(v1128);
                float v1137 = (-v1136);
                float v1138 = mad(v1116, asfloat(0x3e22f983u), v1137);
                float v1139 = round(v1138);
                float v1140 = (v1138 - v1139);
                float v1141 = (v1140 * asfloat(0x40c90fdbu));
                float v1142 = sin(v1141);
                float v1143 = (asfloat(0x472aee8cu) * v1142);
                float v1144 = mad(v1126, 2.0f, -1.0f);
                float v1145 = mad(v1127, 2.0f, -1.0f);
                float v1146 = (v1144 * v1144);
                float v1147 = mad(v1145, v1145, v1146);
                float v1148 = max(v1147, asfloat(0x00800000u));
                float v1149 = rsqrt(v1148);
                float v1150 = (-v1144);
                float v1151 = (v1149 * v1150);
                float v1152 = frac(v1143);
                bool v1153 = (v1152 >= 1.0f);
                float v1154 = select(v1153, asfloat(0x3f7fffffu), v1152);
                float v1155 = (v1145 * v1149);
                float v1156 = (v1151 * v1120);
                float v1157 = (v1151 * v1118);
                float v1158 = mad(v1107, v1099, v1154);
                float v1159 = mad(v1108, v1099, v1154);
                bool v1160 = (0.0f > v1151);
                float v1161 = (-v1156);
                float v1162 = mad(v1155, v1118, v1161);
                float v1163 = mad(v1155, v1120, v1157);
                float v1164 = ddy_fine(v197);
                float v1165 = QuadReadLaneAt(v1164, 0u);
                float v1166 = ddx_fine(v196);
                float v1167 = QuadReadLaneAt(v1166, 0u);
                float v1168 = mad(v1134, v1162, v1158);
                float v1169 = mad(v1134, v1163, v1159);
                float v1170 = ddx_fine(v197);
                float v1171 = QuadReadLaneAt(v1170, 0u);
                float v1172 = ddy_fine(v196);
                float v1173 = QuadReadLaneAt(v1172, 0u);
                float v1174 = (1.0f - v1168);
                float v1175 = (1.0f - v1169);
                float v1176 = (v1134 * v1167);
                float v1177 = (v1134 * v1165);
                float v1178 = (v1134 * v1173);
                float v1179 = (v1134 * v1171);
                bool v1180 = and(v1160, v1043);
                bool v1181 = and(v1160, v1037);
                uint v1182 = (v979 & 134217727u);
                uint v1183 = min(v1182, 606782u);
                float v1188 = select(v1181, v1174, v1168);
                float v1189 = select(v1180, v1175, v1169);
                Texture2D<float4> _th_1190 = ResourceDescriptorHeap[v1183]; float4 tx_1190 = _th_1190.SampleGrad(s0, float2(v1188, v1189), float2(v1176, v1179), float2(v1178, v1177));
                float v1191 = tx_1190.x;
                float v1192 = tx_1190.z;
                uint rl_21 = T0.Load(raw_addr(v970 + 104u, b0));
                float v1197 = asfloat(rl_20.w);
                uint v1198 = asuint(v1197);
                float v1199 = asfloat(rl_21);
                bool v1200 = (v1198 == 0u);
                if (v1200)
                {
                    v1221 = 0.0f;
                }
                else
                {
                    uint rl_24 = T0.Load(raw_addr(v970 + 108u, b0));
                    float v1208 = asfloat(rl_24);
                    float v1209 = (v1208 * v196);
                    float v1210 = (v1208 * v197);
                    uint v1211 = (v1198 & 134217727u);
                    uint v1212 = min(v1211, 606782u);
                    Texture2D<float4> _th_1217 = ResourceDescriptorHeap[v1212]; float4 tx_1217 = _th_1217.Sample(s0, float2(v1209, v1210));
                    float v1218 = tx_1217.y;
                    v1221 = v1218;
                }
                if (v1029)
                {
                    {
                        float _p0 = 0.0f;
                        float _p1 = 0.0f;
                        float _p2 = 1.0f;
                        float _p3 = 0.0f;
                        float _p4 = 1.0f;
                        float _p5 = 0.0f;
                        v1309 = _p0;
                        v1310 = _p1;
                        v1311 = _p2;
                        v1312 = _p3;
                        v1313 = _p4;
                        v1314 = _p5;
                    }
                }
                else
                {
                    float v1224 = (v1151 * v1151);
                    float v1225 = mad(v1155, v1155, v1224);
                    float v1226 = max(v1225, asfloat(0x00800000u));
                    float v1227 = rsqrt(v1226);
                    uint rl_25 = T0.Load(raw_addr(v970 + 96u, b0));
                    float v1233 = asfloat(rl_25);
                    uint v1234 = asuint(v1233);
                    float v1235 = (-v1151);
                    float v1236 = (v1227 * v1235);
                    float v1237 = (-v1155);
                    float v1238 = (v1227 * v1237);
                    uint v1239 = (v1234 & 134217727u);
                    uint v1240 = min(v1239, 606782u);
                    float v1245 = select(v1181, v1174, v1168);
                    float v1246 = select(v1180, v1175, v1169);
                    Texture2D<float4> _th_1247 = ResourceDescriptorHeap[v1240]; float4 tx_1247 = _th_1247.SampleGrad(s0, float2(v1245, v1246), float2(v1176, v1179), float2(v1178, v1177));
                    float v1248 = tx_1247.x;
                    float v1249 = tx_1247.y;
                    float v1250 = tx_1247.z;
                    float v1251 = tx_1247.w;
                    float v1252 = mad(v1248, 2.0f, -1.0f);
                    float v1253 = mad(v1249, 2.0f, -1.0f);
                    float v1254 = mad(v1250, 2.0f, -1.0f);
                    float v1255 = (v1252 * v1236);
                    float v1256 = (v1252 * v1238);
                    float v1257 = (v1253 * v317);
                    float v1258 = (v1253 * v318);
                    float v1259 = mad(v1254, v1238, v1255);
                    float v1260 = (-v1256);
                    float v1261 = mad(v1254, v1236, v1260);
                    float v1262 = (v1253 * v319);
                    float v1263 = mad(v1251, 2.0f, -1.0f);
                    float v1264 = mad(v1259, v423, v1257);
                    float v1265 = mad(v1259, v424, v1258);
                    float v1266 = mad(v1259, v422, v1262);
                    float v1267 = mad(v1261, v356, v1264);
                    float v1268 = mad(v1261, v357, v1265);
                    float v1269 = mad(v1261, v358, v1266);
                    float v1270 = (-v1263);
                    float v1271 = mad(v1270, v1263, 1.0f);
                    uint v1272 = asuint(v1271);
                    float v1273 = (v1267 * v1267);
                    float v1274 = mad(v1268, v1268, v1273);
                    float v1275 = mad(v1269, v1269, v1274);
                    float v1276 = max(v1275, asfloat(0x00800000u));
                    float v1277 = rsqrt(v1276);
                    uint v1278 = uint(int(v1272) >> 1);
                    uint v1279 = (532487669u + v1278);
                    float v1280 = (v1269 * v1277);
                    float v1281 = (v1268 * v1277);
                    float v1282 = (v1267 * v1277);
                    float v1283 = asfloat(v1279);
                    float v1284 = (v1283 * v317);
                    float v1285 = (v1283 * v318);
                    float v1286 = (v1280 * v318);
                    float v1287 = (v1281 * v317);
                    float v1288 = (v1282 * v319);
                    float v1289 = (-v1286);
                    float v1290 = mad(v1281, v319, v1289);
                    float v1291 = (-v1288);
                    float v1292 = mad(v1280, v317, v1291);
                    float v1293 = mad(v1290, v1263, v1284);
                    float v1294 = (v1283 * v319);
                    float v1295 = (-v1287);
                    float v1296 = mad(v1282, v318, v1295);
                    float v1297 = mad(v1292, v1263, v1285);
                    float v1298 = (v1293 * v1293);
                    float v1299 = mad(v1296, v1263, v1294);
                    float v1300 = mad(v1297, v1297, v1298);
                    float v1301 = mad(v1299, v1299, v1300);
                    float v1302 = max(v1301, asfloat(0x00800000u));
                    float v1303 = rsqrt(v1302);
                    float v1304 = (v1297 * v1303);
                    float v1305 = (v1293 * v1303);
                    float v1306 = (v1299 * v1303);
                    {
                        float _p0 = v1280;
                        float _p1 = v1282;
                        float _p2 = v1281;
                        float _p3 = v1305;
                        float _p4 = v1306;
                        float _p5 = v1304;
                        v1309 = _p0;
                        v1310 = _p1;
                        v1311 = _p2;
                        v1312 = _p3;
                        v1313 = _p4;
                        v1314 = _p5;
                    }
                }
                uint4 rl_26 = T0.Load4(raw_addr(v970 + 52u, b0));
                float v1320 = asfloat(rl_26.x);
                float v1321 = asfloat(rl_26.y);
                uint rl_27 = T0.Load(raw_addr(v970 + 68u, b0));
                float v1326 = asfloat(rl_26.z);
                float v1327 = asfloat(rl_26.w);
                float v1328 = asfloat(rl_27);
                float v1329 = log2(v1191);
                float v1330 = (1.0f - v1004);
                bool v1331 = (v1019 == 0u);
                float v1332 = log2(v1221);
                float v1333 = (asfloat(0x400ccccdu) * v1329);
                float v1334 = log2(v1192);
                float v1335 = (asfloat(0x400ccccdu) * v1332);
                float v1336 = exp2(v1333);
                float v1337 = (v1327 * v1004);
                float v1338 = (v1328 * v1330);
                float v1339 = (asfloat(0x400ccccdu) * v1334);
                float v1340 = exp2(v1335);
                float v1341 = mad(v1320, v1004, v1321);
                bool v1342 = (1.0f < v1337);
                float v1343 = mad(v1336, 2.0f, -1.0f);
                float v1344 = exp2(v1339);
                float v1345 = (v1326 * v1343);
                float v1346 = select(v1342, v1338, v1337);
                float v1347 = max(0.0f, v1346);
                float v1348 = mad(v1345, v1347, v1341);
                float v1349 = saturate(v1348);
                if (v1331)
                {
                    v1366 = v1349;
                }
                else
                {
                    uint v1351 = (v1017 >> 5u) & 1u;
                    bool v1352 = (v1351 == 1u);
                    uint v1353 = (v1019 & 134217727u);
                    uint v1354 = min(v1353, 606782u);
                    float v1359 = select(v1352, v942, v196);
                    float v1360 = select(v1352, v943, v197);
                    Texture2D<float4> _th_1361 = ResourceDescriptorHeap[v1354]; float4 tx_1361 = _th_1361.Sample(s0, float2(v1359, v1360));
                    float v1362 = tx_1361.y;
                    float v1363 = (v1362 * v1349);
                    v1366 = v1363;
                }
                float v1368 = (-v1340);
                float v1369 = mad(v1368, v1199, 1.0f);
                uint2 rl_28 = T0.Load2(raw_addr(v970 + 72u, b0));
                float v1375 = asfloat(rl_28.x);
                float v1376 = asfloat(rl_28.y);
                uint v1377 = (v1133 >> 16u);
                uint v1378 = (v1133 & 65535u);
                float v1379 = float(v1377);
                float v1380 = (v1375 * v1003);
                float v1381 = float(v1378);
                float v1382 = mad(v1380, v1369, v1376);
                float v1383 = saturate(v1382);
                uint v1384 = (v1017 & 16u);
                bool v1385 = (v1384 != 0u);
                float v1386 = (asfloat(0x37800080u) * v1383);
                float v1387 = (v1366 * v1344);
                bool v1388 = (v1366 == 0.0f);
                float v1389 = select(v1388, 0.0f, v1387);
                float v1390 = mad(v1386, v1381, v965);
                float v1391 = mad(v1386, v1379, v966);
                if (v1385)
                {
                    {
                        float _p0 = v890;
                        float _p1 = v891;
                        float _p2 = v892;
                        v1416 = _p0;
                        v1417 = _p1;
                        v1418 = _p2;
                    }
                }
                else
                {
                    uint3 rl_30 = T0.Load3(raw_addr(v970 + 16u, b0));
                    float v1399 = asfloat(rl_30.x);
                    float v1400 = asfloat(rl_30.y);
                    float v1401 = asfloat(rl_30.z);
                    uint3 rl_29 = T0.Load3(raw_addr(v970, b0));
                    float v1405 = asfloat(rl_29.x);
                    float v1406 = asfloat(rl_29.y);
                    float v1407 = asfloat(rl_29.z);
                    float v1408 = (v1401 - v1407);
                    float v1409 = (v1399 - v1405);
                    float v1410 = (v1400 - v1406);
                    float v1411 = mad(v1336, v1408, v1407);
                    float v1412 = mad(v1336, v1409, v1405);
                    float v1413 = mad(v1336, v1410, v1406);
                    {
                        float _p0 = v1412;
                        float _p1 = v1413;
                        float _p2 = v1411;
                        v1416 = _p0;
                        v1417 = _p1;
                        v1418 = _p2;
                    }
                }
                bool v1419 = (asfloat(0x38d1b717u) < v1389);
                if (v1419)
                {
                    float v1423 = (asfloat(0x3b808081u) * v1389);
                    uint rl_31 = T0.Load(raw_addr(v970 + 112u, b0));
                    float v1429 = asfloat(rl_31);
                    uint v1430 = asuint(v1429);
                    uint v1431 = (v1430 >> 16u) & 255u;
                    float v1432 = float(v1431);
                    float v1433 = (v1423 * v1432);
                    float v1434 = mad(v1423, v1432, v958);
                    float v1435 = mad(v1433, v1416, v953);
                    float v1436 = mad(v1433, v1417, v954);
                    float v1437 = mad(v1433, v1418, v955);
                    if (v1029)
                    {
                        {
                            float _p0 = v1435;
                            float _p1 = v1436;
                            float _p2 = v1437;
                            float _p3 = v956;
                            float _p4 = v957;
                            float _p5 = v1434;
                            float _p6 = v959;
                            float _p7 = v960;
                            float _p8 = v961;
                            float _p9 = v962;
                            float _p10 = v963;
                            float _p11 = v964;
                            float _p12 = v967;
                            float _p13 = v968;
                            float _p14 = v969;
                            v1480 = _p0;
                            v1481 = _p1;
                            v1482 = _p2;
                            v1483 = _p3;
                            v1484 = _p4;
                            v1485 = _p5;
                            v1486 = _p6;
                            v1487 = _p7;
                            v1488 = _p8;
                            v1489 = _p9;
                            v1490 = _p10;
                            v1491 = _p11;
                            v1492 = _p12;
                            v1493 = _p13;
                            v1494 = _p14;
                        }
                    }
                    else
                    {
                        uint v1440 = (v1430 >> 24u);
                        float v1441 = float(v1440);
                        uint v1442 = (v1430 >> 8u) & 255u;
                        float v1443 = float(v1442);
                        float v1444 = (v1312 - v969);
                        float v1445 = (v1311 - v960);
                        float v1446 = (v1310 - v959);
                        float v1447 = mad(v1423, v1441, v957);
                        float v1448 = (v1423 * v1441);
                        uint v1449 = (v1430 & 255u);
                        float v1450 = float(v1449);
                        float v1451 = (v1314 - v968);
                        float v1452 = (v1313 - v967);
                        float v1453 = (v1309 - v956);
                        float v1454 = (asfloat(0x3b808081u) * v1443);
                        float v1455 = (asfloat(0x3b808081u) * v1450);
                        float v1456 = mad(v1448, v1446, v959);
                        float v1457 = mad(v1448, v1444, v969);
                        float v1458 = mad(v1448, v1445, v960);
                        float v1459 = (asfloat(0x37800080u) * v1448);
                        float v1460 = mad(v1448, v1451, v968);
                        uint rl_32 = T0.Load(raw_addr(v970 + 36u, b0));
                        float v1466 = asfloat(rl_32);
                        uint v1467 = asuint(v1466);
                        float v1468 = mad(v1448, v1452, v967);
                        float v1469 = mad(v1448, v1453, v956);
                        float v1470 = mad(v1455, v1448, v964);
                        float v1471 = mad(v1454, v1448, v963);
                        uint v1472 = (v1467 & 65535u);
                        uint v1473 = (v1467 >> 16u);
                        float v1474 = float(v1472);
                        float v1475 = float(v1473);
                        float v1476 = mad(v1459, v1474, v961);
                        float v1477 = mad(v1459, v1475, v962);
                        {
                            float _p0 = v1435;
                            float _p1 = v1436;
                            float _p2 = v1437;
                            float _p3 = v1469;
                            float _p4 = v1447;
                            float _p5 = v1434;
                            float _p6 = v1456;
                            float _p7 = v1458;
                            float _p8 = v1476;
                            float _p9 = v1477;
                            float _p10 = v1471;
                            float _p11 = v1470;
                            float _p12 = v1468;
                            float _p13 = v1460;
                            float _p14 = v1457;
                            v1480 = _p0;
                            v1481 = _p1;
                            v1482 = _p2;
                            v1483 = _p3;
                            v1484 = _p4;
                            v1485 = _p5;
                            v1486 = _p6;
                            v1487 = _p7;
                            v1488 = _p8;
                            v1489 = _p9;
                            v1490 = _p10;
                            v1491 = _p11;
                            v1492 = _p12;
                            v1493 = _p13;
                            v1494 = _p14;
                        }
                    }
                }
                else
                {
                    {
                        float _p0 = v953;
                        float _p1 = v954;
                        float _p2 = v955;
                        float _p3 = v956;
                        float _p4 = v957;
                        float _p5 = v958;
                        float _p6 = v959;
                        float _p7 = v960;
                        float _p8 = v961;
                        float _p9 = v962;
                        float _p10 = v963;
                        float _p11 = v964;
                        float _p12 = v967;
                        float _p13 = v968;
                        float _p14 = v969;
                        v1480 = _p0;
                        v1481 = _p1;
                        v1482 = _p2;
                        v1483 = _p3;
                        v1484 = _p4;
                        v1485 = _p5;
                        v1486 = _p6;
                        v1487 = _p7;
                        v1488 = _p8;
                        v1489 = _p9;
                        v1490 = _p10;
                        v1491 = _p11;
                        v1492 = _p12;
                        v1493 = _p13;
                        v1494 = _p14;
                    }
                }
                {
                    uint _p0 = v1198;
                    uint _p1 = v1017;
                    uint _p2 = v1019;
                    uint _p3 = v1133;
                    uint _p4 = v1135;
                    uint _p5 = v994;
                    uint _p6 = 0u;
                    uint _p7 = 0u;
                    float _p8 = v1480;
                    float _p9 = v1481;
                    float _p10 = v1482;
                    float _p11 = v1483;
                    float _p12 = v1484;
                    float _p13 = v1485;
                    float _p14 = v1486;
                    float _p15 = v1487;
                    float _p16 = v1488;
                    float _p17 = v1489;
                    float _p18 = v1490;
                    float _p19 = v1491;
                    float _p20 = v1390;
                    float _p21 = v1391;
                    float _p22 = v1492;
                    float _p23 = v1493;
                    float _p24 = v1494;
                    v1497 = _p0;
                    v1498 = _p1;
                    v1499 = _p2;
                    v1500 = _p3;
                    v1501 = _p4;
                    v1502 = _p5;
                    v1503 = _p6;
                    v1504 = _p7;
                    v1505 = _p8;
                    v1506 = _p9;
                    v1507 = _p10;
                    v1508 = _p11;
                    v1509 = _p12;
                    v1510 = _p13;
                    v1511 = _p14;
                    v1512 = _p15;
                    v1513 = _p16;
                    v1514 = _p17;
                    v1515 = _p18;
                    v1516 = _p19;
                    v1517 = _p20;
                    v1518 = _p21;
                    v1519 = _p22;
                    v1520 = _p23;
                    v1521 = _p24;
                }
            }
            uint v1522 = (v952 + 1u);
            bool v1523 = (v1522 >= v921);
            uint v1524 = (v945 + 1u);
            bool v1525 = (v1524 >= 128u);
            bool v1526 = or(v1523, v1525);
            if (v1526)
            {
                break;
            }
            else
            {
                {
                    uint _p0 = v1524;
                    uint _p1 = v1498;
                    uint _p2 = v1499;
                    uint _p3 = v1500;
                    uint _p4 = v1501;
                    uint _p5 = v1503;
                    uint _p6 = v1504;
                    uint _p7 = v1522;
                    float _p8 = v1505;
                    float _p9 = v1506;
                    float _p10 = v1507;
                    float _p11 = v1508;
                    float _p12 = v1509;
                    float _p13 = v1510;
                    float _p14 = v1511;
                    float _p15 = v1512;
                    float _p16 = v1513;
                    float _p17 = v1514;
                    float _p18 = v1515;
                    float _p19 = v1516;
                    float _p20 = v1517;
                    float _p21 = v1518;
                    float _p22 = v1519;
                    float _p23 = v1520;
                    float _p24 = v1521;
                    v945 = _p0;
                    v946 = _p1;
                    v947 = _p2;
                    v948 = _p3;
                    v949 = _p4;
                    v950 = _p5;
                    v951 = _p6;
                    v952 = _p7;
                    v953 = _p8;
                    v954 = _p9;
                    v955 = _p10;
                    v956 = _p11;
                    v957 = _p12;
                    v958 = _p13;
                    v959 = _p14;
                    v960 = _p15;
                    v961 = _p16;
                    v962 = _p17;
                    v963 = _p18;
                    v964 = _p19;
                    v965 = _p20;
                    v966 = _p21;
                    v967 = _p22;
                    v968 = _p23;
                    v969 = _p24;
                }
                continue;
            }
        }
        {
            uint _p0 = v1497;
            uint _p1 = v1498;
            uint _p2 = v1499;
            uint _p3 = v1500;
            uint _p4 = v1501;
            uint _p5 = v979;
            uint _p6 = v1502;
            uint _p7 = v1503;
            uint _p8 = v1504;
            float _p9 = v1505;
            float _p10 = v1506;
            float _p11 = v1507;
            float _p12 = v1508;
            float _p13 = v1509;
            float _p14 = v1510;
            float _p15 = v1511;
            float _p16 = v1512;
            float _p17 = v1513;
            float _p18 = v1514;
            float _p19 = v1515;
            float _p20 = v1516;
            float _p21 = v1517;
            float _p22 = v1518;
            float _p23 = v1519;
            float _p24 = v1520;
            float _p25 = v1521;
            v1530 = _p0;
            v1531 = _p1;
            v1532 = _p2;
            v1533 = _p3;
            v1534 = _p4;
            v1535 = _p5;
            v1536 = _p6;
            v1537 = _p7;
            v1538 = _p8;
            v1539 = _p9;
            v1540 = _p10;
            v1541 = _p11;
            v1542 = _p12;
            v1543 = _p13;
            v1544 = _p14;
            v1545 = _p15;
            v1546 = _p16;
            v1547 = _p17;
            v1548 = _p18;
            v1549 = _p19;
            v1550 = _p20;
            v1551 = _p21;
            v1552 = _p22;
            v1553 = _p23;
            v1554 = _p24;
            v1555 = _p25;
        }
    }
    float v1556 = saturate(v1544);
    uint rl_33 = T4.Load(raw_addr(1520u, b4));
    float v1561 = asfloat(rl_33);
    uint v1562 = asuint(v1561);
    uint v1563 = (v1562 + 56u);
    uint v1564 = (v1563 & 63u);
    float v1565 = float(v1564);
    float v1566 = mad(asfloat(0x40b2d2d8u), v1565, v940);
    float v1567 = mad(asfloat(0x40b2d2d8u), v1565, v939);
    float v1568 = max(asfloat(0x358637bdu), v1543);
    float v1569 = (asfloat(0x3bbf4590u) * v1566);
    float v1570 = rcp(v1568);
    float v1571 = mad(asfloat(0x3d897143u), v1567, v1569);
    float v1572 = saturate(v1543);
    float v1573 = frac(v1571);
    bool v1574 = (v1573 >= 1.0f);
    float v1575 = select(v1574, asfloat(0x3f7fffffu), v1573);
    float v1576 = (-v1572);
    float v1577 = mad(v1576, v1556, 1.0f);
    float v1578 = saturate(v1577);
    float v1579 = (asfloat(0x4253ee82u) * v1575);
    float v1580 = (v935 * v1578);
    float v1581 = frac(v1579);
    bool v1582 = (v1581 >= 1.0f);
    float v1583 = select(v1582, asfloat(0x3f7fffffu), v1581);
    bool v1584 = (v1572 > v1583);
    if (v1584)
    {
        float v1587 = (v1555 * v1555);
        float v1588 = (v1570 * v1549);
        float v1589 = (v1570 * v1548);
        float v1590 = mad(v1554, v1554, v1587);
        float v1591 = mad(v1553, v1553, v1590);
        float v1592 = max(v1591, asfloat(0x00800000u));
        float v1593 = rsqrt(v1592);
        float v1594 = (v1593 * v1555);
        float v1595 = (v1593 * v1554);
        float v1596 = (v1593 * v1553);
        float v1597 = (v1545 * v1594);
        float v1598 = mad(v1546, v1595, v1597);
        float v1599 = mad(v1542, v1596, v1598);
        float v1600 = (-v1594);
        float v1601 = mad(v1600, v1599, v1545);
        float v1602 = (-v1595);
        float v1603 = mad(v1602, v1599, v1546);
        float v1604 = (-v1596);
        float v1605 = mad(v1604, v1599, v1542);
        float v1606 = (v1570 * v1550);
        float v1607 = (v1570 * v1547);
        float v1608 = (v1601 * v1601);
        float v1609 = mad(v1603, v1603, v1608);
        float v1610 = mad(v1605, v1605, v1609);
        float v1611 = max(v1610, asfloat(0x00800000u));
        float v1612 = rsqrt(v1611);
        float v1613 = (v1603 * v1612);
        float v1614 = (v1601 * v1612);
        float v1615 = (v1605 * v1612);
        {
            float _p0 = v1606;
            float _p1 = v1613;
            float _p2 = v1615;
            float _p3 = v1607;
            float _p4 = v1589;
            float _p5 = v1614;
            float _p6 = v1588;
            v1617 = _p0;
            v1618 = _p1;
            v1619 = _p2;
            v1620 = _p3;
            v1621 = _p4;
            v1622 = _p5;
            v1623 = _p6;
        }
    }
    else
    {
        {
            float _p0 = 0.5f;
            float _p1 = 1.0f;
            float _p2 = 0.0f;
            float _p3 = 1.0f;
            float _p4 = 1.0f;
            float _p5 = 0.0f;
            float _p6 = 0.5f;
            v1617 = _p0;
            v1618 = _p1;
            v1619 = _p2;
            v1620 = _p3;
            v1621 = _p4;
            v1622 = _p5;
            v1623 = _p6;
        }
    }
    uint rl_35 = T2.Load(raw_addr(v902 + 356u, b2));
    float v1630 = asfloat(rl_35);
    uint v1631 = asuint(v1630);
    uint2 rl_34 = T2.Load2(raw_addr(v902 + 96u, b2));
    float v1634 = asfloat(rl_34.x);
    float v1635 = asfloat(rl_34.y);
    uint rl_36 = T10.Load(raw_addr(32u, b10));
    float v1653 = asfloat(rl_36);
    uint v1654 = asuint(v1653);
    uint v1655 = (v1631 * 60u);
    uint4 rl_37 = T7.Load4(raw_addr(v1655, b7));
    float v1663 = asfloat(rl_37.x);
    float v1668 = asfloat(rl_37.y);
    float v1673 = asfloat(rl_37.z);
    float v1678 = asfloat(rl_37.w);
    uint3 rl_39 = T7.Load3(raw_addr(v1655 + 36u, b7));
    float v1682 = asfloat(rl_39.x);
    uint v1683 = asuint(v1682);
    float v1688 = asfloat(rl_39.y);
    uint v1689 = asuint(v1688);
    float v1694 = asfloat(rl_39.z);
    uint2 rl_38 = T7.Load2(raw_addr(v1655 + 16u, b7));
    float v1699 = asfloat(rl_38.x);
    float v1704 = asfloat(rl_38.y);
    uint v1705 = (v1654 & 65535u);
    uint v1706 = (v1654 >> 16u);
    bool v1707 = (v1705 == 0u);
    float v1708 = (v1663 * v890);
    float v1709 = (v1668 * v891);
    float v1710 = (v1673 * v892);
    float v1711 = (v1634 + v1688);
    float v1712 = inp.tc13.z;
    float v1713 = inp.tc13.y;
    float v1714 = inp.tc13.x;
    float v1715 = inp.tc19.z;
    float v1716 = inp.tc19.y;
    float v1717 = inp.tc19.x;
    float v1718 = inp.col1;
    if (v1707)
    {
        float v6641 = (v1711 - v1551);
        float v6642 = (v1682 - v1552);
        uint rl_121 = T2.Load(raw_addr(v902 + 360u, b2));
        float v6647 = asfloat(rl_121);
        uint v6648 = asuint(v6647);
        uint v6650 = cb129[1u].z;
        bool v6651 = (v6648 == 0u);
        bool v6652 = (v6650 == 0u);
        bool v6653 = or(v6652, v6651);
        if (v6653)
        {
            {
                uint _p0 = 0u;
                uint _p1 = 0u;
                uint _p2 = 0u;
                uint _p3 = 0u;
                uint _p4 = v1530;
                uint _p5 = v1537;
                float _p6 = v6642;
                float _p7 = v6641;
                v6716 = _p0;
                v6717 = _p1;
                v6718 = _p2;
                v6719 = _p3;
                v6720 = _p4;
                v6721 = _p5;
                v6722 = _p6;
                v6723 = _p7;
            }
        }
        else
        {
            uint v6655 = (v6650 + 4294967295u);
            uint v6656 = (v6648 * 48u);
            bool v6657 = (v6655 == 1u);
            bool v6658 = (v6655 == 2u);
            float4 tx_6661 = T15.Sample(s2, float2(v196, v197));
            float v6662 = tx_6661.x;
            float v6663 = tx_6661.y;
            float v6664 = tx_6661.z;
            float v6665 = select(v6657, v6663, v6662);
            uint v6666 = (v6656 + 32u);
            uint4 rl_122 = T6.Load4(raw_addr(v6656, b6));
            float v6673 = asfloat(rl_122.x);
            float v6674 = asfloat(rl_122.y);
            float v6675 = asfloat(rl_122.z);
            float v6676 = asfloat(rl_122.w);
            uint4 rl_123 = T6.Load4(raw_addr(v6656 + 16u, b6));
            float v6681 = asfloat(rl_123.x);
            uint v6682 = asuint(v6681);
            float v6683 = asfloat(rl_123.y);
            uint v6684 = asuint(v6683);
            float v6685 = asfloat(rl_123.z);
            uint v6686 = asuint(v6685);
            float v6687 = asfloat(rl_123.w);
            uint v6688 = asuint(v6687);
            uint4 rl_124 = T6.Load4(raw_addr(v6656 + 32u, b6));
            float v6692 = asfloat(rl_124.x);
            float v6693 = asfloat(rl_124.y);
            float v6694 = asfloat(rl_124.z);
            float v6695 = asfloat(rl_124.w);
            float v6696 = select(v6658, v6664, v6665);
            float v6697 = mad(v6696, 2.0f, -1.0f);
            float v6698 = mad(v6697, v6674, v6675);
            float v6699 = saturate(v6698);
            float v6700 = mad(v6697, v6687, v6692);
            float v6701 = saturate(v6700);
            float v6702 = (-v6681);
            float v6703 = mad(v6697, v6702, v6683);
            float v6704 = saturate(v6703);
            float v6705 = (-v6694);
            float v6706 = mad(v6697, v6705, v6695);
            float v6707 = saturate(v6706);
            float v6708 = mad(v6673, v6699, v6642);
            float v6709 = mad(v6685, v6701, v6641);
            float v6710 = (-v6704);
            float v6711 = mad(v6710, v6676, v6708);
            float v6712 = (-v6707);
            float v6713 = mad(v6712, v6693, v6709);
            {
                uint _p0 = v6682;
                uint _p1 = v6684;
                uint _p2 = v6686;
                uint _p3 = v6688;
                uint _p4 = 146u;
                uint _p5 = v6666;
                float _p6 = v6711;
                float _p7 = v6713;
                v6716 = _p0;
                v6717 = _p1;
                v6718 = _p2;
                v6719 = _p3;
                v6720 = _p4;
                v6721 = _p5;
                v6722 = _p6;
                v6723 = _p7;
            }
        }
        float v6724 = (-v938);
        float v6725 = saturate(v6724);
        float v6726 = saturate(v938);
        bool v6727 = (v1682 < v6722);
        bool v6728 = (v1682 > v6722);
        bool v6729 = or(v6727, v6728);
        float v6730 = max(v6723, v6726);
        float v6731 = (v6730 - v6725);
        float v6732 = (-v6731);
        float v6733 = saturate(v6732);
        float v6734 = saturate(v6731);
        float v6735 = mad(0.5f, v6733, v1635);
        float v6736 = saturate(v6735);
        bool v6737 = (v1688 < v6734);
        bool v6738 = (v1688 > v6734);
        bool v6739 = or(v6737, v6738);
        bool v6740 = or(v6739, v6729);
        bool v6741 = (!v6740);
        if (v6741)
        {
            {
                uint _p0 = v6716;
                uint _p1 = v6717;
                uint _p2 = v6718;
                uint _p3 = v6719;
                float _p4 = v1678;
                float _p5 = v1699;
                float _p6 = v1704;
                v6766 = _p0;
                v6767 = _p1;
                v6768 = _p2;
                v6769 = _p3;
                v6770 = _p4;
                v6771 = _p5;
                v6772 = _p6;
            }
        }
        else
        {
            uint dw_6752, dh_6752, dd_6752, dl_6752; T21.GetDimensions(0u, dw_6752, dh_6752, dd_6752, dl_6752);
            uint v6753 = dd_6752;
            uint v6754 = (v6753 - 1u);
            float v6755 = (v6722 + v6722);
            float v6756 = saturate(v6755);
            float v6757 = saturate(v1694);
            float4 tx_6760 = T21.Sample(s2, float3(v6756, v6757, v6734));
            float v6761 = tx_6760.x;
            float v6762 = tx_6760.y;
            float v6763 = tx_6760.z;
            {
                uint _p0 = v6754;
                uint _p1 = 0u;
                uint _p2 = 0u;
                uint _p3 = 0u;
                float _p4 = v6761;
                float _p5 = v6762;
                float _p6 = v6763;
                v6766 = _p0;
                v6767 = _p1;
                v6768 = _p2;
                v6769 = _p3;
                v6770 = _p4;
                v6771 = _p5;
                v6772 = _p6;
            }
        }
        float v6773 = (asfloat(0x3f372474u) * v6771);
        uint v6774 = (v228 << 8u);
        float v6775 = mad(asfloat(0x3e59999au), v6770, v6773);
        float v6776 = mad(asfloat(0x3d93a92au), v6772, v6775);
        float v6777 = (v6776 - v6770);
        float v6778 = (v6776 - v6771);
        float v6779 = (v6776 - v6772);
        uint rl_125 = T12.Load(raw_addr(72u, b12));
        float v6796 = asfloat(rl_125);
        uint v6797 = asuint(v6796);
        uint v6816 = sz_T11;
        uint v6817 = (v6816 >> 8u);
        float v6818 = mad(v6777, v6736, v6770);
        float v6819 = mad(v6778, v6736, v6771);
        float v6820 = mad(v6779, v6736, v6772);
        float v6821 = (-v890);
        float v6822 = mad(v6818, v1708, v6821);
        float v6823 = (-v891);
        float v6824 = mad(v6819, v1709, v6823);
        float v6825 = (-v892);
        float v6826 = mad(v6820, v1710, v6825);
        float v6827 = mad(v6822, v1718, v890);
        float v6828 = mad(v6824, v1718, v891);
        float v6829 = mad(v6826, v1718, v892);
        uint v6830 = (v6797 << 2u);
        uint v6831 = (v6774 + v6830);
        uint rl_126 = T11.Load(raw_addr(v6831, b11));
        float v6836 = asfloat(rl_126);
        uint v6837 = asuint(v6836);
        bool v6838 = (int(v6837) < 0);
        bool v6839 = (int(v6837) > -1);
        if (v6839)
        {
            {
                uint _p0 = v6837;
                uint _p1 = v6817;
                v6877 = _p0;
                v6878 = _p1;
            }
        }
        else
        {
            uint v6841 = (v329 >> 16u) & 255u;
            bool v6842 = (v6841 == 255u);
            if (v6842)
            {
                {
                    uint _p0 = v6817;
                    uint _p1 = v6837;
                    v6873 = _p0;
                    v6874 = _p1;
                }
            }
            else
            {
                uint v6862 = sz_T11;
                uint v6863 = (v6862 >> 8u);
                uint v6864 = (v6841 << 2u);
                uint v6865 = (v6774 + v6864);
                uint rl_127 = T11.Load(raw_addr(v6865, b11));
                float v6869 = asfloat(rl_127);
                uint v6870 = asuint(v6869);
                {
                    uint _p0 = v6863;
                    uint _p1 = v6870;
                    v6873 = _p0;
                    v6874 = _p1;
                }
            }
            {
                uint _p0 = v6874;
                uint _p1 = v6873;
                v6877 = _p0;
                v6878 = _p1;
            }
        }
        bool v6879 = (int(v6877) < 0);
        if (v6879)
        {
            {
                uint _p0 = 0u;
                uint _p1 = 0u;
                uint _p2 = v6878;
                float _p3 = 0.0f;
                uint _p4 = v6766;
                uint _p5 = v6767;
                uint _p6 = v6768;
                uint _p7 = v6769;
                uint _p8 = v6720;
                uint _p9 = v1531;
                uint _p10 = v1532;
                uint _p11 = v1533;
                uint _p12 = v1534;
                uint _p13 = v1689;
                uint _p14 = 0u;
                v6978 = _p0;
                v6979 = _p1;
                v6980 = _p2;
                v6981 = _p3;
                v6982 = _p4;
                v6983 = _p5;
                v6984 = _p6;
                v6985 = _p7;
                v6986 = _p8;
                v6987 = _p9;
                v6988 = _p10;
                v6989 = _p11;
                v6990 = _p12;
                v6991 = _p13;
                v6992 = _p14;
            }
        }
        else
        {
            uint v6881 = (v6877 * 100u);
            uint3 rl_128 = T3.Load3(raw_addr(v6881, b3));
            float v6890 = asfloat(rl_128.x);
            uint v6891 = asuint(v6890);
            float v6895 = asfloat(rl_128.z);
            uint v6896 = asuint(v6895);
            uint rl_129 = T3.Load(raw_addr(v6881 + 32u, b3));
            float v6900 = asfloat(rl_129);
            uint v6901 = asuint(v6900);
            uint4 rl_130 = T3.Load4(raw_addr(v6881 + 52u, b3));
            float v6907 = asfloat(rl_130.x);
            uint v6908 = asuint(v6907);
            float v6913 = asfloat(rl_130.y);
            uint v6914 = asuint(v6913);
            float v6919 = asfloat(rl_130.z);
            uint v6920 = asuint(v6919);
            float v6925 = asfloat(rl_130.w);
            uint4 rl_131 = T3.Load4(raw_addr(v6881 + 68u, b3));
            float v6930 = asfloat(rl_131.x);
            uint v6931 = asuint(v6930);
            float v6936 = asfloat(rl_131.y);
            uint v6937 = asuint(v6936);
            float v6942 = asfloat(rl_131.z);
            uint v6943 = asuint(v6942);
            float v6948 = asfloat(rl_131.w);
            uint v6949 = asuint(v6948);
            uint4 rl_132 = T3.Load4(raw_addr(v6881 + 84u, b3));
            float v6953 = asfloat(rl_132.x);
            uint v6954 = asuint(v6953);
            float v6959 = asfloat(rl_132.y);
            uint v6960 = asuint(v6959);
            float v6965 = asfloat(rl_132.z);
            uint v6966 = asuint(v6965);
            float v6971 = asfloat(rl_132.w);
            uint v6972 = asuint(v6971);
            uint v6973 = (v6896 | v6891);
            bool v6974 = (v6973 != 0u);
            uint v6975 = select(v6974, 4294967295u, 0u);
            {
                uint _p0 = v6908;
                uint _p1 = v6914;
                uint _p2 = v6920;
                float _p3 = v6925;
                uint _p4 = v6931;
                uint _p5 = v6937;
                uint _p6 = v6943;
                uint _p7 = v6949;
                uint _p8 = v6891;
                uint _p9 = v6954;
                uint _p10 = v6960;
                uint _p11 = v6966;
                uint _p12 = v6972;
                uint _p13 = v6901;
                uint _p14 = v6975;
                v6978 = _p0;
                v6979 = _p1;
                v6980 = _p2;
                v6981 = _p3;
                v6982 = _p4;
                v6983 = _p5;
                v6984 = _p6;
                v6985 = _p7;
                v6986 = _p8;
                v6987 = _p9;
                v6988 = _p10;
                v6989 = _p11;
                v6990 = _p12;
                v6991 = _p13;
                v6992 = _p14;
            }
        }
        bool v6993 = (4294967295u == v6992);
        bool v6994 = (v6986 == 0u);
        bool v6995 = (!v6993);
        bool v6996 = or(v6994, v6995);
        if (v6996)
        {
            {
                uint _p0 = v6986;
                uint _p1 = v1535;
                uint _p2 = v1536;
                uint _p3 = v6721;
                uint _p4 = v1538;
                float _p5 = v6827;
                float _p6 = v6828;
                float _p7 = v6829;
                v7308 = _p0;
                v7309 = _p1;
                v7310 = _p2;
                v7311 = _p3;
                v7312 = _p4;
                v7313 = _p5;
                v7314 = _p6;
                v7315 = _p7;
            }
        }
        else
        {
            uint v6998 = (v6985 & 1048576u);
            bool v6999 = (v6998 == 0u);
            if (v6999)
            {
                uint v7014 = (v6986 & 134217727u);
                uint v7015 = min(v7014, 606782u);
                Texture2D<float4> _th_7018 = ResourceDescriptorHeap[v7015]; float4 tx_7018 = _th_7018.Sample(smp80, float2(v198, v199));
                float v7019 = tx_7018.x;
                float v7020 = tx_7018.y;
                float v7021 = tx_7018.z;
                float v7022 = tx_7018.w;
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = 0u;
                    uint _p3 = 0u;
                    uint _p4 = 0u;
                    float _p5 = v7019;
                    float _p6 = v7020;
                    float _p7 = v7021;
                    float _p8 = v7022;
                    v7024 = _p0;
                    v7025 = _p1;
                    v7026 = _p2;
                    v7027 = _p3;
                    v7028 = _p4;
                    v7029 = _p5;
                    v7030 = _p6;
                    v7031 = _p7;
                    v7032 = _p8;
                }
            }
            else
            {
                uint v7001 = (v6986 & 255u);
                float v7002 = float(v7001);
                uint v7003 = (v6986 >> 8u) & 255u;
                float v7004 = float(v7003);
                uint v7005 = (v6986 >> 16u) & 255u;
                float v7006 = float(v7005);
                uint v7007 = (v6986 >> 24u);
                float v7008 = float(v7007);
                float v7009 = (asfloat(0x3b808081u) * v7002);
                float v7010 = (asfloat(0x3b808081u) * v7004);
                float v7011 = (asfloat(0x3b808081u) * v7006);
                float v7012 = (asfloat(0x3b808081u) * v7008);
                {
                    uint _p0 = v6986;
                    uint _p1 = v1535;
                    uint _p2 = v1536;
                    uint _p3 = v6721;
                    uint _p4 = v1538;
                    float _p5 = v7009;
                    float _p6 = v7010;
                    float _p7 = v7011;
                    float _p8 = v7012;
                    v7024 = _p0;
                    v7025 = _p1;
                    v7026 = _p2;
                    v7027 = _p3;
                    v7028 = _p4;
                    v7029 = _p5;
                    v7030 = _p6;
                    v7031 = _p7;
                    v7032 = _p8;
                }
            }
            uint v7033 = (v6991 >> 24u);
            float v7034 = float(v7033);
            float v7035 = (asfloat(0x3b808081u) * v7032);
            uint v7036 = (v6985 & 4096u);
            bool v7037 = (v7036 != 0u);
            float v7038 = (v7035 * v7034);
            if (v7037)
            {
                {
                    uint _p0 = v7024;
                    uint _p1 = v7025;
                    uint _p2 = v7026;
                    uint _p3 = v7027;
                    uint _p4 = v7028;
                    float _p5 = v6827;
                    float _p6 = v6828;
                    float _p7 = v6829;
                    v7308 = _p0;
                    v7309 = _p1;
                    v7310 = _p2;
                    v7311 = _p3;
                    v7312 = _p4;
                    v7313 = _p5;
                    v7314 = _p6;
                    v7315 = _p7;
                }
            }
            else
            {
                bool v7040 = (v6979 < 16777216u);
                if (v7040)
                {
                    {
                        float _p0 = 0.0f;
                        float _p1 = 0.0f;
                        float _p2 = 0.0f;
                        float _p3 = 0.0f;
                        float _p4 = v7029;
                        float _p5 = v7031;
                        float _p6 = v7030;
                        v7093 = _p0;
                        v7094 = _p1;
                        v7095 = _p2;
                        v7096 = _p3;
                        v7097 = _p4;
                        v7098 = _p5;
                        v7099 = _p6;
                    }
                }
                else
                {
                    uint v7042 = (v6979 & 255u);
                    float v7043 = float(v7042);
                    uint v7044 = (v6979 >> 8u) & 255u;
                    float v7045 = float(v7044);
                    uint v7046 = (v6979 >> 16u) & 255u;
                    float v7047 = float(v7046);
                    uint v7048 = (v6979 >> 24u);
                    float v7049 = float(v7048);
                    bool v7050 = (0.5f > v7030);
                    if (v7050)
                    {
                        uint v7067 = (v6978 & 255u);
                        float v7068 = float(v7067);
                        uint v7069 = (v6978 >> 8u) & 255u;
                        float v7070 = float(v7069);
                        uint v7071 = (v6978 >> 16u) & 255u;
                        float v7072 = float(v7071);
                        float v7073 = (v7030 + v7030);
                        float v7074 = (v7043 - v7068);
                        float v7075 = (v7045 - v7070);
                        float v7076 = (v7047 - v7072);
                        float v7077 = mad(v7074, v7073, v7068);
                        float v7078 = mad(v7075, v7073, v7070);
                        float v7079 = mad(v7076, v7073, v7072);
                        {
                            float _p0 = v7077;
                            float _p1 = v7078;
                            float _p2 = v7079;
                            v7081 = _p0;
                            v7082 = _p1;
                            v7083 = _p2;
                        }
                    }
                    else
                    {
                        uint v7052 = (v6980 >> 16u) & 255u;
                        float v7053 = float(v7052);
                        uint v7054 = (v6980 >> 8u) & 255u;
                        float v7055 = float(v7054);
                        uint v7056 = (v6980 & 255u);
                        float v7057 = float(v7056);
                        float v7058 = (v7030 + -0.5f);
                        float v7059 = (v7058 * 2.0f);
                        float v7060 = (v7053 - v7047);
                        float v7061 = (v7055 - v7045);
                        float v7062 = (v7057 - v7043);
                        float v7063 = mad(v7060, v7059, v7047);
                        float v7064 = mad(v7061, v7059, v7045);
                        float v7065 = mad(v7062, v7059, v7043);
                        {
                            float _p0 = v7065;
                            float _p1 = v7064;
                            float _p2 = v7063;
                            v7081 = _p0;
                            v7082 = _p1;
                            v7083 = _p2;
                        }
                    }
                    float v7084 = (asfloat(0x3b808081u) * v7083);
                    float v7085 = (asfloat(0x3b808081u) * v7049);
                    float v7086 = (asfloat(0x3b808081u) * v7082);
                    float v7087 = (asfloat(0x3b808081u) * v7081);
                    float v7088 = (v7084 * v7085);
                    float v7089 = (v7086 * v7085);
                    float v7090 = (v7087 * v7085);
                    {
                        float _p0 = v7088;
                        float _p1 = v7038;
                        float _p2 = v7089;
                        float _p3 = v7090;
                        float _p4 = v7090;
                        float _p5 = v7088;
                        float _p6 = v7089;
                        v7093 = _p0;
                        v7094 = _p1;
                        v7095 = _p2;
                        v7096 = _p3;
                        v7097 = _p4;
                        v7098 = _p5;
                        v7099 = _p6;
                    }
                }
                bool v7100 = (v6983 < 16777216u);
                bool _run_7165 = false;
                if (v7100)
                {
                    bool v7163 = (v6988 < 16777216u);
                    if (v7163)
                    {
                        {
                            float _p0 = v7038;
                            float _p1 = v7097;
                            float _p2 = v7098;
                            float _p3 = v7099;
                            v7229 = _p0;
                            v7230 = _p1;
                            v7231 = _p2;
                            v7232 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v7093;
                            float _p1 = v7094;
                            float _p2 = v7095;
                            float _p3 = v7096;
                            v7166 = _p0;
                            v7167 = _p1;
                            v7168 = _p2;
                            v7169 = _p3;
                        }
                        _run_7165 = true;
                    }
                }
                else
                {
                    uint v7102 = (v6983 & 255u);
                    float v7103 = float(v7102);
                    uint v7104 = (v6983 >> 8u) & 255u;
                    float v7105 = float(v7104);
                    uint v7106 = (v6983 >> 16u) & 255u;
                    float v7107 = float(v7106);
                    uint v7108 = (v6983 >> 24u);
                    float v7109 = float(v7108);
                    bool v7110 = (0.5f > v7030);
                    if (v7110)
                    {
                        uint v7127 = (v6982 & 255u);
                        float v7128 = float(v7127);
                        uint v7129 = (v6982 >> 8u) & 255u;
                        float v7130 = float(v7129);
                        uint v7131 = (v6982 >> 16u) & 255u;
                        float v7132 = float(v7131);
                        float v7133 = (v7030 + v7030);
                        float v7134 = (v7103 - v7128);
                        float v7135 = (v7105 - v7130);
                        float v7136 = (v7107 - v7132);
                        float v7137 = mad(v7134, v7133, v7128);
                        float v7138 = mad(v7135, v7133, v7130);
                        float v7139 = mad(v7136, v7133, v7132);
                        {
                            float _p0 = v7137;
                            float _p1 = v7138;
                            float _p2 = v7139;
                            v7141 = _p0;
                            v7142 = _p1;
                            v7143 = _p2;
                        }
                    }
                    else
                    {
                        uint v7112 = (v6984 >> 16u) & 255u;
                        float v7113 = float(v7112);
                        uint v7114 = (v6984 >> 8u) & 255u;
                        float v7115 = float(v7114);
                        uint v7116 = (v6984 & 255u);
                        float v7117 = float(v7116);
                        float v7118 = (v7030 + -0.5f);
                        float v7119 = (v7118 * 2.0f);
                        float v7120 = (v7113 - v7107);
                        float v7121 = (v7115 - v7105);
                        float v7122 = (v7117 - v7103);
                        float v7123 = mad(v7120, v7119, v7107);
                        float v7124 = mad(v7121, v7119, v7105);
                        float v7125 = mad(v7122, v7119, v7103);
                        {
                            float _p0 = v7125;
                            float _p1 = v7124;
                            float _p2 = v7123;
                            v7141 = _p0;
                            v7142 = _p1;
                            v7143 = _p2;
                        }
                    }
                    float v7144 = (asfloat(0x3b808081u) * v7109);
                    float v7145 = (asfloat(0x3b808081u) * v7142);
                    float v7146 = (asfloat(0x3b808081u) * v7143);
                    float v7147 = (asfloat(0x3b808081u) * v7141);
                    float v7148 = max(v7094, v7029);
                    float v7149 = (v7144 * v7029);
                    float v7150 = (-v7144);
                    float v7151 = mad(v7150, v7029, 1.0f);
                    float v7152 = min(v7148, v7038);
                    float v7153 = (v7146 * v7149);
                    float v7154 = (v7145 * v7149);
                    float v7155 = (v7149 * v7147);
                    float v7156 = mad(v7151, v7093, v7153);
                    float v7157 = mad(v7151, v7095, v7154);
                    float v7158 = mad(v7151, v7096, v7155);
                    bool v7159 = (v6988 < 16777216u);
                    if (v7159)
                    {
                        {
                            float _p0 = v7152;
                            float _p1 = v7158;
                            float _p2 = v7156;
                            float _p3 = v7157;
                            v7229 = _p0;
                            v7230 = _p1;
                            v7231 = _p2;
                            v7232 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v7156;
                            float _p1 = v7152;
                            float _p2 = v7157;
                            float _p3 = v7158;
                            v7166 = _p0;
                            v7167 = _p1;
                            v7168 = _p2;
                            v7169 = _p3;
                        }
                        _run_7165 = true;
                    }
                }
                if (_run_7165)
                {
                    uint v7170 = (v6988 & 255u);
                    float v7171 = float(v7170);
                    uint v7172 = (v6988 >> 8u) & 255u;
                    float v7173 = float(v7172);
                    uint v7174 = (v6988 >> 16u) & 255u;
                    float v7175 = float(v7174);
                    uint v7176 = (v6988 >> 24u);
                    float v7177 = float(v7176);
                    bool v7178 = (0.5f > v7030);
                    if (v7178)
                    {
                        uint v7195 = (v6987 & 255u);
                        float v7196 = float(v7195);
                        uint v7197 = (v6987 >> 8u) & 255u;
                        float v7198 = float(v7197);
                        uint v7199 = (v6987 >> 16u) & 255u;
                        float v7200 = float(v7199);
                        float v7201 = (v7030 + v7030);
                        float v7202 = (v7171 - v7196);
                        float v7203 = (v7173 - v7198);
                        float v7204 = (v7175 - v7200);
                        float v7205 = mad(v7202, v7201, v7196);
                        float v7206 = mad(v7203, v7201, v7198);
                        float v7207 = mad(v7204, v7201, v7200);
                        {
                            float _p0 = v7207;
                            float _p1 = v7206;
                            float _p2 = v7205;
                            v7209 = _p0;
                            v7210 = _p1;
                            v7211 = _p2;
                        }
                    }
                    else
                    {
                        uint v7180 = (v6989 >> 16u) & 255u;
                        float v7181 = float(v7180);
                        uint v7182 = (v6989 >> 8u) & 255u;
                        float v7183 = float(v7182);
                        uint v7184 = (v6989 & 255u);
                        float v7185 = float(v7184);
                        float v7186 = (v7030 + -0.5f);
                        float v7187 = (v7186 * 2.0f);
                        float v7188 = (v7181 - v7175);
                        float v7189 = (v7183 - v7173);
                        float v7190 = (v7185 - v7171);
                        float v7191 = mad(v7188, v7187, v7175);
                        float v7192 = mad(v7189, v7187, v7173);
                        float v7193 = mad(v7190, v7187, v7171);
                        {
                            float _p0 = v7191;
                            float _p1 = v7192;
                            float _p2 = v7193;
                            v7209 = _p0;
                            v7210 = _p1;
                            v7211 = _p2;
                        }
                    }
                    float v7212 = (asfloat(0x3b808081u) * v7177);
                    float v7213 = (asfloat(0x3b808081u) * v7211);
                    float v7214 = (asfloat(0x3b808081u) * v7210);
                    float v7215 = (asfloat(0x3b808081u) * v7209);
                    float v7216 = (v7212 * v7031);
                    float v7217 = (-v7212);
                    float v7218 = mad(v7217, v7031, 1.0f);
                    float v7219 = (v7216 * v7213);
                    float v7220 = (v7214 * v7216);
                    float v7221 = (v7215 * v7216);
                    float v7222 = max(v7167, v7031);
                    float v7223 = mad(v7218, v7169, v7219);
                    float v7224 = mad(v7218, v7168, v7220);
                    float v7225 = mad(v7218, v7166, v7221);
                    float v7226 = min(v7222, v7038);
                    {
                        float _p0 = v7226;
                        float _p1 = v7223;
                        float _p2 = v7225;
                        float _p3 = v7224;
                        v7229 = _p0;
                        v7230 = _p1;
                        v7231 = _p2;
                        v7232 = _p3;
                    }
                }
                bool v7233 = (v6981 == 1.0f);
                if (v7233)
                {
                    {
                        float _p0 = v7230;
                        float _p1 = v7231;
                        float _p2 = v7232;
                        v7280 = _p0;
                        v7281 = _p1;
                        v7282 = _p2;
                    }
                }
                else
                {
                    float v7235 = max(v7232, v7231);
                    float v7236 = min(v7232, v7231);
                    bool v7237 = (v7232 < v7231);
                    float v7238 = min(v7230, v7235);
                    float v7239 = max(v7230, v7235);
                    float v7240 = select(v7237, -1.0f, 0.0f);
                    float v7241 = select(v7237, asfloat(0x3f2aaaabu), asfloat(0xbeaaaaabu));
                    float v7242 = min(v7238, v7236);
                    bool v7243 = (v7230 < v7235);
                    float v7244 = (v7238 - v7236);
                    float v7245 = (v7239 - v7242);
                    float v7246 = select(v7243, v7241, v7240);
                    float v7247 = (asfloat(0x2edbe6ffu) + v7239);
                    float v7248 = mad(asfloat(0x40c00000u), v7245, asfloat(0x2edbe6ffu));
                    float v7249 = (1.0f / v7247);
                    float v7250 = (1.0f / v7248);
                    float v7251 = (v7245 * v7249);
                    bool v7252 = (v7245 == 0.0f);
                    float v7253 = select(v7252, 0.0f, v7251);
                    float v7254 = mad(v7244, v7250, v7246);
                    float v7255 = (v6981 * v7253);
                    float v7256 = abs(v7254);
                    float v7257 = mad(v7256, asfloat(0x40c00000u), -3.0f);
                    float v7258 = mad(asfloat(0x40c00000u), v7256, -2.0f);
                    float v7259 = mad(asfloat(0x40c00000u), v7256, -4.0f);
                    float v7260 = abs(v7257);
                    float v7261 = (v7260 + -1.0f);
                    float v7262 = saturate(v7261);
                    float v7263 = abs(v7258);
                    float v7264 = (2.0f - v7263);
                    float v7265 = saturate(v7264);
                    float v7266 = abs(v7259);
                    float v7267 = (2.0f - v7266);
                    float v7268 = saturate(v7267);
                    float v7269 = (-1.0f + v7262);
                    float v7270 = (-1.0f + v7265);
                    float v7271 = (-1.0f + v7268);
                    float v7272 = mad(v7269, v7255, 1.0f);
                    float v7273 = mad(v7270, v7255, 1.0f);
                    float v7274 = mad(v7271, v7255, 1.0f);
                    float v7275 = (v7272 * v7239);
                    float v7276 = (v7273 * v7239);
                    float v7277 = (v7274 * v7239);
                    {
                        float _p0 = v7275;
                        float _p1 = v7277;
                        float _p2 = v7276;
                        v7280 = _p0;
                        v7281 = _p1;
                        v7282 = _p2;
                    }
                }
                uint v7283 = (v6990 >> 8u) & 255u;
                float v7284 = float(v7283);
                uint v7285 = (v6985 & 65536u);
                bool v7286 = (v7285 == 0u);
                float v7287 = (asfloat(0x3b808081u) * v7284);
                float v7288 = mad(asfloat(0xbb808081u), v7284, 1.0f);
                float v7289 = mad(v7287, v6827, v7288);
                float v7290 = mad(v7287, v6828, v7288);
                float v7291 = mad(v7287, v6829, v7288);
                float v7292 = (v7280 * v7289);
                float v7293 = (v7282 * v7290);
                float v7294 = (v7281 * v7291);
                float v7295 = (v7292 * v7229);
                float v7296 = (v7293 * v7229);
                float v7297 = (v7294 * v7229);
                float v7298 = (1.0f - v7229);
                float v7299 = select(v7286, v7295, v7292);
                float v7300 = mad(v7298, v6827, v7299);
                float v7301 = select(v7286, v7296, v7293);
                float v7302 = mad(v7298, v6828, v7301);
                float v7303 = select(v7286, v7297, v7294);
                float v7304 = mad(v7298, v6829, v7303);
                {
                    uint _p0 = v7024;
                    uint _p1 = v7025;
                    uint _p2 = v7026;
                    uint _p3 = v7027;
                    uint _p4 = v7028;
                    float _p5 = v7300;
                    float _p6 = v7302;
                    float _p7 = v7304;
                    v7308 = _p0;
                    v7309 = _p1;
                    v7310 = _p2;
                    v7311 = _p3;
                    v7312 = _p4;
                    v7313 = _p5;
                    v7314 = _p6;
                    v7315 = _p7;
                }
            }
        }
        if (v6838)
        {
            uint v7318 = (v329 >> 16u) & 255u;
            bool v7319 = (v7318 == 255u);
            if (v7319)
            {
                {
                    uint _p0 = v6978;
                    uint _p1 = v6979;
                    uint _p2 = v6980;
                    float _p3 = v6981;
                    uint _p4 = v6837;
                    v7350 = _p0;
                    v7351 = _p1;
                    v7352 = _p2;
                    v7353 = _p3;
                    v7354 = _p4;
                }
            }
            else
            {
                uint v7339 = sz_T11;
                uint v7340 = (v7339 >> 8u);
                uint v7341 = (v7318 << 2u);
                uint v7342 = (v6774 + v7341);
                uint rl_133 = T11.Load(raw_addr(v7342, b11));
                float v7346 = asfloat(rl_133);
                uint v7347 = asuint(v7346);
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = v7340;
                    float _p3 = 0.0f;
                    uint _p4 = v7347;
                    v7350 = _p0;
                    v7351 = _p1;
                    v7352 = _p2;
                    v7353 = _p3;
                    v7354 = _p4;
                }
            }
            {
                uint _p0 = v7354;
                uint _p1 = v7350;
                uint _p2 = v7351;
                uint _p3 = v7352;
                float _p4 = v7353;
                v7356 = _p0;
                v7357 = _p1;
                v7358 = _p2;
                v7359 = _p3;
                v7360 = _p4;
            }
        }
        else
        {
            {
                uint _p0 = v6837;
                uint _p1 = v6978;
                uint _p2 = v6979;
                uint _p3 = v6980;
                float _p4 = v6981;
                v7356 = _p0;
                v7357 = _p1;
                v7358 = _p2;
                v7359 = _p3;
                v7360 = _p4;
            }
        }
        bool v7361 = (int(v7356) < 0);
        if (v7361)
        {
            {
                uint _p0 = v7357;
                uint _p1 = v7358;
                uint _p2 = v7359;
                float _p3 = v7360;
                uint _p4 = v6982;
                uint _p5 = v6983;
                uint _p6 = v6984;
                uint _p7 = v6985;
                uint _p8 = v7308;
                uint _p9 = v6987;
                uint _p10 = v6988;
                uint _p11 = v6989;
                uint _p12 = v6990;
                uint _p13 = v6991;
                uint _p14 = 0u;
                v7461 = _p0;
                v7462 = _p1;
                v7463 = _p2;
                v7464 = _p3;
                v7465 = _p4;
                v7466 = _p5;
                v7467 = _p6;
                v7468 = _p7;
                v7469 = _p8;
                v7470 = _p9;
                v7471 = _p10;
                v7472 = _p11;
                v7473 = _p12;
                v7474 = _p13;
                v7475 = _p14;
            }
        }
        else
        {
            uint v7363 = (v7356 + 1u);
            uint v7364 = (v7363 * 100u);
            uint3 rl_134 = T3.Load3(raw_addr(v7364, b3));
            float v7373 = asfloat(rl_134.x);
            uint v7374 = asuint(v7373);
            float v7378 = asfloat(rl_134.z);
            uint v7379 = asuint(v7378);
            uint rl_135 = T3.Load(raw_addr(v7364 + 32u, b3));
            float v7383 = asfloat(rl_135);
            uint v7384 = asuint(v7383);
            uint4 rl_136 = T3.Load4(raw_addr(v7364 + 52u, b3));
            float v7390 = asfloat(rl_136.x);
            uint v7391 = asuint(v7390);
            float v7396 = asfloat(rl_136.y);
            uint v7397 = asuint(v7396);
            float v7402 = asfloat(rl_136.z);
            uint v7403 = asuint(v7402);
            float v7408 = asfloat(rl_136.w);
            uint4 rl_137 = T3.Load4(raw_addr(v7364 + 68u, b3));
            float v7413 = asfloat(rl_137.x);
            uint v7414 = asuint(v7413);
            float v7419 = asfloat(rl_137.y);
            uint v7420 = asuint(v7419);
            float v7425 = asfloat(rl_137.z);
            uint v7426 = asuint(v7425);
            float v7431 = asfloat(rl_137.w);
            uint v7432 = asuint(v7431);
            uint4 rl_138 = T3.Load4(raw_addr(v7364 + 84u, b3));
            float v7436 = asfloat(rl_138.x);
            uint v7437 = asuint(v7436);
            float v7442 = asfloat(rl_138.y);
            uint v7443 = asuint(v7442);
            float v7448 = asfloat(rl_138.z);
            uint v7449 = asuint(v7448);
            float v7454 = asfloat(rl_138.w);
            uint v7455 = asuint(v7454);
            uint v7456 = (v7379 | v7374);
            bool v7457 = (v7456 != 0u);
            uint v7458 = select(v7457, 4294967295u, 0u);
            {
                uint _p0 = v7391;
                uint _p1 = v7397;
                uint _p2 = v7403;
                float _p3 = v7408;
                uint _p4 = v7414;
                uint _p5 = v7420;
                uint _p6 = v7426;
                uint _p7 = v7432;
                uint _p8 = v7374;
                uint _p9 = v7437;
                uint _p10 = v7443;
                uint _p11 = v7449;
                uint _p12 = v7455;
                uint _p13 = v7384;
                uint _p14 = v7458;
                v7461 = _p0;
                v7462 = _p1;
                v7463 = _p2;
                v7464 = _p3;
                v7465 = _p4;
                v7466 = _p5;
                v7467 = _p6;
                v7468 = _p7;
                v7469 = _p8;
                v7470 = _p9;
                v7471 = _p10;
                v7472 = _p11;
                v7473 = _p12;
                v7474 = _p13;
                v7475 = _p14;
            }
        }
        bool v7476 = (4294967295u == v7475);
        bool v7477 = (v7469 == 0u);
        bool v7478 = (!v7476);
        bool v7479 = or(v7477, v7478);
        if (v7479)
        {
            {
                uint _p0 = v7309;
                uint _p1 = v7310;
                uint _p2 = v7311;
                uint _p3 = v7312;
                float _p4 = v7313;
                float _p5 = v7314;
                float _p6 = v7315;
                v7790 = _p0;
                v7791 = _p1;
                v7792 = _p2;
                v7793 = _p3;
                v7794 = _p4;
                v7795 = _p5;
                v7796 = _p6;
            }
        }
        else
        {
            uint v7481 = (v7468 & 1048576u);
            bool v7482 = (v7481 == 0u);
            if (v7482)
            {
                uint v7497 = (v7469 & 134217727u);
                uint v7498 = min(v7497, 606782u);
                Texture2D<float4> _th_7501 = ResourceDescriptorHeap[v7498]; float4 tx_7501 = _th_7501.Sample(smp80, float2(v200, v201));
                float v7502 = tx_7501.x;
                float v7503 = tx_7501.y;
                float v7504 = tx_7501.z;
                float v7505 = tx_7501.w;
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = 0u;
                    uint _p3 = 0u;
                    float _p4 = v7502;
                    float _p5 = v7503;
                    float _p6 = v7504;
                    float _p7 = v7505;
                    v7507 = _p0;
                    v7508 = _p1;
                    v7509 = _p2;
                    v7510 = _p3;
                    v7511 = _p4;
                    v7512 = _p5;
                    v7513 = _p6;
                    v7514 = _p7;
                }
            }
            else
            {
                uint v7484 = (v7469 & 255u);
                float v7485 = float(v7484);
                uint v7486 = (v7469 >> 8u) & 255u;
                float v7487 = float(v7486);
                uint v7488 = (v7469 >> 16u) & 255u;
                float v7489 = float(v7488);
                uint v7490 = (v7469 >> 24u);
                float v7491 = float(v7490);
                float v7492 = (asfloat(0x3b808081u) * v7485);
                float v7493 = (asfloat(0x3b808081u) * v7487);
                float v7494 = (asfloat(0x3b808081u) * v7489);
                float v7495 = (asfloat(0x3b808081u) * v7491);
                {
                    uint _p0 = v7309;
                    uint _p1 = v7310;
                    uint _p2 = v7311;
                    uint _p3 = v7312;
                    float _p4 = v7492;
                    float _p5 = v7493;
                    float _p6 = v7494;
                    float _p7 = v7495;
                    v7507 = _p0;
                    v7508 = _p1;
                    v7509 = _p2;
                    v7510 = _p3;
                    v7511 = _p4;
                    v7512 = _p5;
                    v7513 = _p6;
                    v7514 = _p7;
                }
            }
            uint v7515 = (v7474 >> 24u);
            float v7516 = float(v7515);
            float v7517 = (asfloat(0x3b808081u) * v7514);
            uint v7518 = (v7468 & 4096u);
            bool v7519 = (v7518 != 0u);
            float v7520 = (v7517 * v7516);
            if (v7519)
            {
                {
                    uint _p0 = v7507;
                    uint _p1 = v7508;
                    uint _p2 = v7509;
                    uint _p3 = v7510;
                    float _p4 = v7313;
                    float _p5 = v7314;
                    float _p6 = v7315;
                    v7790 = _p0;
                    v7791 = _p1;
                    v7792 = _p2;
                    v7793 = _p3;
                    v7794 = _p4;
                    v7795 = _p5;
                    v7796 = _p6;
                }
            }
            else
            {
                bool v7522 = (v7462 < 16777216u);
                if (v7522)
                {
                    {
                        float _p0 = 0.0f;
                        float _p1 = 0.0f;
                        float _p2 = 0.0f;
                        float _p3 = 0.0f;
                        float _p4 = v7511;
                        float _p5 = v7513;
                        float _p6 = v7512;
                        v7575 = _p0;
                        v7576 = _p1;
                        v7577 = _p2;
                        v7578 = _p3;
                        v7579 = _p4;
                        v7580 = _p5;
                        v7581 = _p6;
                    }
                }
                else
                {
                    uint v7524 = (v7462 & 255u);
                    float v7525 = float(v7524);
                    uint v7526 = (v7462 >> 8u) & 255u;
                    float v7527 = float(v7526);
                    uint v7528 = (v7462 >> 16u) & 255u;
                    float v7529 = float(v7528);
                    uint v7530 = (v7462 >> 24u);
                    float v7531 = float(v7530);
                    bool v7532 = (0.5f > v7512);
                    if (v7532)
                    {
                        uint v7549 = (v7461 & 255u);
                        float v7550 = float(v7549);
                        uint v7551 = (v7461 >> 8u) & 255u;
                        float v7552 = float(v7551);
                        uint v7553 = (v7461 >> 16u) & 255u;
                        float v7554 = float(v7553);
                        float v7555 = (v7512 + v7512);
                        float v7556 = (v7525 - v7550);
                        float v7557 = (v7527 - v7552);
                        float v7558 = (v7529 - v7554);
                        float v7559 = mad(v7556, v7555, v7550);
                        float v7560 = mad(v7557, v7555, v7552);
                        float v7561 = mad(v7558, v7555, v7554);
                        {
                            float _p0 = v7559;
                            float _p1 = v7560;
                            float _p2 = v7561;
                            v7563 = _p0;
                            v7564 = _p1;
                            v7565 = _p2;
                        }
                    }
                    else
                    {
                        uint v7534 = (v7463 >> 16u) & 255u;
                        float v7535 = float(v7534);
                        uint v7536 = (v7463 >> 8u) & 255u;
                        float v7537 = float(v7536);
                        uint v7538 = (v7463 & 255u);
                        float v7539 = float(v7538);
                        float v7540 = (v7512 + -0.5f);
                        float v7541 = (v7540 * 2.0f);
                        float v7542 = (v7535 - v7529);
                        float v7543 = (v7537 - v7527);
                        float v7544 = (v7539 - v7525);
                        float v7545 = mad(v7542, v7541, v7529);
                        float v7546 = mad(v7543, v7541, v7527);
                        float v7547 = mad(v7544, v7541, v7525);
                        {
                            float _p0 = v7547;
                            float _p1 = v7546;
                            float _p2 = v7545;
                            v7563 = _p0;
                            v7564 = _p1;
                            v7565 = _p2;
                        }
                    }
                    float v7566 = (asfloat(0x3b808081u) * v7565);
                    float v7567 = (asfloat(0x3b808081u) * v7531);
                    float v7568 = (asfloat(0x3b808081u) * v7564);
                    float v7569 = (asfloat(0x3b808081u) * v7563);
                    float v7570 = (v7566 * v7567);
                    float v7571 = (v7568 * v7567);
                    float v7572 = (v7569 * v7567);
                    {
                        float _p0 = v7570;
                        float _p1 = v7520;
                        float _p2 = v7571;
                        float _p3 = v7572;
                        float _p4 = v7572;
                        float _p5 = v7570;
                        float _p6 = v7571;
                        v7575 = _p0;
                        v7576 = _p1;
                        v7577 = _p2;
                        v7578 = _p3;
                        v7579 = _p4;
                        v7580 = _p5;
                        v7581 = _p6;
                    }
                }
                bool v7582 = (v7466 < 16777216u);
                bool _run_7647 = false;
                if (v7582)
                {
                    bool v7645 = (v7471 < 16777216u);
                    if (v7645)
                    {
                        {
                            float _p0 = v7520;
                            float _p1 = v7579;
                            float _p2 = v7580;
                            float _p3 = v7581;
                            v7711 = _p0;
                            v7712 = _p1;
                            v7713 = _p2;
                            v7714 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v7575;
                            float _p1 = v7576;
                            float _p2 = v7577;
                            float _p3 = v7578;
                            v7648 = _p0;
                            v7649 = _p1;
                            v7650 = _p2;
                            v7651 = _p3;
                        }
                        _run_7647 = true;
                    }
                }
                else
                {
                    uint v7584 = (v7466 & 255u);
                    float v7585 = float(v7584);
                    uint v7586 = (v7466 >> 8u) & 255u;
                    float v7587 = float(v7586);
                    uint v7588 = (v7466 >> 16u) & 255u;
                    float v7589 = float(v7588);
                    uint v7590 = (v7466 >> 24u);
                    float v7591 = float(v7590);
                    bool v7592 = (0.5f > v7512);
                    if (v7592)
                    {
                        uint v7609 = (v7465 & 255u);
                        float v7610 = float(v7609);
                        uint v7611 = (v7465 >> 8u) & 255u;
                        float v7612 = float(v7611);
                        uint v7613 = (v7465 >> 16u) & 255u;
                        float v7614 = float(v7613);
                        float v7615 = (v7512 + v7512);
                        float v7616 = (v7585 - v7610);
                        float v7617 = (v7587 - v7612);
                        float v7618 = (v7589 - v7614);
                        float v7619 = mad(v7616, v7615, v7610);
                        float v7620 = mad(v7617, v7615, v7612);
                        float v7621 = mad(v7618, v7615, v7614);
                        {
                            float _p0 = v7619;
                            float _p1 = v7620;
                            float _p2 = v7621;
                            v7623 = _p0;
                            v7624 = _p1;
                            v7625 = _p2;
                        }
                    }
                    else
                    {
                        uint v7594 = (v7467 >> 16u) & 255u;
                        float v7595 = float(v7594);
                        uint v7596 = (v7467 >> 8u) & 255u;
                        float v7597 = float(v7596);
                        uint v7598 = (v7467 & 255u);
                        float v7599 = float(v7598);
                        float v7600 = (v7512 + -0.5f);
                        float v7601 = (v7600 * 2.0f);
                        float v7602 = (v7595 - v7589);
                        float v7603 = (v7597 - v7587);
                        float v7604 = (v7599 - v7585);
                        float v7605 = mad(v7602, v7601, v7589);
                        float v7606 = mad(v7603, v7601, v7587);
                        float v7607 = mad(v7604, v7601, v7585);
                        {
                            float _p0 = v7607;
                            float _p1 = v7606;
                            float _p2 = v7605;
                            v7623 = _p0;
                            v7624 = _p1;
                            v7625 = _p2;
                        }
                    }
                    float v7626 = (asfloat(0x3b808081u) * v7591);
                    float v7627 = (asfloat(0x3b808081u) * v7624);
                    float v7628 = (asfloat(0x3b808081u) * v7625);
                    float v7629 = (asfloat(0x3b808081u) * v7623);
                    float v7630 = max(v7576, v7511);
                    float v7631 = (v7626 * v7511);
                    float v7632 = (-v7626);
                    float v7633 = mad(v7632, v7511, 1.0f);
                    float v7634 = min(v7630, v7520);
                    float v7635 = (v7628 * v7631);
                    float v7636 = (v7627 * v7631);
                    float v7637 = (v7631 * v7629);
                    float v7638 = mad(v7633, v7575, v7635);
                    float v7639 = mad(v7633, v7577, v7636);
                    float v7640 = mad(v7633, v7578, v7637);
                    bool v7641 = (v7471 < 16777216u);
                    if (v7641)
                    {
                        {
                            float _p0 = v7634;
                            float _p1 = v7640;
                            float _p2 = v7638;
                            float _p3 = v7639;
                            v7711 = _p0;
                            v7712 = _p1;
                            v7713 = _p2;
                            v7714 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v7638;
                            float _p1 = v7634;
                            float _p2 = v7639;
                            float _p3 = v7640;
                            v7648 = _p0;
                            v7649 = _p1;
                            v7650 = _p2;
                            v7651 = _p3;
                        }
                        _run_7647 = true;
                    }
                }
                if (_run_7647)
                {
                    uint v7652 = (v7471 & 255u);
                    float v7653 = float(v7652);
                    uint v7654 = (v7471 >> 8u) & 255u;
                    float v7655 = float(v7654);
                    uint v7656 = (v7471 >> 16u) & 255u;
                    float v7657 = float(v7656);
                    uint v7658 = (v7471 >> 24u);
                    float v7659 = float(v7658);
                    bool v7660 = (0.5f > v7512);
                    if (v7660)
                    {
                        uint v7677 = (v7470 & 255u);
                        float v7678 = float(v7677);
                        uint v7679 = (v7470 >> 8u) & 255u;
                        float v7680 = float(v7679);
                        uint v7681 = (v7470 >> 16u) & 255u;
                        float v7682 = float(v7681);
                        float v7683 = (v7512 + v7512);
                        float v7684 = (v7653 - v7678);
                        float v7685 = (v7655 - v7680);
                        float v7686 = (v7657 - v7682);
                        float v7687 = mad(v7684, v7683, v7678);
                        float v7688 = mad(v7685, v7683, v7680);
                        float v7689 = mad(v7686, v7683, v7682);
                        {
                            float _p0 = v7689;
                            float _p1 = v7688;
                            float _p2 = v7687;
                            v7691 = _p0;
                            v7692 = _p1;
                            v7693 = _p2;
                        }
                    }
                    else
                    {
                        uint v7662 = (v7472 >> 16u) & 255u;
                        float v7663 = float(v7662);
                        uint v7664 = (v7472 >> 8u) & 255u;
                        float v7665 = float(v7664);
                        uint v7666 = (v7472 & 255u);
                        float v7667 = float(v7666);
                        float v7668 = (v7512 + -0.5f);
                        float v7669 = (v7668 * 2.0f);
                        float v7670 = (v7663 - v7657);
                        float v7671 = (v7665 - v7655);
                        float v7672 = (v7667 - v7653);
                        float v7673 = mad(v7670, v7669, v7657);
                        float v7674 = mad(v7671, v7669, v7655);
                        float v7675 = mad(v7672, v7669, v7653);
                        {
                            float _p0 = v7673;
                            float _p1 = v7674;
                            float _p2 = v7675;
                            v7691 = _p0;
                            v7692 = _p1;
                            v7693 = _p2;
                        }
                    }
                    float v7694 = (asfloat(0x3b808081u) * v7659);
                    float v7695 = (asfloat(0x3b808081u) * v7693);
                    float v7696 = (asfloat(0x3b808081u) * v7692);
                    float v7697 = (asfloat(0x3b808081u) * v7691);
                    float v7698 = (v7694 * v7513);
                    float v7699 = (-v7694);
                    float v7700 = mad(v7699, v7513, 1.0f);
                    float v7701 = (v7698 * v7695);
                    float v7702 = (v7696 * v7698);
                    float v7703 = (v7697 * v7698);
                    float v7704 = max(v7649, v7513);
                    float v7705 = mad(v7700, v7651, v7701);
                    float v7706 = mad(v7700, v7650, v7702);
                    float v7707 = mad(v7700, v7648, v7703);
                    float v7708 = min(v7704, v7520);
                    {
                        float _p0 = v7708;
                        float _p1 = v7705;
                        float _p2 = v7707;
                        float _p3 = v7706;
                        v7711 = _p0;
                        v7712 = _p1;
                        v7713 = _p2;
                        v7714 = _p3;
                    }
                }
                bool v7715 = (v7464 == 1.0f);
                if (v7715)
                {
                    {
                        float _p0 = v7712;
                        float _p1 = v7713;
                        float _p2 = v7714;
                        v7762 = _p0;
                        v7763 = _p1;
                        v7764 = _p2;
                    }
                }
                else
                {
                    float v7717 = max(v7714, v7713);
                    float v7718 = min(v7714, v7713);
                    bool v7719 = (v7714 < v7713);
                    float v7720 = min(v7712, v7717);
                    float v7721 = max(v7712, v7717);
                    float v7722 = select(v7719, -1.0f, 0.0f);
                    float v7723 = select(v7719, asfloat(0x3f2aaaabu), asfloat(0xbeaaaaabu));
                    float v7724 = min(v7720, v7718);
                    bool v7725 = (v7712 < v7717);
                    float v7726 = (v7720 - v7718);
                    float v7727 = (v7721 - v7724);
                    float v7728 = select(v7725, v7723, v7722);
                    float v7729 = (asfloat(0x2edbe6ffu) + v7721);
                    float v7730 = mad(asfloat(0x40c00000u), v7727, asfloat(0x2edbe6ffu));
                    float v7731 = (1.0f / v7729);
                    float v7732 = (1.0f / v7730);
                    float v7733 = (v7727 * v7731);
                    bool v7734 = (v7727 == 0.0f);
                    float v7735 = select(v7734, 0.0f, v7733);
                    float v7736 = mad(v7726, v7732, v7728);
                    float v7737 = (v7464 * v7735);
                    float v7738 = abs(v7736);
                    float v7739 = mad(v7738, asfloat(0x40c00000u), -3.0f);
                    float v7740 = mad(asfloat(0x40c00000u), v7738, -2.0f);
                    float v7741 = mad(asfloat(0x40c00000u), v7738, -4.0f);
                    float v7742 = abs(v7739);
                    float v7743 = (v7742 + -1.0f);
                    float v7744 = saturate(v7743);
                    float v7745 = abs(v7740);
                    float v7746 = (2.0f - v7745);
                    float v7747 = saturate(v7746);
                    float v7748 = abs(v7741);
                    float v7749 = (2.0f - v7748);
                    float v7750 = saturate(v7749);
                    float v7751 = (-1.0f + v7744);
                    float v7752 = (-1.0f + v7747);
                    float v7753 = (-1.0f + v7750);
                    float v7754 = mad(v7751, v7737, 1.0f);
                    float v7755 = mad(v7752, v7737, 1.0f);
                    float v7756 = mad(v7753, v7737, 1.0f);
                    float v7757 = (v7754 * v7721);
                    float v7758 = (v7755 * v7721);
                    float v7759 = (v7756 * v7721);
                    {
                        float _p0 = v7757;
                        float _p1 = v7759;
                        float _p2 = v7758;
                        v7762 = _p0;
                        v7763 = _p1;
                        v7764 = _p2;
                    }
                }
                uint v7765 = (v7473 >> 8u) & 255u;
                float v7766 = float(v7765);
                uint v7767 = (v7468 & 65536u);
                bool v7768 = (v7767 == 0u);
                float v7769 = (asfloat(0x3b808081u) * v7766);
                float v7770 = mad(asfloat(0xbb808081u), v7766, 1.0f);
                float v7771 = mad(v7769, v7313, v7770);
                float v7772 = mad(v7769, v7314, v7770);
                float v7773 = mad(v7769, v7315, v7770);
                float v7774 = (v7762 * v7771);
                float v7775 = (v7764 * v7772);
                float v7776 = (v7763 * v7773);
                float v7777 = (v7774 * v7711);
                float v7778 = (v7775 * v7711);
                float v7779 = (v7776 * v7711);
                float v7780 = (1.0f - v7711);
                float v7781 = select(v7768, v7777, v7774);
                float v7782 = mad(v7780, v7313, v7781);
                float v7783 = select(v7768, v7778, v7775);
                float v7784 = mad(v7780, v7314, v7783);
                float v7785 = select(v7768, v7779, v7776);
                float v7786 = mad(v7780, v7315, v7785);
                {
                    uint _p0 = v7507;
                    uint _p1 = v7508;
                    uint _p2 = v7509;
                    uint _p3 = v7510;
                    float _p4 = v7782;
                    float _p5 = v7784;
                    float _p6 = v7786;
                    v7790 = _p0;
                    v7791 = _p1;
                    v7792 = _p2;
                    v7793 = _p3;
                    v7794 = _p4;
                    v7795 = _p5;
                    v7796 = _p6;
                }
            }
        }
        if (v6838)
        {
            uint v7799 = (v329 >> 16u) & 255u;
            bool v7800 = (v7799 == 255u);
            if (v7800)
            {
                {
                    uint _p0 = v6774;
                    uint _p1 = v7461;
                    uint _p2 = v7462;
                    uint _p3 = v7463;
                    float _p4 = v7464;
                    uint _p5 = v6837;
                    v7831 = _p0;
                    v7832 = _p1;
                    v7833 = _p2;
                    v7834 = _p3;
                    v7835 = _p4;
                    v7836 = _p5;
                }
            }
            else
            {
                uint v7820 = sz_T11;
                uint v7821 = (v7820 >> 8u);
                uint v7822 = (v7799 << 2u);
                uint v7823 = (v6774 + v7822);
                uint rl_139 = T11.Load(raw_addr(v7823, b11));
                float v7827 = asfloat(rl_139);
                uint v7828 = asuint(v7827);
                {
                    uint _p0 = v7823;
                    uint _p1 = 0u;
                    uint _p2 = 0u;
                    uint _p3 = v7821;
                    float _p4 = 0.0f;
                    uint _p5 = v7828;
                    v7831 = _p0;
                    v7832 = _p1;
                    v7833 = _p2;
                    v7834 = _p3;
                    v7835 = _p4;
                    v7836 = _p5;
                }
            }
            {
                uint _p0 = v7831;
                uint _p1 = v7832;
                uint _p2 = v7833;
                uint _p3 = v7834;
                float _p4 = v7835;
                uint _p5 = v7836;
                v7838 = _p0;
                v7839 = _p1;
                v7840 = _p2;
                v7841 = _p3;
                v7842 = _p4;
                v7843 = _p5;
            }
        }
        else
        {
            {
                uint _p0 = v6774;
                uint _p1 = v7461;
                uint _p2 = v7462;
                uint _p3 = v7463;
                float _p4 = v7464;
                uint _p5 = v6837;
                v7838 = _p0;
                v7839 = _p1;
                v7840 = _p2;
                v7841 = _p3;
                v7842 = _p4;
                v7843 = _p5;
            }
        }
        bool v7844 = (int(v7843) < 0);
        if (v7844)
        {
            {
                uint _p0 = 0u;
                uint _p1 = v7838;
                uint _p2 = v7839;
                uint _p3 = v7840;
                uint _p4 = v7841;
                float _p5 = v7842;
                uint _p6 = v7465;
                uint _p7 = v7466;
                uint _p8 = v7467;
                uint _p9 = v7468;
                uint _p10 = v7470;
                uint _p11 = v7471;
                uint _p12 = v7472;
                uint _p13 = v7790;
                uint _p14 = v7791;
                uint _p15 = v7792;
                uint _p16 = v7793;
                uint _p17 = 0u;
                v7956 = _p0;
                v7957 = _p1;
                v7958 = _p2;
                v7959 = _p3;
                v7960 = _p4;
                v7961 = _p5;
                v7962 = _p6;
                v7963 = _p7;
                v7964 = _p8;
                v7965 = _p9;
                v7966 = _p10;
                v7967 = _p11;
                v7968 = _p12;
                v7969 = _p13;
                v7970 = _p14;
                v7971 = _p15;
                v7972 = _p16;
                v7973 = _p17;
            }
        }
        else
        {
            uint v7846 = (v7843 + 2u);
            uint v7847 = (v7846 * 100u);
            uint3 rl_140 = T3.Load3(raw_addr(v7847, b3));
            float v7856 = asfloat(rl_140.x);
            uint v7857 = asuint(v7856);
            float v7862 = asfloat(rl_140.y);
            uint v7863 = asuint(v7862);
            float v7868 = asfloat(rl_140.z);
            uint v7869 = asuint(v7868);
            uint rl_141 = T3.Load(raw_addr(v7847 + 16u, b3));
            float v7873 = asfloat(rl_141);
            uint v7874 = asuint(v7873);
            uint rl_142 = T3.Load(raw_addr(v7847 + 32u, b3));
            float v7878 = asfloat(rl_142);
            uint v7879 = asuint(v7878);
            uint4 rl_143 = T3.Load4(raw_addr(v7847 + 52u, b3));
            float v7885 = asfloat(rl_143.x);
            uint v7886 = asuint(v7885);
            float v7891 = asfloat(rl_143.y);
            uint v7892 = asuint(v7891);
            float v7897 = asfloat(rl_143.z);
            uint v7898 = asuint(v7897);
            float v7903 = asfloat(rl_143.w);
            uint4 rl_144 = T3.Load4(raw_addr(v7847 + 68u, b3));
            float v7908 = asfloat(rl_144.x);
            uint v7909 = asuint(v7908);
            float v7914 = asfloat(rl_144.y);
            uint v7915 = asuint(v7914);
            float v7920 = asfloat(rl_144.z);
            uint v7921 = asuint(v7920);
            float v7926 = asfloat(rl_144.w);
            uint v7927 = asuint(v7926);
            uint4 rl_145 = T3.Load4(raw_addr(v7847 + 84u, b3));
            float v7931 = asfloat(rl_145.x);
            uint v7932 = asuint(v7931);
            float v7937 = asfloat(rl_145.y);
            uint v7938 = asuint(v7937);
            float v7943 = asfloat(rl_145.z);
            uint v7944 = asuint(v7943);
            float v7949 = asfloat(rl_145.w);
            uint v7950 = asuint(v7949);
            uint v7951 = (v7869 | v7857);
            bool v7952 = (v7951 != 0u);
            uint v7953 = select(v7952, 4294967295u, 0u);
            {
                uint _p0 = v7874;
                uint _p1 = v7879;
                uint _p2 = v7886;
                uint _p3 = v7892;
                uint _p4 = v7898;
                float _p5 = v7903;
                uint _p6 = v7909;
                uint _p7 = v7915;
                uint _p8 = v7921;
                uint _p9 = v7927;
                uint _p10 = v7857;
                uint _p11 = v7863;
                uint _p12 = v7869;
                uint _p13 = v7932;
                uint _p14 = v7938;
                uint _p15 = v7944;
                uint _p16 = v7950;
                uint _p17 = v7953;
                v7956 = _p0;
                v7957 = _p1;
                v7958 = _p2;
                v7959 = _p3;
                v7960 = _p4;
                v7961 = _p5;
                v7962 = _p6;
                v7963 = _p7;
                v7964 = _p8;
                v7965 = _p9;
                v7966 = _p10;
                v7967 = _p11;
                v7968 = _p12;
                v7969 = _p13;
                v7970 = _p14;
                v7971 = _p15;
                v7972 = _p16;
                v7973 = _p17;
            }
        }
        bool v7974 = (4294967295u == v7973);
        if (v7974)
        {
            bool v7977 = (v7966 == 0u);
            if (v7977)
            {
                {
                    float _p0 = v7794;
                    float _p1 = v7795;
                    float _p2 = v7796;
                    float _p3 = 0.0f;
                    v8284 = _p0;
                    v8285 = _p1;
                    v8286 = _p2;
                    v8287 = _p3;
                }
            }
            else
            {
                uint v7979 = (v7965 & 1048576u);
                bool v7980 = (v7979 == 0u);
                if (v7980)
                {
                    uint v7995 = (v7966 & 134217727u);
                    uint v7996 = min(v7995, 606782u);
                    Texture2D<float4> _th_7999 = ResourceDescriptorHeap[v7996]; float4 tx_7999 = _th_7999.Sample(smp80, float2(v202, v203));
                    float v8000 = tx_7999.x;
                    float v8001 = tx_7999.y;
                    float v8002 = tx_7999.z;
                    float v8003 = tx_7999.w;
                    {
                        float _p0 = v8000;
                        float _p1 = v8001;
                        float _p2 = v8002;
                        float _p3 = v8003;
                        v8005 = _p0;
                        v8006 = _p1;
                        v8007 = _p2;
                        v8008 = _p3;
                    }
                }
                else
                {
                    uint v7982 = (v7966 >> 24u);
                    float v7983 = float(v7982);
                    uint v7984 = (v7966 & 255u);
                    float v7985 = float(v7984);
                    uint v7986 = (v7966 >> 8u) & 255u;
                    float v7987 = float(v7986);
                    uint v7988 = (v7966 >> 16u) & 255u;
                    float v7989 = float(v7988);
                    float v7990 = (asfloat(0x3b808081u) * v7983);
                    float v7991 = (asfloat(0x3b808081u) * v7985);
                    float v7992 = (asfloat(0x3b808081u) * v7987);
                    float v7993 = (asfloat(0x3b808081u) * v7989);
                    {
                        float _p0 = v7991;
                        float _p1 = v7992;
                        float _p2 = v7993;
                        float _p3 = v7990;
                        v8005 = _p0;
                        v8006 = _p1;
                        v8007 = _p2;
                        v8008 = _p3;
                    }
                }
                uint v8009 = (v7957 >> 24u);
                float v8010 = float(v8009);
                float v8011 = (asfloat(0x3b808081u) * v8008);
                uint v8012 = (v7965 & 4096u);
                bool v8013 = (v8012 != 0u);
                float v8014 = (v8011 * v8010);
                if (v8013)
                {
                    {
                        float _p0 = v7794;
                        float _p1 = v7795;
                        float _p2 = v7796;
                        float _p3 = v8014;
                        v8284 = _p0;
                        v8285 = _p1;
                        v8286 = _p2;
                        v8287 = _p3;
                    }
                }
                else
                {
                    bool v8016 = (v7959 < 16777216u);
                    if (v8016)
                    {
                        {
                            float _p0 = 0.0f;
                            float _p1 = 0.0f;
                            float _p2 = 0.0f;
                            float _p3 = 0.0f;
                            float _p4 = v8005;
                            float _p5 = v8007;
                            float _p6 = v8006;
                            v8069 = _p0;
                            v8070 = _p1;
                            v8071 = _p2;
                            v8072 = _p3;
                            v8073 = _p4;
                            v8074 = _p5;
                            v8075 = _p6;
                        }
                    }
                    else
                    {
                        uint v8018 = (v7959 & 255u);
                        float v8019 = float(v8018);
                        uint v8020 = (v7959 >> 8u) & 255u;
                        float v8021 = float(v8020);
                        uint v8022 = (v7959 >> 16u) & 255u;
                        float v8023 = float(v8022);
                        uint v8024 = (v7959 >> 24u);
                        float v8025 = float(v8024);
                        bool v8026 = (0.5f > v8006);
                        if (v8026)
                        {
                            uint v8043 = (v7958 & 255u);
                            float v8044 = float(v8043);
                            uint v8045 = (v7958 >> 8u) & 255u;
                            float v8046 = float(v8045);
                            uint v8047 = (v7958 >> 16u) & 255u;
                            float v8048 = float(v8047);
                            float v8049 = (v8006 + v8006);
                            float v8050 = (v8019 - v8044);
                            float v8051 = (v8021 - v8046);
                            float v8052 = (v8023 - v8048);
                            float v8053 = mad(v8050, v8049, v8044);
                            float v8054 = mad(v8051, v8049, v8046);
                            float v8055 = mad(v8052, v8049, v8048);
                            {
                                float _p0 = v8053;
                                float _p1 = v8054;
                                float _p2 = v8055;
                                v8057 = _p0;
                                v8058 = _p1;
                                v8059 = _p2;
                            }
                        }
                        else
                        {
                            uint v8028 = (v7960 >> 16u) & 255u;
                            float v8029 = float(v8028);
                            uint v8030 = (v7960 >> 8u) & 255u;
                            float v8031 = float(v8030);
                            uint v8032 = (v7960 & 255u);
                            float v8033 = float(v8032);
                            float v8034 = (v8006 + -0.5f);
                            float v8035 = (v8034 * 2.0f);
                            float v8036 = (v8029 - v8023);
                            float v8037 = (v8031 - v8021);
                            float v8038 = (v8033 - v8019);
                            float v8039 = mad(v8036, v8035, v8023);
                            float v8040 = mad(v8037, v8035, v8021);
                            float v8041 = mad(v8038, v8035, v8019);
                            {
                                float _p0 = v8041;
                                float _p1 = v8040;
                                float _p2 = v8039;
                                v8057 = _p0;
                                v8058 = _p1;
                                v8059 = _p2;
                            }
                        }
                        float v8060 = (asfloat(0x3b808081u) * v8059);
                        float v8061 = (asfloat(0x3b808081u) * v8025);
                        float v8062 = (asfloat(0x3b808081u) * v8058);
                        float v8063 = (asfloat(0x3b808081u) * v8057);
                        float v8064 = (v8060 * v8061);
                        float v8065 = (v8062 * v8061);
                        float v8066 = (v8063 * v8061);
                        {
                            float _p0 = v8064;
                            float _p1 = v8014;
                            float _p2 = v8065;
                            float _p3 = v8066;
                            float _p4 = v8066;
                            float _p5 = v8064;
                            float _p6 = v8065;
                            v8069 = _p0;
                            v8070 = _p1;
                            v8071 = _p2;
                            v8072 = _p3;
                            v8073 = _p4;
                            v8074 = _p5;
                            v8075 = _p6;
                        }
                    }
                    bool v8076 = (v7963 < 16777216u);
                    bool _run_8141 = false;
                    if (v8076)
                    {
                        bool v8139 = (v7970 < 16777216u);
                        if (v8139)
                        {
                            {
                                float _p0 = v8014;
                                float _p1 = v8073;
                                float _p2 = v8074;
                                float _p3 = v8075;
                                v8205 = _p0;
                                v8206 = _p1;
                                v8207 = _p2;
                                v8208 = _p3;
                            }
                        }
                        else
                        {
                            {
                                float _p0 = v8069;
                                float _p1 = v8070;
                                float _p2 = v8071;
                                float _p3 = v8072;
                                v8142 = _p0;
                                v8143 = _p1;
                                v8144 = _p2;
                                v8145 = _p3;
                            }
                            _run_8141 = true;
                        }
                    }
                    else
                    {
                        uint v8078 = (v7963 & 255u);
                        float v8079 = float(v8078);
                        uint v8080 = (v7963 >> 8u) & 255u;
                        float v8081 = float(v8080);
                        uint v8082 = (v7963 >> 16u) & 255u;
                        float v8083 = float(v8082);
                        uint v8084 = (v7963 >> 24u);
                        float v8085 = float(v8084);
                        bool v8086 = (0.5f > v8006);
                        if (v8086)
                        {
                            uint v8103 = (v7962 & 255u);
                            float v8104 = float(v8103);
                            uint v8105 = (v7962 >> 8u) & 255u;
                            float v8106 = float(v8105);
                            uint v8107 = (v7962 >> 16u) & 255u;
                            float v8108 = float(v8107);
                            float v8109 = (v8006 + v8006);
                            float v8110 = (v8079 - v8104);
                            float v8111 = (v8081 - v8106);
                            float v8112 = (v8083 - v8108);
                            float v8113 = mad(v8110, v8109, v8104);
                            float v8114 = mad(v8111, v8109, v8106);
                            float v8115 = mad(v8112, v8109, v8108);
                            {
                                float _p0 = v8113;
                                float _p1 = v8114;
                                float _p2 = v8115;
                                v8117 = _p0;
                                v8118 = _p1;
                                v8119 = _p2;
                            }
                        }
                        else
                        {
                            uint v8088 = (v7964 >> 16u) & 255u;
                            float v8089 = float(v8088);
                            uint v8090 = (v7964 >> 8u) & 255u;
                            float v8091 = float(v8090);
                            uint v8092 = (v7964 & 255u);
                            float v8093 = float(v8092);
                            float v8094 = (v8006 + -0.5f);
                            float v8095 = (v8094 * 2.0f);
                            float v8096 = (v8089 - v8083);
                            float v8097 = (v8091 - v8081);
                            float v8098 = (v8093 - v8079);
                            float v8099 = mad(v8096, v8095, v8083);
                            float v8100 = mad(v8097, v8095, v8081);
                            float v8101 = mad(v8098, v8095, v8079);
                            {
                                float _p0 = v8101;
                                float _p1 = v8100;
                                float _p2 = v8099;
                                v8117 = _p0;
                                v8118 = _p1;
                                v8119 = _p2;
                            }
                        }
                        float v8120 = (asfloat(0x3b808081u) * v8085);
                        float v8121 = (asfloat(0x3b808081u) * v8118);
                        float v8122 = (asfloat(0x3b808081u) * v8119);
                        float v8123 = (asfloat(0x3b808081u) * v8117);
                        float v8124 = max(v8070, v8005);
                        float v8125 = (v8120 * v8005);
                        float v8126 = (-v8120);
                        float v8127 = mad(v8126, v8005, 1.0f);
                        float v8128 = min(v8124, v8014);
                        float v8129 = (v8122 * v8125);
                        float v8130 = (v8121 * v8125);
                        float v8131 = (v8125 * v8123);
                        float v8132 = mad(v8127, v8069, v8129);
                        float v8133 = mad(v8127, v8071, v8130);
                        float v8134 = mad(v8127, v8072, v8131);
                        bool v8135 = (v7970 < 16777216u);
                        if (v8135)
                        {
                            {
                                float _p0 = v8128;
                                float _p1 = v8134;
                                float _p2 = v8132;
                                float _p3 = v8133;
                                v8205 = _p0;
                                v8206 = _p1;
                                v8207 = _p2;
                                v8208 = _p3;
                            }
                        }
                        else
                        {
                            {
                                float _p0 = v8132;
                                float _p1 = v8128;
                                float _p2 = v8133;
                                float _p3 = v8134;
                                v8142 = _p0;
                                v8143 = _p1;
                                v8144 = _p2;
                                v8145 = _p3;
                            }
                            _run_8141 = true;
                        }
                    }
                    if (_run_8141)
                    {
                        uint v8146 = (v7970 & 255u);
                        float v8147 = float(v8146);
                        uint v8148 = (v7970 >> 8u) & 255u;
                        float v8149 = float(v8148);
                        uint v8150 = (v7970 >> 16u) & 255u;
                        float v8151 = float(v8150);
                        uint v8152 = (v7970 >> 24u);
                        float v8153 = float(v8152);
                        bool v8154 = (0.5f > v8006);
                        if (v8154)
                        {
                            uint v8171 = (v7969 & 255u);
                            float v8172 = float(v8171);
                            uint v8173 = (v7969 >> 8u) & 255u;
                            float v8174 = float(v8173);
                            uint v8175 = (v7969 >> 16u) & 255u;
                            float v8176 = float(v8175);
                            float v8177 = (v8006 + v8006);
                            float v8178 = (v8147 - v8172);
                            float v8179 = (v8149 - v8174);
                            float v8180 = (v8151 - v8176);
                            float v8181 = mad(v8178, v8177, v8172);
                            float v8182 = mad(v8179, v8177, v8174);
                            float v8183 = mad(v8180, v8177, v8176);
                            {
                                float _p0 = v8183;
                                float _p1 = v8182;
                                float _p2 = v8181;
                                v8185 = _p0;
                                v8186 = _p1;
                                v8187 = _p2;
                            }
                        }
                        else
                        {
                            uint v8156 = (v7971 >> 16u) & 255u;
                            float v8157 = float(v8156);
                            uint v8158 = (v7971 >> 8u) & 255u;
                            float v8159 = float(v8158);
                            uint v8160 = (v7971 & 255u);
                            float v8161 = float(v8160);
                            float v8162 = (v8006 + -0.5f);
                            float v8163 = (v8162 * 2.0f);
                            float v8164 = (v8157 - v8151);
                            float v8165 = (v8159 - v8149);
                            float v8166 = (v8161 - v8147);
                            float v8167 = mad(v8164, v8163, v8151);
                            float v8168 = mad(v8165, v8163, v8149);
                            float v8169 = mad(v8166, v8163, v8147);
                            {
                                float _p0 = v8167;
                                float _p1 = v8168;
                                float _p2 = v8169;
                                v8185 = _p0;
                                v8186 = _p1;
                                v8187 = _p2;
                            }
                        }
                        float v8188 = (asfloat(0x3b808081u) * v8153);
                        float v8189 = (asfloat(0x3b808081u) * v8187);
                        float v8190 = (asfloat(0x3b808081u) * v8186);
                        float v8191 = (asfloat(0x3b808081u) * v8185);
                        float v8192 = max(v8143, v8007);
                        float v8193 = (v8188 * v8007);
                        float v8194 = (-v8188);
                        float v8195 = mad(v8194, v8007, 1.0f);
                        float v8196 = (v8193 * v8189);
                        float v8197 = (v8190 * v8193);
                        float v8198 = (v8191 * v8193);
                        float v8199 = mad(v8195, v8145, v8196);
                        float v8200 = mad(v8195, v8144, v8197);
                        float v8201 = mad(v8195, v8142, v8198);
                        float v8202 = min(v8192, v8014);
                        {
                            float _p0 = v8202;
                            float _p1 = v8199;
                            float _p2 = v8201;
                            float _p3 = v8200;
                            v8205 = _p0;
                            v8206 = _p1;
                            v8207 = _p2;
                            v8208 = _p3;
                        }
                    }
                    bool v8209 = (v7961 == 1.0f);
                    if (v8209)
                    {
                        {
                            float _p0 = v8206;
                            float _p1 = v8207;
                            float _p2 = v8208;
                            v8256 = _p0;
                            v8257 = _p1;
                            v8258 = _p2;
                        }
                    }
                    else
                    {
                        float v8211 = max(v8208, v8207);
                        float v8212 = min(v8208, v8207);
                        bool v8213 = (v8208 < v8207);
                        float v8214 = min(v8206, v8211);
                        float v8215 = max(v8206, v8211);
                        float v8216 = select(v8213, -1.0f, 0.0f);
                        float v8217 = select(v8213, asfloat(0x3f2aaaabu), asfloat(0xbeaaaaabu));
                        float v8218 = min(v8214, v8212);
                        bool v8219 = (v8206 < v8211);
                        float v8220 = (v8214 - v8212);
                        float v8221 = (v8215 - v8218);
                        float v8222 = select(v8219, v8217, v8216);
                        float v8223 = (asfloat(0x2edbe6ffu) + v8215);
                        float v8224 = mad(asfloat(0x40c00000u), v8221, asfloat(0x2edbe6ffu));
                        float v8225 = (1.0f / v8223);
                        float v8226 = (1.0f / v8224);
                        float v8227 = (v8221 * v8225);
                        bool v8228 = (v8221 == 0.0f);
                        float v8229 = select(v8228, 0.0f, v8227);
                        float v8230 = mad(v8220, v8226, v8222);
                        float v8231 = (v7961 * v8229);
                        float v8232 = abs(v8230);
                        float v8233 = mad(v8232, asfloat(0x40c00000u), -3.0f);
                        float v8234 = mad(asfloat(0x40c00000u), v8232, -2.0f);
                        float v8235 = mad(asfloat(0x40c00000u), v8232, -4.0f);
                        float v8236 = abs(v8233);
                        float v8237 = (v8236 + -1.0f);
                        float v8238 = saturate(v8237);
                        float v8239 = abs(v8234);
                        float v8240 = (2.0f - v8239);
                        float v8241 = saturate(v8240);
                        float v8242 = abs(v8235);
                        float v8243 = (2.0f - v8242);
                        float v8244 = saturate(v8243);
                        float v8245 = (-1.0f + v8238);
                        float v8246 = (-1.0f + v8241);
                        float v8247 = (-1.0f + v8244);
                        float v8248 = mad(v8245, v8231, 1.0f);
                        float v8249 = mad(v8246, v8231, 1.0f);
                        float v8250 = mad(v8247, v8231, 1.0f);
                        float v8251 = (v8248 * v8215);
                        float v8252 = (v8249 * v8215);
                        float v8253 = (v8250 * v8215);
                        {
                            float _p0 = v8251;
                            float _p1 = v8253;
                            float _p2 = v8252;
                            v8256 = _p0;
                            v8257 = _p1;
                            v8258 = _p2;
                        }
                    }
                    uint v8259 = (v7972 >> 8u) & 255u;
                    float v8260 = float(v8259);
                    uint v8261 = (v7965 & 65536u);
                    float v8262 = (1.0f - v8205);
                    bool v8263 = (v8261 == 0u);
                    float v8264 = (asfloat(0x3b808081u) * v8260);
                    float v8265 = mad(asfloat(0xbb808081u), v8260, 1.0f);
                    float v8266 = mad(v8264, v7794, v8265);
                    float v8267 = mad(v8264, v7795, v8265);
                    float v8268 = mad(v8264, v7796, v8265);
                    float v8269 = (v8256 * v8266);
                    float v8270 = (v8258 * v8267);
                    float v8271 = (v8257 * v8268);
                    float v8272 = (v8269 * v8205);
                    float v8273 = (v8270 * v8205);
                    float v8274 = (v8271 * v8205);
                    float v8275 = select(v8263, v8272, v8269);
                    float v8276 = mad(v8262, v7794, v8275);
                    float v8277 = select(v8263, v8273, v8270);
                    float v8278 = mad(v8262, v7795, v8277);
                    float v8279 = select(v8263, v8274, v8271);
                    float v8280 = mad(v8262, v7796, v8279);
                    {
                        float _p0 = v8276;
                        float _p1 = v8278;
                        float _p2 = v8280;
                        float _p3 = v8205;
                        v8284 = _p0;
                        v8285 = _p1;
                        v8286 = _p2;
                        v8287 = _p3;
                    }
                }
            }
            bool v8288 = (0.0f < v8287);
            bool v8289 = (v7967 != 0u);
            bool v8290 = and(v8289, v8288);
            bool v8291 = (!v8290);
            if (v8291)
            {
                {
                    float _p0 = v893;
                    float _p1 = v894;
                    float _p2 = v895;
                    uint _p3 = v135;
                    float _p4 = 0.0f;
                    float _p5 = 0.0f;
                    v8342 = _p0;
                    v8343 = _p1;
                    v8344 = _p2;
                    v8345 = _p3;
                    v8346 = _p4;
                    v8347 = _p5;
                }
            }
            else
            {
                uint v8293 = (v7965 & 2097152u);
                bool v8294 = (v8293 == 0u);
                if (v8294)
                {
                    uint v8303 = (v7967 & 134217727u);
                    uint v8304 = min(v8303, 606782u);
                    Texture2D<float4> _th_8309 = ResourceDescriptorHeap[v8304]; float4 tx_8309 = _th_8309.Sample(s2, float2(v202, v203));
                    float v8310 = tx_8309.x;
                    float v8311 = tx_8309.y;
                    {
                        float _p0 = v8310;
                        float _p1 = v8311;
                        v8313 = _p0;
                        v8314 = _p1;
                    }
                }
                else
                {
                    uint v8296 = (v7967 & 255u);
                    float v8297 = float(v8296);
                    uint v8298 = (v7967 >> 8u) & 255u;
                    float v8299 = float(v8298);
                    float v8300 = (asfloat(0x3b808081u) * v8297);
                    float v8301 = (asfloat(0x3b808081u) * v8299);
                    {
                        float _p0 = v8300;
                        float _p1 = v8301;
                        v8313 = _p0;
                        v8314 = _p1;
                    }
                }
                float v8315 = (1.0f - v8287);
                uint v8316 = (v7965 >> 15u) & 1u;
                float v8317 = asfloat(v135);
                float v8318 = (v8317 * v8315);
                uint v8319 = asuint(v8318);
                bool v8320 = (v8316 == 1u);
                uint v8321 = select(v8320, v8319, v135);
                uint v8322 = (v7965 & 512u);
                bool v8323 = (v8322 == 0u);
                if (v8323)
                {
                    {
                        float _p0 = v893;
                        float _p1 = v894;
                        float _p2 = v895;
                        v8333 = _p0;
                        v8334 = _p1;
                        v8335 = _p2;
                    }
                }
                else
                {
                    float v8325 = (v318 - v894);
                    float v8326 = (v317 - v895);
                    float v8327 = (v319 - v893);
                    float v8328 = mad(v8287, v8325, v894);
                    float v8329 = mad(v8287, v8326, v895);
                    float v8330 = mad(v8287, v8327, v893);
                    {
                        float _p0 = v8330;
                        float _p1 = v8328;
                        float _p2 = v8329;
                        v8333 = _p0;
                        v8334 = _p1;
                        v8335 = _p2;
                    }
                }
                float v8336 = mad(v8313, 2.0f, -1.0f);
                float v8337 = mad(v8314, 2.0f, -1.0f);
                float v8338 = (v8336 * v8287);
                float v8339 = (v8337 * v8287);
                {
                    float _p0 = v8333;
                    float _p1 = v8334;
                    float _p2 = v8335;
                    uint _p3 = v8321;
                    float _p4 = v8339;
                    float _p5 = v8338;
                    v8342 = _p0;
                    v8343 = _p1;
                    v8344 = _p2;
                    v8345 = _p3;
                    v8346 = _p4;
                    v8347 = _p5;
                }
            }
            bool v8348 = (v7968 == 0u);
            if (v8348)
            {
                {
                    float _p0 = v265;
                    float _p1 = 1.0f;
                    float _p2 = 0.0f;
                    v8384 = _p0;
                    v8385 = _p1;
                    v8386 = _p2;
                }
            }
            else
            {
                uint v8350 = (v7965 & 4194304u);
                bool v8351 = (v8350 == 0u);
                if (v8351)
                {
                    uint v8363 = (v7968 & 134217727u);
                    uint v8364 = min(v8363, 606782u);
                    Texture2D<float4> _th_8369 = ResourceDescriptorHeap[v8364]; float4 tx_8369 = _th_8369.Sample(s2, float2(v202, v203));
                    float v8370 = tx_8369.x;
                    float v8371 = tx_8369.y;
                    float v8372 = tx_8369.z;
                    {
                        float _p0 = v8370;
                        float _p1 = v8371;
                        float _p2 = v8372;
                        v8374 = _p0;
                        v8375 = _p1;
                        v8376 = _p2;
                    }
                }
                else
                {
                    uint v8353 = (v7968 & 255u);
                    float v8354 = float(v8353);
                    uint v8355 = (v7968 >> 8u) & 255u;
                    float v8356 = float(v8355);
                    uint v8357 = (v7968 >> 16u) & 255u;
                    float v8358 = float(v8357);
                    float v8359 = (asfloat(0x3b808081u) * v8354);
                    float v8360 = (asfloat(0x3b808081u) * v8356);
                    float v8361 = (asfloat(0x3b808081u) * v8358);
                    {
                        float _p0 = v8359;
                        float _p1 = v8360;
                        float _p2 = v8361;
                        v8374 = _p0;
                        v8375 = _p1;
                        v8376 = _p2;
                    }
                }
                float v8377 = (1.0f - v8287);
                float v8378 = (v8374 * v8287);
                float v8379 = (v8377 * v265);
                float v8380 = mad(v8376, v8287, v8377);
                float v8381 = mad(v8375, v8287, v8379);
                {
                    float _p0 = v8381;
                    float _p1 = v8380;
                    float _p2 = v8378;
                    v8384 = _p0;
                    v8385 = _p1;
                    v8386 = _p2;
                }
            }
            bool v8387 = (v7956 != 0u);
            bool v8388 = and(v8387, v8288);
            bool v8389 = (!v8388);
            if (v8389)
            {
                {
                    float _p0 = v8346;
                    float _p1 = v8347;
                    v8839 = _p0;
                    v8840 = _p1;
                }
            }
            else
            {
                uint v8391 = (v7965 & 16777216u);
                bool v8392 = (v8391 == 0u);
                if (v8392)
                {
                    uint v8401 = (v7956 & 134217727u);
                    uint v8402 = min(v8401, 606782u);
                    Texture2D<float4> _th_8407 = ResourceDescriptorHeap[v8402]; float4 tx_8407 = _th_8407.Sample(s2, float2(v202, v203));
                    float v8408 = tx_8407.x;
                    float v8409 = tx_8407.y;
                    {
                        float _p0 = v8408;
                        float _p1 = v8409;
                        v8411 = _p0;
                        v8412 = _p1;
                    }
                }
                else
                {
                    uint v8394 = (v7956 & 255u);
                    float v8395 = float(v8394);
                    uint v8396 = (v7956 >> 8u) & 255u;
                    float v8397 = float(v8396);
                    float v8398 = (asfloat(0x3b808081u) * v8395);
                    float v8399 = (asfloat(0x3b808081u) * v8397);
                    {
                        float _p0 = v8398;
                        float _p1 = v8399;
                        v8411 = _p0;
                        v8412 = _p1;
                    }
                }
                bool v8413 = (0.0f < v8411);
                if (v8413)
                {
                    uint v8416 = (v7957 & 255u);
                    float v8417 = float(v8416);
                    float v8418 = (asfloat(0x3b808081u) * v8411);
                    uint v8419 = (v7957 >> 8u) & 255u;
                    float v8420 = float(v8419);
                    uint v8421 = (v7957 >> 16u) & 255u;
                    float v8422 = float(v8421);
                    float v8423 = (v8418 * v8417);
                    float v8424 = (asfloat(0x3b808081u) * v8412);
                    float v8425 = (256.0f + v202);
                    float v8426 = (256.0f + v203);
                    float v8427 = (asfloat(0x3b808081u) * v8422);
                    float v8428 = (v8424 * v8420);
                    float v8429 = (v8427 * v8427);
                    float v8430 = (v8428 * v8428);
                    float v8431 = max(asfloat(0x38d1b717u), v8430);
                    float v8432 = rcp(v8431);
                    float v8433 = (asfloat(0x45f09009u) * v8432);
                    float v8434 = max(1.0f, v8433);
                    float v8435 = sqrt(v8434);
                    float v8436 = ceil(v8435);
                    uint v8437 = uint(v8436);
                    float v8438 = float(v8437);
                    float v8439 = (1.0f / v8438);
                    uint v8440 = asuint(v8439);
                    float v8441 = (1.0f / v8439);
                    uint v8442 = asuint(v8441);
                    uint v8443 = (v8440 & 8388607u);
                    uint v8444 = (v8443 | 8388608u);
                    uint v8445 = (v8440 >> 23u) & 255u;
                    uint v8446 = (v8445 - 1u);
                    bool v8447 = (v8446 <= 250u);
                    uint v8448 = (v8442 & 8388607u);
                    uint v8449 = (v8448 | 8388608u);
                    uint v8450 = (v8444 * v8449);
                    uint v8451 = (v8442 & 2147483647u);
                    float v8452 = asfloat(v8451);
                    uint v8453 = (v8440 & 2139095040u);
                    float v8454 = asfloat(v8453);
                    float v8455 = (v8452 * v8454);
                    float v8456 = (v8455 * asfloat(0x34000000u));
                    float v8457 = float(int(v8450));
                    float v8458 = (v8457 * v8456);
                    float v8459 = round(v8458);
                    uint v8460 = uint(int(v8459));
                    uint v8461 = (v8442 - v8460);
                    uint v8462 = (v8461 & 8388607u);
                    uint v8463 = (v8462 | 8388608u);
                    uint v8464 = (v8444 * v8463);
                    uint v8465 = (v8464 << 1u);
                    uint v8466 = (0u - v8444);
                    bool v8467 = (int(v8465) > int(v8444));
                    uint v8468 = select(v8467, 1u, 0u);
                    uint v8469 = (v8461 - v8468);
                    bool v8470 = (int(v8465) < int(v8466));
                    uint v8471 = select(v8470, 1u, 0u);
                    uint v8472 = (v8469 + v8471);
                    uint v8473 = select(v8447, v8472, v8442);
                    float v8474 = asfloat(v8473);
                    float v8475 = (v8425 * v8474);
                    bool v8476 = (v8425 == 0.0f);
                    float v8477 = select(v8476, 0.0f, v8475);
                    float v8478 = (v8426 * v8474);
                    bool v8479 = (v8426 == 0.0f);
                    float v8480 = select(v8479, 0.0f, v8478);
                    float v8481 = floor(v8477);
                    float v8482 = floor(v8480);
                    float v8483 = frac(v8477);
                    bool v8484 = (v8483 >= 1.0f);
                    float v8485 = select(v8484, asfloat(0x3f7fffffu), v8483);
                    float v8486 = frac(v8480);
                    bool v8487 = (v8486 >= 1.0f);
                    float v8488 = select(v8487, asfloat(0x3f7fffffu), v8486);
                    float v8489 = (-1.0f + v8481);
                    float v8490 = (-1.0f + v8482);
                    uint v8491 = uint(v8489);
                    uint v8492 = uint(v8490);
                    uint v8493 = (v8491 & 16777215u);
                    uint v8494 = mad(12616645u, v8493, 1013904223u);
                    uint v8495 = (v8492 & 16777215u);
                    uint v8496 = mad(12616645u, v8495, 1013904223u);
                    uint v8497 = (v8496 & 16777215u);
                    uint v8498 = mad(12616645u, v8497, v8494);
                    uint v8499 = (v8498 & 16777215u);
                    uint v8500 = mad(12616645u, v8499, v8496);
                    uint v8501 = (v8498 >> 12u);
                    uint v8502 = (v8500 >> 12u);
                    uint v8503 = (v8501 ^ v8498);
                    uint v8504 = (v8502 ^ v8500);
                    uint v8505 = (v8504 & 16777215u);
                    uint v8506 = mad(12616645u, v8505, v8503);
                    uint v8507 = (v8506 & 16777215u);
                    uint v8508 = mad(12616645u, v8507, v8504);
                    uint v8509 = (v8506 >> 12u);
                    uint v8510 = (v8508 >> 12u);
                    uint v8511 = (16777215u & v8508);
                    uint v8512 = (v8507 ^ v8509);
                    float v8513 = (-1.0f - v8485);
                    uint v8514 = (v8511 ^ v8510);
                    float v8515 = float(v8512);
                    float v8516 = float(v8514);
                    float v8517 = mad(asfloat(0x33800000u), v8515, v8513);
                    float v8518 = (-1.0f - v8488);
                    float v8519 = mad(asfloat(0x33800000u), v8516, v8518);
                    float v8520 = (v8519 * v8519);
                    uint v8521 = uint(v8481);
                    float v8522 = (1.0f + v8481);
                    float v8523 = mad(v8517, v8517, v8520);
                    uint v8524 = (v8521 & 16777215u);
                    uint v8525 = mad(12616645u, v8524, 1013904223u);
                    uint v8526 = uint(v8522);
                    bool v8527 = (1.0f >= v8523);
                    uint v8528 = mad(12616645u, v8497, v8525);
                    float v8529 = select(v8527, v8523, 1.0f);
                    uint v8530 = (v8528 & 16777215u);
                    uint v8531 = mad(12616645u, v8530, v8496);
                    uint v8532 = (v8528 >> 12u);
                    uint v8533 = select(v8527, v8491, 0u);
                    uint v8534 = (v8531 >> 12u);
                    uint v8535 = (v8532 ^ v8528);
                    uint v8536 = (v8534 ^ v8531);
                    uint v8537 = (v8536 & 16777215u);
                    uint v8538 = mad(12616645u, v8537, v8535);
                    uint v8539 = (v8538 & 16777215u);
                    uint v8540 = mad(12616645u, v8539, v8536);
                    uint v8541 = (v8538 >> 12u);
                    uint v8542 = (v8540 >> 12u);
                    uint v8543 = (16777215u & v8540);
                    uint v8544 = (v8539 ^ v8541);
                    uint v8545 = (v8543 ^ v8542);
                    float v8546 = float(v8544);
                    float v8547 = float(v8545);
                    float v8548 = (-v8485);
                    float v8549 = mad(asfloat(0x33800000u), v8546, v8548);
                    float v8550 = mad(asfloat(0x33800000u), v8547, v8518);
                    float v8551 = (v8550 * v8550);
                    float v8552 = mad(v8549, v8549, v8551);
                    uint v8553 = (v8526 & 16777215u);
                    uint v8554 = mad(12616645u, v8553, 1013904223u);
                    bool v8555 = (v8552 <= v8529);
                    float v8556 = select(v8555, v8552, v8529);
                    uint v8557 = (v8496 & 16777215u);
                    uint v8558 = mad(12616645u, v8557, v8554);
                    uint v8559 = select(v8555, v8521, v8533);
                    uint v8560 = (v8558 & 16777215u);
                    uint v8561 = mad(12616645u, v8560, v8496);
                    uint v8562 = (v8558 >> 12u);
                    uint v8563 = (v8561 >> 12u);
                    uint v8564 = (v8562 ^ v8558);
                    uint v8565 = (v8563 ^ v8561);
                    uint v8566 = (v8565 & 16777215u);
                    uint v8567 = mad(12616645u, v8566, v8564);
                    uint v8568 = (v8567 & 16777215u);
                    uint v8569 = mad(12616645u, v8568, v8565);
                    uint v8570 = (v8567 >> 12u);
                    uint v8571 = (v8569 >> 12u);
                    uint v8572 = (16777215u & v8569);
                    uint v8573 = (v8568 ^ v8570);
                    float v8574 = (1.0f - v8485);
                    uint v8575 = (v8572 ^ v8571);
                    float v8576 = float(v8573);
                    float v8577 = float(v8575);
                    float v8578 = mad(asfloat(0x33800000u), v8576, v8574);
                    float v8579 = mad(asfloat(0x33800000u), v8577, v8518);
                    float v8580 = (v8579 * v8579);
                    float v8581 = mad(v8578, v8578, v8580);
                    bool v8582 = (v8581 <= v8556);
                    float v8583 = select(v8582, v8581, v8556);
                    uint v8584 = uint(v8482);
                    uint v8585 = select(v8582, v8526, v8559);
                    float v8586 = (1.0f + v8482);
                    bool v8587 = or(v8555, v8527);
                    bool v8588 = or(v8582, v8587);
                    uint v8589 = select(v8588, v8492, 0u);
                    uint v8590 = (v8584 & 16777215u);
                    uint v8591 = mad(12616645u, v8590, 1013904223u);
                    uint v8592 = uint(v8586);
                    uint v8593 = (v8591 & 16777215u);
                    uint v8594 = mad(12616645u, v8593, v8494);
                    uint v8595 = (v8594 & 16777215u);
                    uint v8596 = mad(12616645u, v8595, v8591);
                    uint v8597 = (v8594 >> 12u);
                    uint v8598 = (v8596 >> 12u);
                    uint v8599 = (v8597 ^ v8594);
                    uint v8600 = (v8598 ^ v8596);
                    uint v8601 = (v8600 & 16777215u);
                    uint v8602 = mad(12616645u, v8601, v8599);
                    uint v8603 = (v8602 & 16777215u);
                    uint v8604 = mad(12616645u, v8603, v8600);
                    uint v8605 = (v8602 >> 12u);
                    uint v8606 = (v8604 >> 12u);
                    uint v8607 = (16777215u & v8604);
                    uint v8608 = (v8603 ^ v8605);
                    uint v8609 = (v8607 ^ v8606);
                    float v8610 = float(v8608);
                    float v8611 = float(v8609);
                    float v8612 = mad(asfloat(0x33800000u), v8610, v8513);
                    float v8613 = (-v8488);
                    float v8614 = mad(asfloat(0x33800000u), v8611, v8613);
                    float v8615 = (v8614 * v8614);
                    float v8616 = mad(v8612, v8612, v8615);
                    bool v8617 = (v8616 <= v8583);
                    float v8618 = select(v8617, v8616, v8583);
                    uint v8619 = mad(12616645u, v8593, v8525);
                    uint v8620 = select(v8617, v8491, v8585);
                    uint v8621 = (v8619 & 16777215u);
                    uint v8622 = mad(12616645u, v8621, v8591);
                    uint v8623 = (v8619 >> 12u);
                    uint v8624 = (v8622 >> 12u);
                    uint v8625 = (v8623 ^ v8619);
                    uint v8626 = (v8624 ^ v8622);
                    uint v8627 = (v8626 & 16777215u);
                    uint v8628 = mad(12616645u, v8627, v8625);
                    uint v8629 = (v8628 & 16777215u);
                    uint v8630 = mad(12616645u, v8629, v8626);
                    uint v8631 = (v8628 >> 12u);
                    uint v8632 = (v8630 >> 12u);
                    uint v8633 = (16777215u & v8630);
                    uint v8634 = (v8629 ^ v8631);
                    uint v8635 = (v8633 ^ v8632);
                    float v8636 = float(v8634);
                    float v8637 = float(v8635);
                    float v8638 = mad(asfloat(0x33800000u), v8636, v8548);
                    float v8639 = mad(asfloat(0x33800000u), v8637, v8613);
                    float v8640 = (v8639 * v8639);
                    float v8641 = mad(v8638, v8638, v8640);
                    uint v8642 = mad(12616645u, v8593, v8554);
                    bool v8643 = (v8641 <= v8618);
                    uint v8644 = (v8642 & 16777215u);
                    uint v8645 = mad(12616645u, v8644, v8591);
                    float v8646 = select(v8643, v8641, v8618);
                    uint v8647 = (v8642 >> 12u);
                    uint v8648 = (v8645 >> 12u);
                    uint v8649 = select(v8643, v8521, v8620);
                    uint v8650 = (v8647 ^ v8642);
                    uint v8651 = (v8648 ^ v8645);
                    uint v8652 = (v8651 & 16777215u);
                    uint v8653 = mad(12616645u, v8652, v8650);
                    uint v8654 = (v8653 & 16777215u);
                    uint v8655 = mad(12616645u, v8654, v8651);
                    uint v8656 = (v8653 >> 12u);
                    uint v8657 = (v8655 >> 12u);
                    uint v8658 = (16777215u & v8655);
                    uint v8659 = (v8654 ^ v8656);
                    uint v8660 = (v8658 ^ v8657);
                    float v8661 = float(v8659);
                    float v8662 = float(v8660);
                    float v8663 = mad(asfloat(0x33800000u), v8661, v8574);
                    float v8664 = mad(asfloat(0x33800000u), v8662, v8613);
                    float v8665 = (1.0f - v8488);
                    float v8666 = (v8664 * v8664);
                    float v8667 = mad(v8663, v8663, v8666);
                    bool v8668 = (v8667 <= v8646);
                    float v8669 = select(v8668, v8667, v8646);
                    uint v8670 = select(v8668, v8526, v8649);
                    bool v8671 = or(v8643, v8617);
                    bool v8672 = or(v8668, v8671);
                    uint v8673 = select(v8672, v8584, v8589);
                    uint v8674 = (v8592 & 16777215u);
                    uint v8675 = mad(12616645u, v8674, 1013904223u);
                    uint v8676 = (v8675 & 16777215u);
                    uint v8677 = mad(12616645u, v8676, v8494);
                    uint v8678 = (v8677 & 16777215u);
                    uint v8679 = mad(12616645u, v8678, v8675);
                    uint v8680 = (v8677 >> 12u);
                    uint v8681 = (v8679 >> 12u);
                    uint v8682 = (v8680 ^ v8677);
                    uint v8683 = (v8681 ^ v8679);
                    uint v8684 = (v8683 & 16777215u);
                    uint v8685 = mad(12616645u, v8684, v8682);
                    uint v8686 = (v8685 & 16777215u);
                    uint v8687 = mad(12616645u, v8686, v8683);
                    uint v8688 = (v8685 >> 12u);
                    uint v8689 = (v8687 >> 12u);
                    uint v8690 = (16777215u & v8687);
                    uint v8691 = (v8686 ^ v8688);
                    uint v8692 = (v8690 ^ v8689);
                    float v8693 = float(v8691);
                    float v8694 = float(v8692);
                    float v8695 = mad(asfloat(0x33800000u), v8693, v8513);
                    float v8696 = mad(asfloat(0x33800000u), v8694, v8665);
                    float v8697 = (v8696 * v8696);
                    float v8698 = mad(v8695, v8695, v8697);
                    bool v8699 = (v8698 <= v8669);
                    float v8700 = select(v8699, v8698, v8669);
                    uint v8701 = mad(12616645u, v8676, v8525);
                    uint v8702 = select(v8699, v8491, v8670);
                    uint v8703 = (v8701 & 16777215u);
                    uint v8704 = mad(12616645u, v8703, v8675);
                    uint v8705 = (v8701 >> 12u);
                    uint v8706 = (v8704 >> 12u);
                    uint v8707 = (v8705 ^ v8701);
                    uint v8708 = (v8706 ^ v8704);
                    uint v8709 = (v8708 & 16777215u);
                    uint v8710 = mad(12616645u, v8709, v8707);
                    uint v8711 = (v8710 & 16777215u);
                    uint v8712 = mad(12616645u, v8711, v8708);
                    uint v8713 = (v8710 >> 12u);
                    uint v8714 = (v8712 >> 12u);
                    uint v8715 = (16777215u & v8712);
                    uint v8716 = (v8711 ^ v8713);
                    uint v8717 = (v8715 ^ v8714);
                    float v8718 = float(v8716);
                    float v8719 = float(v8717);
                    float v8720 = mad(asfloat(0x33800000u), v8718, v8548);
                    float v8721 = mad(asfloat(0x33800000u), v8719, v8665);
                    float v8722 = (v8721 * v8721);
                    float v8723 = mad(v8720, v8720, v8722);
                    bool v8724 = (v8723 <= v8700);
                    float v8725 = select(v8724, v8723, v8700);
                    uint v8726 = (v8675 & 16777215u);
                    uint v8727 = mad(12616645u, v8726, v8554);
                    uint v8728 = select(v8724, v8521, v8702);
                    uint v8729 = (v8727 & 16777215u);
                    uint v8730 = mad(12616645u, v8729, v8675);
                    uint v8731 = (v8727 >> 12u);
                    uint v8732 = (v8730 >> 12u);
                    uint v8733 = (v8731 ^ v8727);
                    uint v8734 = (v8732 ^ v8730);
                    uint v8735 = (v8734 & 16777215u);
                    uint v8736 = mad(12616645u, v8735, v8733);
                    uint v8737 = (v8736 & 16777215u);
                    uint v8738 = mad(12616645u, v8737, v8734);
                    uint v8739 = (v8736 >> 12u);
                    uint v8740 = (v8738 >> 12u);
                    uint v8741 = (16777215u & v8738);
                    uint v8742 = (v8737 ^ v8739);
                    uint v8743 = (v8741 ^ v8740);
                    float v8744 = float(v8742);
                    float v8745 = float(v8743);
                    float v8746 = mad(asfloat(0x33800000u), v8744, v8574);
                    float v8747 = mad(asfloat(0x33800000u), v8745, v8665);
                    float v8748 = (v8747 * v8747);
                    float v8749 = mad(v8746, v8746, v8748);
                    bool v8750 = (v8749 <= v8725);
                    uint v8751 = select(v8750, v8526, v8728);
                    bool v8752 = or(v8724, v8699);
                    bool v8753 = or(v8750, v8752);
                    uint v8754 = select(v8753, v8592, v8673);
                    uint v8755 = (v8751 & 16777215u);
                    uint v8756 = mad(12616645u, v8755, 1013904223u);
                    uint v8757 = (v8754 & 16777215u);
                    uint v8758 = mad(12616645u, v8757, 1013904223u);
                    uint v8759 = (v8758 & 16777215u);
                    uint v8760 = mad(v8759, 4910730u, v8756);
                    uint v8761 = (v8760 & 16777215u);
                    uint v8762 = mad(v8761, 4910730u, v8758);
                    uint v8763 = (v8760 >> 12u);
                    uint v8764 = (v8762 & 16777215u);
                    uint v8765 = mad(v8761, v8764, 3125472906u);
                    uint v8766 = (v8762 >> 12u);
                    uint v8767 = (v8763 ^ v8760);
                    uint v8768 = (v8765 >> 12u);
                    uint v8769 = (v8766 ^ v8762);
                    uint v8770 = (v8768 ^ v8765);
                    uint v8771 = (v8769 & 16777215u);
                    uint v8772 = (v8770 & 16777215u);
                    uint v8773 = mad(v8771, v8772, v8767);
                    uint v8774 = (16777215u & v8773);
                    uint v8775 = mad(v8774, v8772, v8769);
                    float v8776 = float(v8774);
                    float v8777 = (asfloat(0x33800000u) * v8776);
                    bool v8778 = (v8777 < v8423);
                    if (v8778)
                    {
                        float v8781 = (v8429 * v8429);
                        float v8782 = (v8781 * 0.5f);
                        uint v8783 = (16777215u & v8775);
                        uint v8784 = (v8773 & 16777215u);
                        uint v8785 = mad(v8784, v8783, v8770);
                        float v8786 = min(asfloat(0x3b752968u), v8782);
                        float v8787 = float(v8783);
                        uint v8788 = (16777215u & v8785);
                        float v8789 = (-v8786);
                        float v8790 = mad(v8429, v8429, v8789);
                        float v8791 = (asfloat(0x33800000u) * v8787);
                        float v8792 = float(v8788);
                        float v8793 = sqrt(v8790);
                        uint2 rl_146 = T4.Load2(raw_addr(1660u, b4));
                        float v8798 = asfloat(rl_146.x);
                        float v8799 = asfloat(rl_146.y);
                        float v8800 = (-1.0f + v8793);
                        float v8801 = (v8799 * v8429);
                        float v8802 = saturate(v8801);
                        float v8803 = (1.0f - v8798);
                        float v8804 = mad(v8798, v8802, v8803);
                        float v8805 = (v8791 * v8804);
                        float v8806 = (-v8791);
                        float v8807 = mad(v8806, v8804, 1.0f);
                        float v8808 = mad(v8805, v8800, 1.0f);
                        float v8809 = (asfloat(0x33800000u) * v8792);
                        float v8810 = (1.0f / v8808);
                        float v8811 = trunc(v8809);
                        float v8812 = (-v8811);
                        float v8813 = mad(asfloat(0x33800000u), v8792, v8812);
                        float v8814 = (-v8807);
                        float v8815 = (v8814 * v8810);
                        bool v8816 = (v8814 == 0.0f);
                        float v8817 = select(v8816, 0.0f, v8815);
                        float v8818 = (v8817 + 1.0f);
                        float v8819 = saturate(v8818);
                        float v8820 = round(v8813);
                        float v8821 = (v8813 - v8820);
                        float v8822 = (v8821 * asfloat(0x40c90fdbu));
                        float v8823 = cos(v8822);
                        float v8824 = sqrt(v8819);
                        float v8825 = sin(v8822);
                        float v8826 = (v8823 * v8824);
                        float v8827 = (v8825 * v8824);
                        {
                            float _p0 = v8827;
                            float _p1 = v8826;
                            uint _p2 = 4294967295u;
                            v8829 = _p0;
                            v8830 = _p1;
                            v8831 = _p2;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = 0.0f;
                            float _p1 = 0.0f;
                            uint _p2 = 0u;
                            v8829 = _p0;
                            v8830 = _p1;
                            v8831 = _p2;
                        }
                    }
                    bool v8832 = (4294967295u == v8831);
                    float v8833 = mad(v8830, v8287, v8347);
                    float v8834 = select(v8832, v8833, v8347);
                    float v8835 = mad(v8829, v8287, v8346);
                    float v8836 = select(v8832, v8835, v8346);
                    {
                        float _p0 = v8836;
                        float _p1 = v8834;
                        v8839 = _p0;
                        v8840 = _p1;
                    }
                }
                else
                {
                    {
                        float _p0 = v8346;
                        float _p1 = v8347;
                        v8839 = _p0;
                        v8840 = _p1;
                    }
                }
            }
            float v8841 = (1.0f - v291);
            float v8842 = min(v1580, v8385);
            float v8843 = mad(v8287, v8841, v291);
            {
                float _p0 = v8384;
                float _p1 = v8842;
                float _p2 = v8843;
                float _p3 = v8284;
                float _p4 = v8285;
                float _p5 = v8286;
                float _p6 = v8342;
                float _p7 = v8343;
                float _p8 = v8344;
                float _p9 = v8386;
                uint _p10 = v8345;
                float _p11 = v8839;
                float _p12 = v8840;
                v8845 = _p0;
                v8846 = _p1;
                v8847 = _p2;
                v8848 = _p3;
                v8849 = _p4;
                v8850 = _p5;
                v8851 = _p6;
                v8852 = _p7;
                v8853 = _p8;
                v8854 = _p9;
                v8855 = _p10;
                v8856 = _p11;
                v8857 = _p12;
            }
        }
        else
        {
            {
                float _p0 = v265;
                float _p1 = v1580;
                float _p2 = v291;
                float _p3 = v7794;
                float _p4 = v7795;
                float _p5 = v7796;
                float _p6 = v893;
                float _p7 = v894;
                float _p8 = v895;
                float _p9 = 0.0f;
                uint _p10 = v135;
                float _p11 = 0.0f;
                float _p12 = 0.0f;
                v8845 = _p0;
                v8846 = _p1;
                v8847 = _p2;
                v8848 = _p3;
                v8849 = _p4;
                v8850 = _p5;
                v8851 = _p6;
                v8852 = _p7;
                v8853 = _p8;
                v8854 = _p9;
                v8855 = _p10;
                v8856 = _p11;
                v8857 = _p12;
            }
        }
        float v8858 = mad(v8857, v1713, v8853);
        float v8859 = mad(v8857, v1714, v8852);
        float v8860 = mad(v8857, v1712, v8851);
        float v8861 = mad(v8856, v1716, v8858);
        float v8862 = mad(v8856, v1717, v8859);
        float v8863 = mad(v8856, v1715, v8860);
        {
            float _p0 = v8845;
            float _p1 = v8846;
            float _p2 = v8847;
            float _p3 = v8848;
            float _p4 = v8849;
            float _p5 = v8850;
            float _p6 = v8863;
            float _p7 = v8862;
            float _p8 = v8861;
            float _p9 = v8854;
            uint _p10 = v8855;
            v8865 = _p0;
            v8866 = _p1;
            v8867 = _p2;
            v8868 = _p3;
            v8869 = _p4;
            v8870 = _p5;
            v8871 = _p6;
            v8872 = _p7;
            v8873 = _p8;
            v8874 = _p9;
            v8875 = _p10;
        }
    }
    else
    {
        uint v1720 = (v1654 & 1u);
        bool v1721 = (v1720 == 0u);
        uint v1722 = (v1654 & 2u);
        bool v1723 = (v1722 == 0u);
        uint2 rl_40 = T10.Load2(raw_addr(0u, b10));
        float v1740 = asfloat(rl_40.x);
        float v1741 = asfloat(rl_40.y);
        float v1742 = (v1741 + v1711);
        float v1743 = (v1635 + v1740);
        float v1744 = saturate(v1743);
        float v1745 = select(v1721, v1711, v1742);
        if (v1723)
        {
            {
                uint _p0 = v1530;
                uint _p1 = v1535;
                uint _p2 = v1536;
                float _p3 = v893;
                float _p4 = v894;
                float _p5 = v895;
                v1966 = _p0;
                v1967 = _p1;
                v1968 = _p2;
                v1969 = _p3;
                v1970 = _p4;
                v1971 = _p5;
            }
        }
        else
        {
            uint rl_41 = T10.Load(raw_addr(8u, b10));
            float v1764 = asfloat(rl_41);
            uint v1765 = asuint(v1764);
            uint v1766 = (v1765 >> 28u);
            bool v1767 = (v1766 == 0u);
            if (v1767)
            {
                {
                    uint _p0 = v1530;
                    uint _p1 = v1535;
                    uint _p2 = v1536;
                    float _p3 = 1.0f;
                    float _p4 = 0.0f;
                    float _p5 = 0.0f;
                    v1912 = _p0;
                    v1913 = _p1;
                    v1914 = _p2;
                    v1915 = _p3;
                    v1916 = _p4;
                    v1917 = _p5;
                }
            }
            else
            {
                uint v1769 = (v1765 >> 16u) & 4095u;
                uint v1770 = (v1765 & 65535u);
                {
                    uint _p0 = 0u;
                    uint _p1 = v1770;
                    uint _p2 = 0u;
                    float _p3 = 1.0f;
                    float _p4 = 0.0f;
                    float _p5 = 0.0f;
                    v1772 = _p0;
                    v1773 = _p1;
                    v1774 = _p2;
                    v1775 = _p3;
                    v1776 = _p4;
                    v1777 = _p5;
                }
                uint v1900 = 0u;
                float v1901 = 0.0f;
                float v1903 = 0.0f;
                float v1904 = 0.0f;
                while (true) // loop %1771
                {
                    uint4 rl_43 = T10.Load4(raw_addr(v1773 + 28u, b10));
                    float v1799 = asfloat(rl_43.x);
                    float v1804 = asfloat(rl_43.y);
                    float v1809 = asfloat(rl_43.z);
                    float v1813 = asfloat(rl_43.w);
                    uint v1814 = asuint(v1813);
                    uint rl_44 = T10.Load(raw_addr(v1773 + 44u, b10));
                    float v1819 = asfloat(rl_44);
                    uint v1820 = asuint(v1819);
                    uint4 rl_42 = T10.Load4(raw_addr(v1773, b10));
                    float v1824 = asfloat(rl_42.x);
                    uint v1825 = asuint(v1824);
                    float v1830 = asfloat(rl_42.y);
                    uint v1831 = asuint(v1830);
                    float v1836 = asfloat(rl_42.z);
                    float v1841 = asfloat(rl_42.w);
                    float v1842 = mad(v1813, v196, v1804);
                    float v1843 = mad(v1819, v197, v1809);
                    bool v1844 = (v1825 == 0u);
                    if (v1844)
                    {
                        v1856 = 1.0f;
                    }
                    else
                    {
                        uint v1846 = (v1825 & 134217727u);
                        uint v1847 = min(v1846, 606782u);
                        Texture2D<float4> _th_1852 = ResourceDescriptorHeap[v1847]; float4 tx_1852 = _th_1852.Sample(s2, float2(v196, v197));
                        float v1853 = tx_1852.x;
                        v1856 = v1853;
                    }
                    float v1857 = (v1856 * v1836);
                    float v1858 = saturate(v1857);
                    bool v1859 = (v1831 == 0u);
                    float v1860 = (v1841 * v1858);
                    if (v1859)
                    {
                        {
                            uint _p0 = v1825;
                            float _p1 = 0.5f;
                            float _p2 = 0.5f;
                            v1873 = _p0;
                            v1874 = _p1;
                            v1875 = _p2;
                        }
                    }
                    else
                    {
                        uint v1862 = (v1831 & 134217727u);
                        uint v1863 = min(v1862, 606782u);
                        Texture2D<float4> _th_1868 = ResourceDescriptorHeap[v1863]; float4 tx_1868 = _th_1868.Sample(s0, float2(v1842, v1843));
                        float v1869 = tx_1868.x;
                        float v1870 = tx_1868.y;
                        {
                            uint _p0 = 0u;
                            float _p1 = v1869;
                            float _p2 = v1870;
                            v1873 = _p0;
                            v1874 = _p1;
                            v1875 = _p2;
                        }
                    }
                    bool v1876 = (v1813 < 0.0f);
                    bool v1877 = (v1813 > 0.0f);
                    bool v1878 = or(v1876, v1877);
                    float v1879 = mad(v1874, 2.0f, -1.0f);
                    float v1880 = (v1799 * v1860);
                    float v1881 = mad(v1875, 2.0f, -1.0f);
                    uint v1882 = (2147483648u & v1814);
                    uint v1883 = (1065353216u | v1882);
                    uint v1884 = select(v1878, v1883, 0u);
                    bool v1885 = (v1819 < 0.0f);
                    bool v1886 = (v1819 > 0.0f);
                    bool v1887 = or(v1885, v1886);
                    float v1888 = (v1880 * v1879);
                    float v1889 = (v1880 * v1881);
                    uint v1890 = (2147483648u & v1820);
                    uint v1891 = (1065353216u | v1890);
                    uint v1892 = select(v1887, v1891, 0u);
                    float v1893 = asfloat(v1884);
                    float v1894 = (-v1777);
                    float v1895 = mad(v1888, v1893, v1894);
                    float v1896 = asfloat(v1892);
                    float v1897 = (-v1776);
                    float v1898 = mad(v1889, v1896, v1897);
                    float v1899 = (1.0f - v1860);
                    v1900 = (v1774 + 1u);
                    v1901 = mad(v1895, v1860, v1777);
                    bool v1902 = (v1900 == v1766);
                    v1903 = mad(v1898, v1860, v1776);
                    v1904 = (v1899 * v1775);
                    if (v1902)
                    {
                        break;
                    }
                    else
                    {
                        uint v1906 = (v1773 + v1769);
                        uint v1907 = (v1772 + 1u);
                        bool v1908 = (v1907 < 128u);
                        if (!v1908) { discard; return o; }
                        {
                            uint _p0 = v1907;
                            uint _p1 = v1906;
                            uint _p2 = v1900;
                            float _p3 = v1904;
                            float _p4 = v1903;
                            float _p5 = v1901;
                            v1772 = _p0;
                            v1773 = _p1;
                            v1774 = _p2;
                            v1775 = _p3;
                            v1776 = _p4;
                            v1777 = _p5;
                        }
                        continue;
                    }
                }
                {
                    uint _p0 = v1873;
                    uint _p1 = v1773;
                    uint _p2 = v1900;
                    float _p3 = v1904;
                    float _p4 = v1903;
                    float _p5 = v1901;
                    v1912 = _p0;
                    v1913 = _p1;
                    v1914 = _p2;
                    v1915 = _p3;
                    v1916 = _p4;
                    v1917 = _p5;
                }
            }
            float v1918 = (v1917 * v899);
            float v1919 = (v1916 * v899);
            float v1920 = (v1918 * v1713);
            float v1921 = (v1918 * v1714);
            float v1922 = (v1918 * v1712);
            float v1923 = mad(v1919, v1716, v1920);
            float v1924 = mad(v1919, v1717, v1921);
            float v1925 = mad(v1919, v1715, v1922);
            float v1926 = (v1923 * v423);
            float v1927 = (v1923 * v356);
            float v1928 = (v895 * v423);
            float v1929 = (v895 * v356);
            float v1930 = mad(v1924, v424, v1926);
            float v1931 = mad(v1924, v357, v1927);
            float v1932 = mad(v894, v424, v1928);
            float v1933 = mad(v894, v357, v1929);
            float v1934 = mad(v1925, v422, v1930);
            float v1935 = mad(v1925, v358, v1931);
            float v1936 = mad(v893, v422, v1932);
            float v1937 = mad(v893, v358, v1933);
            float v1938 = (v1934 + v897);
            float v1939 = (v1935 + v898);
            float v1940 = asfloat(v900);
            float v1941 = (v1938 * v1940);
            float v1942 = (-v1938);
            float v1943 = mad(v1942, v1940, v1936);
            float v1944 = (v1939 * v1940);
            float v1945 = (-v1939);
            float v1946 = mad(v1945, v1940, v1937);
            float v1947 = mad(v1943, v1915, v1941);
            float v1948 = mad(v1946, v1915, v1944);
            float v1949 = (-v1947);
            float v1950 = mad(v1949, v1947, 1.0f);
            float v1951 = (v1948 * v357);
            float v1952 = (v1948 * v356);
            float v1953 = (-v1948);
            float v1954 = mad(v1953, v1948, v1950);
            float v1955 = mad(v1947, v424, v1951);
            float v1956 = mad(v1947, v423, v1952);
            float v1957 = max(asfloat(0x38d1b717u), v1954);
            float v1958 = sqrt(v1957);
            float v1959 = (v1948 * v358);
            float v1960 = mad(v1947, v422, v1959);
            float v1961 = mad(v1958, v318, v1955);
            float v1962 = mad(v1958, v317, v1956);
            float v1963 = mad(v1958, v319, v1960);
            {
                uint _p0 = v1912;
                uint _p1 = v1913;
                uint _p2 = v1914;
                float _p3 = v1963;
                float _p4 = v1961;
                float _p5 = v1962;
                v1966 = _p0;
                v1967 = _p1;
                v1968 = _p2;
                v1969 = _p3;
                v1970 = _p4;
                v1971 = _p5;
            }
        }
        uint v1972 = (v1654 & 16u);
        bool v1973 = (v1972 == 0u);
        if (v1973)
        {
            {
                uint _p0 = v1966;
                float _p1 = 1.0f;
                float _p2 = v1694;
                float _p3 = v1682;
                float _p4 = v1745;
                v2089 = _p0;
                v2090 = _p1;
                v2091 = _p2;
                v2092 = _p3;
                v2093 = _p4;
            }
        }
        else
        {
            uint rl_45 = T10.Load(raw_addr(12u, b10));
            float v1992 = asfloat(rl_45);
            uint v1993 = asuint(v1992);
            uint v1994 = (v1993 >> 28u);
            bool v1995 = (v1994 == 0u);
            if (v1995)
            {
                {
                    uint _p0 = v1966;
                    float _p1 = 1.0f;
                    float _p2 = v1694;
                    float _p3 = v1682;
                    float _p4 = v1745;
                    v2089 = _p0;
                    v2090 = _p1;
                    v2091 = _p2;
                    v2092 = _p3;
                    v2093 = _p4;
                }
            }
            else
            {
                float v1997 = asfloat(v924);
                float v1998 = mad(v1997, v908, 1.0f);
                uint v1999 = (v1993 & 65535u);
                uint v2000 = (v1993 >> 16u) & 4095u;
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = v1999;
                    float _p3 = 1.0f;
                    float _p4 = v1694;
                    float _p5 = v1682;
                    float _p6 = v1745;
                    v2002 = _p0;
                    v2003 = _p1;
                    v2004 = _p2;
                    v2005 = _p3;
                    v2006 = _p4;
                    v2007 = _p5;
                    v2008 = _p6;
                }
                float v2076 = 0.0f;
                float v2077 = 0.0f;
                float v2078 = 0.0f;
                float v2079 = 0.0f;
                while (true) // loop %2001
                {
                    uint4 rl_46 = T10.Load4(raw_addr(v2004, b10));
                    float v2029 = asfloat(rl_46.x);
                    uint v2030 = asuint(v2029);
                    float v2035 = asfloat(rl_46.y);
                    float v2040 = asfloat(rl_46.z);
                    float v2045 = asfloat(rl_46.w);
                    uint2 rl_47 = T10.Load2(raw_addr(v2004 + 16u, b10));
                    float v2049 = asfloat(rl_47.x);
                    float v2054 = asfloat(rl_47.y);
                    bool v2055 = (v2030 == 0u);
                    if (v2055)
                    {
                        v2067 = 1.0f;
                    }
                    else
                    {
                        uint v2057 = (v2030 & 134217727u);
                        uint v2058 = min(v2057, 606782u);
                        Texture2D<float4> _th_2063 = ResourceDescriptorHeap[v2058]; float4 tx_2063 = _th_2063.Sample(s2, float2(v196, v197));
                        float v2064 = tx_2063.x;
                        v2067 = v2064;
                    }
                    float v2068 = (v2067 * v2049);
                    float v2069 = saturate(v2068);
                    uint v2070 = (v2003 + 1u);
                    bool v2071 = (v2070 == v1994);
                    float v2072 = (v2054 * v2069);
                    float v2073 = (v2072 * v1998);
                    float v2074 = (-v2072);
                    float v2075 = mad(v2074, v1998, 1.0f);
                    v2076 = mad(v2035, v2073, v2007);
                    v2077 = mad(v2040, v2073, v2006);
                    v2078 = mad(v2045, v2073, v2008);
                    v2079 = (v2075 * v2005);
                    if (v2071)
                    {
                        break;
                    }
                    else
                    {
                        uint v2081 = (v2004 + v2000);
                        uint v2082 = (v2002 + 1u);
                        bool v2083 = (v2082 < 128u);
                        if (!v2083) { discard; return o; }
                        {
                            uint _p0 = v2082;
                            uint _p1 = v2070;
                            uint _p2 = v2081;
                            float _p3 = v2079;
                            float _p4 = v2077;
                            float _p5 = v2076;
                            float _p6 = v2078;
                            v2002 = _p0;
                            v2003 = _p1;
                            v2004 = _p2;
                            v2005 = _p3;
                            v2006 = _p4;
                            v2007 = _p5;
                            v2008 = _p6;
                        }
                        continue;
                    }
                }
                {
                    uint _p0 = 146u;
                    float _p1 = v2079;
                    float _p2 = v2077;
                    float _p3 = v2076;
                    float _p4 = v2078;
                    v2089 = _p0;
                    v2090 = _p1;
                    v2091 = _p2;
                    v2092 = _p3;
                    v2093 = _p4;
                }
            }
        }
        uint rl_48 = T2.Load(raw_addr(v902 + 360u, b2));
        float v2099 = asfloat(rl_48);
        uint v2100 = asuint(v2099);
        uint v2102 = cb129[1u].z;
        bool v2103 = (v2100 == 0u);
        bool v2104 = (v2102 == 0u);
        bool v2105 = or(v2104, v2103);
        if (v2105)
        {
            {
                uint _p0 = v2089;
                float _p1 = v2090;
                float _p2 = v2092;
                float _p3 = v2093;
                v2167 = _p0;
                v2168 = _p1;
                v2169 = _p2;
                v2170 = _p3;
            }
        }
        else
        {
            uint v2107 = (v2102 + 4294967295u);
            uint v2108 = (v2100 * 48u);
            bool v2109 = (v2107 == 1u);
            bool v2110 = (v2107 == 2u);
            float4 tx_2113 = T15.Sample(s2, float2(v196, v197));
            float v2114 = tx_2113.x;
            float v2115 = tx_2113.y;
            float v2116 = tx_2113.z;
            float v2117 = select(v2109, v2115, v2114);
            uint4 rl_49 = T6.Load4(raw_addr(v2108, b6));
            float v2125 = asfloat(rl_49.x);
            float v2126 = asfloat(rl_49.y);
            float v2127 = asfloat(rl_49.z);
            float v2128 = asfloat(rl_49.w);
            uint4 rl_50 = T6.Load4(raw_addr(v2108 + 16u, b6));
            float v2133 = asfloat(rl_50.x);
            float v2134 = asfloat(rl_50.y);
            float v2135 = asfloat(rl_50.z);
            float v2136 = asfloat(rl_50.w);
            uint4 rl_51 = T6.Load4(raw_addr(v2108 + 32u, b6));
            float v2140 = asfloat(rl_51.x);
            float v2141 = asfloat(rl_51.y);
            float v2142 = asfloat(rl_51.z);
            float v2143 = asfloat(rl_51.w);
            float v2144 = select(v2110, v2116, v2117);
            float v2145 = mad(v2144, 2.0f, -1.0f);
            float v2146 = mad(v2145, v2126, v2127);
            float v2147 = saturate(v2146);
            float v2148 = mad(v2145, v2136, v2140);
            float v2149 = saturate(v2148);
            float v2150 = (-v2133);
            float v2151 = mad(v2145, v2150, v2134);
            float v2152 = saturate(v2151);
            float v2153 = mad(v2125, v2147, v2092);
            float v2154 = abs(v2145);
            float v2155 = (1.0f - v2154);
            float v2156 = (-v2142);
            float v2157 = mad(v2145, v2156, v2143);
            float v2158 = saturate(v2157);
            float v2159 = mad(v2135, v2149, v2093);
            float v2160 = (-v2152);
            float v2161 = mad(v2160, v2128, v2153);
            float v2162 = (v2155 * v2090);
            float v2163 = (-v2158);
            float v2164 = mad(v2163, v2141, v2159);
            {
                uint _p0 = 146u;
                float _p1 = v2162;
                float _p2 = v2161;
                float _p3 = v2164;
                v2167 = _p0;
                v2168 = _p1;
                v2169 = _p2;
                v2170 = _p3;
            }
        }
        float v2171 = saturate(v938);
        float v2172 = (-v938);
        float v2173 = saturate(v2172);
        uint v2174 = (v1654 & 32u);
        bool v2175 = (v2174 == 0u);
        float v2176 = max(v2170, v2171);
        float v2177 = (v2176 - v2173);
        float v2178 = (-v2177);
        float v2179 = saturate(v2178);
        float v2180 = saturate(v2177);
        float v2181 = select(v1721, v1635, v1744);
        float v2182 = mad(v2179, 0.5f, v2181);
        float v2183 = saturate(v2182);
        if (v2175)
        {
            {
                uint _p0 = v2167;
                uint _p1 = v1531;
                uint _p2 = v1532;
                uint _p3 = v1533;
                uint _p4 = v1534;
                uint _p5 = v1967;
                uint _p6 = v1968;
                uint _p7 = v1537;
                uint _p8 = v1538;
                float _p9 = v265;
                float _p10 = 0.0f;
                float _p11 = 0.0f;
                float _p12 = v2168;
                float _p13 = v2091;
                float _p14 = v2180;
                float _p15 = v2169;
                v2576 = _p0;
                v2577 = _p1;
                v2578 = _p2;
                v2579 = _p3;
                v2580 = _p4;
                v2581 = _p5;
                v2582 = _p6;
                v2583 = _p7;
                v2584 = _p8;
                v2585 = _p9;
                v2586 = _p10;
                v2587 = _p11;
                v2588 = _p12;
                v2589 = _p13;
                v2590 = _p14;
                v2591 = _p15;
            }
        }
        else
        {
            uint rl_52 = T10.Load(raw_addr(16u, b10));
            float v2202 = asfloat(rl_52);
            uint v2203 = asuint(v2202);
            uint v2204 = (v2203 >> 28u);
            bool v2205 = (v2204 == 0u);
            if (v2205)
            {
                {
                    uint _p0 = v2167;
                    uint _p1 = v1531;
                    uint _p2 = v1532;
                    uint _p3 = v1533;
                    uint _p4 = v1534;
                    uint _p5 = v1967;
                    uint _p6 = v1968;
                    uint _p7 = v1537;
                    uint _p8 = v1538;
                    float _p9 = v265;
                    float _p10 = 0.0f;
                    float _p11 = 0.0f;
                    float _p12 = v2168;
                    float _p13 = v2091;
                    float _p14 = v2180;
                    float _p15 = v2169;
                    v2576 = _p0;
                    v2577 = _p1;
                    v2578 = _p2;
                    v2579 = _p3;
                    v2580 = _p4;
                    v2581 = _p5;
                    v2582 = _p6;
                    v2583 = _p7;
                    v2584 = _p8;
                    v2585 = _p9;
                    v2586 = _p10;
                    v2587 = _p11;
                    v2588 = _p12;
                    v2589 = _p13;
                    v2590 = _p14;
                    v2591 = _p15;
                }
            }
            else
            {
                uint v2207 = (v2203 >> 16u) & 4095u;
                uint v2208 = (v2203 & 65535u);
                {
                    uint _p0 = 0u;
                    uint _p1 = v2208;
                    uint _p2 = 0u;
                    uint _p3 = v1967;
                    uint _p4 = v1968;
                    uint _p5 = v1537;
                    uint _p6 = v1538;
                    float _p7 = v265;
                    float _p8 = 0.0f;
                    float _p9 = 0.0f;
                    float _p10 = v2168;
                    float _p11 = v2091;
                    float _p12 = v2180;
                    float _p13 = v2169;
                    v2210 = _p0;
                    v2211 = _p1;
                    v2212 = _p2;
                    v2213 = _p3;
                    v2214 = _p4;
                    v2215 = _p5;
                    v2216 = _p6;
                    v2217 = _p7;
                    v2218 = _p8;
                    v2219 = _p9;
                    v2220 = _p10;
                    v2221 = _p11;
                    v2222 = _p12;
                    v2223 = _p13;
                }
                uint v2313 = 0u;
                float v2548 = 0.0f;
                float v2549 = 0.0f;
                float v2566 = 0.0f;
                while (true) // loop %2209
                {
                    uint v2242 = sz_T10;
                    uint4 rl_53 = T10.Load4(raw_addr(v2211, b10));
                    float v2248 = asfloat(rl_53.x);
                    uint v2249 = asuint(v2248);
                    float v2254 = asfloat(rl_53.y);
                    uint v2255 = asuint(v2254);
                    float v2260 = asfloat(rl_53.z);
                    uint v2261 = asuint(v2260);
                    float v2266 = asfloat(rl_53.w);
                    uint4 rl_54 = T10.Load4(raw_addr(v2211 + 16u, b10));
                    float v2271 = asfloat(rl_54.x);
                    float v2276 = asfloat(rl_54.y);
                    float v2281 = asfloat(rl_54.z);
                    float v2286 = asfloat(rl_54.w);
                    uint4 rl_55 = T10.Load4(raw_addr(v2211 + 32u, b10));
                    float v2291 = asfloat(rl_55.x);
                    float v2296 = asfloat(rl_55.y);
                    float v2301 = asfloat(rl_55.z);
                    float v2306 = asfloat(rl_55.w);
                    uint v2307 = asuint(v2306);
                    uint4 rl_56 = T10.Load4(raw_addr(v2211 + 48u, b10));
                    float v2312 = asfloat(rl_56.x);
                    v2313 = asuint(v2312);
                    float v2318 = asfloat(rl_56.y);
                    float v2323 = asfloat(rl_56.z);
                    float v2328 = asfloat(rl_56.w);
                    uint4 rl_57 = T10.Load4(raw_addr(v2211 + 64u, b10));
                    float v2332 = asfloat(rl_57.x);
                    float v2337 = asfloat(rl_57.y);
                    float v2342 = asfloat(rl_57.z);
                    uint v2343 = asuint(v2342);
                    float v2348 = asfloat(rl_57.w);
                    uint v2349 = asuint(v2348);
                    uint3 rl_58 = T10.Load3(raw_addr(v2211 + 80u, b10));
                    float v2354 = asfloat(rl_58.x);
                    uint v2355 = asuint(v2354);
                    float v2360 = asfloat(rl_58.y);
                    uint v2361 = asuint(v2360);
                    float v2366 = asfloat(rl_58.z);
                    uint v2367 = asuint(v2366);
                    float v2368 = (v2318 * v197);
                    float v2369 = (v2323 * v197);
                    bool v2370 = (v2349 == 0u);
                    float v2371 = (-v2368);
                    float v2372 = mad(v2323, v196, v2371);
                    float v2373 = mad(v2318, v196, v2369);
                    float v2374 = mad(v2306, v2372, v2296);
                    float v2375 = mad(v2312, v2373, v2301);
                    if (v2370)
                    {
                        {
                            uint _p0 = 0u;
                            uint _p1 = v2242;
                            uint _p2 = 0u;
                            uint _p3 = v2213;
                            uint _p4 = v2214;
                            uint _p5 = v2215;
                            uint _p6 = v2216;
                            float _p7 = 1.0f;
                            v2400 = _p0;
                            v2401 = _p1;
                            v2402 = _p2;
                            v2403 = _p3;
                            v2404 = _p4;
                            v2405 = _p5;
                            v2406 = _p6;
                            v2407 = _p7;
                        }
                    }
                    else
                    {
                        uint v2377 = (v2349 & 134217727u);
                        uint v2378 = min(v2377, 606782u);
                        Texture2D<float4> _th_2381 = ResourceDescriptorHeap[v2378]; uint dw_2381, dh_2381, dl_2381; _th_2381.GetDimensions(0u, dw_2381, dh_2381, dl_2381);
                        uint v2382 = dw_2381;
                        uint v2383 = dh_2381;
                        uint v2384 = dl_2381;
                        uint v2385 = (v2382 - 1u);
                        uint v2386 = (v2383 - 1u);
                        uint v2387 = (v2384 - 1u);
                        uint v2388 = (v2385 << 30u);
                        uint v2389 = (v2385 >> 2u) & 16383u;
                        uint v2390 = (v2386 << 14u);
                        uint v2391 = (v2389 | v2390);
                        uint v2392 = (v2387 << 16u);
                        uint v2393 = (2415923116u | v2392);
                        Texture2D<float4> _th_2396 = ResourceDescriptorHeap[v2378]; float4 tx_2396 = _th_2396.Sample(s0, float2(v2374, v2375));
                        float v2397 = tx_2396.x;
                        {
                            uint _p0 = v2388;
                            uint _p1 = v2391;
                            uint _p2 = v2393;
                            uint _p3 = 0u;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            float _p7 = v2397;
                            v2400 = _p0;
                            v2401 = _p1;
                            v2402 = _p2;
                            v2403 = _p3;
                            v2404 = _p4;
                            v2405 = _p5;
                            v2406 = _p6;
                            v2407 = _p7;
                        }
                    }
                    bool v2408 = (v2343 == 0u);
                    if (v2408)
                    {
                        {
                            uint _p0 = v2400;
                            uint _p1 = v2401;
                            uint _p2 = v2402;
                            uint _p3 = v2403;
                            uint _p4 = v2404;
                            uint _p5 = v2405;
                            uint _p6 = v2406;
                            float _p7 = 1.0f;
                            v2433 = _p0;
                            v2434 = _p1;
                            v2435 = _p2;
                            v2436 = _p3;
                            v2437 = _p4;
                            v2438 = _p5;
                            v2439 = _p6;
                            v2440 = _p7;
                        }
                    }
                    else
                    {
                        uint v2410 = (v2343 & 134217727u);
                        uint v2411 = min(v2410, 606782u);
                        Texture2D<float4> _th_2414 = ResourceDescriptorHeap[v2411]; uint dw_2414, dh_2414, dl_2414; _th_2414.GetDimensions(0u, dw_2414, dh_2414, dl_2414);
                        uint v2415 = dw_2414;
                        uint v2416 = dh_2414;
                        uint v2417 = dl_2414;
                        uint v2418 = (v2415 - 1u);
                        uint v2419 = (v2416 - 1u);
                        uint v2420 = (v2417 - 1u);
                        uint v2421 = (v2418 << 30u);
                        uint v2422 = (v2418 >> 2u) & 16383u;
                        uint v2423 = (v2419 << 14u);
                        uint v2424 = (v2422 | v2423);
                        uint v2425 = (v2420 << 16u);
                        uint v2426 = (2415923116u | v2425);
                        Texture2D<float4> _th_2429 = ResourceDescriptorHeap[v2411]; float4 tx_2429 = _th_2429.Sample(s2, float2(v196, v197));
                        float v2430 = tx_2429.x;
                        {
                            uint _p0 = v2421;
                            uint _p1 = v2424;
                            uint _p2 = v2426;
                            uint _p3 = 0u;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            float _p7 = v2430;
                            v2433 = _p0;
                            v2434 = _p1;
                            v2435 = _p2;
                            v2436 = _p3;
                            v2437 = _p4;
                            v2438 = _p5;
                            v2439 = _p6;
                            v2440 = _p7;
                        }
                    }
                    float v2441 = (v2440 * v2271);
                    float v2442 = saturate(v2441);
                    float v2443 = (v2407 * v2266);
                    float v2444 = saturate(v2443);
                    uint v2445 = (v2255 | v2249);
                    uint v2446 = (v2445 | v2261);
                    float v2447 = (v2276 * v2442);
                    float v2448 = log2(v2442);
                    bool v2449 = (v2446 == 0u);
                    float v2450 = (v2286 * v2448);
                    bool v2451 = (v2286 == 0.0f);
                    float v2452 = select(v2451, 0.0f, v2450);
                    float v2453 = exp2(v2452);
                    float v2454 = (v2291 + v2453);
                    float v2455 = (1.0f - v2454);
                    float v2456 = saturate(v2455);
                    float v2457 = (1.0f / v2456);
                    float v2458 = (v2444 * v2457);
                    bool v2459 = (v2444 == 0.0f);
                    float v2460 = select(v2459, 0.0f, v2458);
                    float v2461 = saturate(v2460);
                    float v2462 = (v2337 * v2447);
                    float v2463 = mad(v2462, v2461, v2332);
                    bool v2464 = (v2328 <= v2463);
                    float v2465 = select(v2464, v2463, 0.0f);
                    if (v2449)
                    {
                        {
                            float _p0 = v2220;
                            float _p1 = v2221;
                            float _p2 = v2222;
                            float _p3 = v2223;
                            v2481 = _p0;
                            v2482 = _p1;
                            v2483 = _p2;
                            v2484 = _p3;
                        }
                    }
                    else
                    {
                        float v2467 = (v2169 - v2223);
                        float v2468 = (v2091 - v2221);
                        float v2469 = (v2180 - v2222);
                        float v2470 = select(v2464, v2463, 0.0f);
                        float v2471 = (1.0f - v2470);
                        float v2472 = (v2248 + v2467);
                        float v2473 = (v2254 + v2468);
                        float v2474 = (v2260 + v2469);
                        float v2475 = (v2471 * v2220);
                        float v2476 = mad(v2470, v2472, v2223);
                        float v2477 = mad(v2470, v2473, v2221);
                        float v2478 = mad(v2470, v2474, v2222);
                        {
                            float _p0 = v2475;
                            float _p1 = v2477;
                            float _p2 = v2478;
                            float _p3 = v2476;
                            v2481 = _p0;
                            v2482 = _p1;
                            v2483 = _p2;
                            v2484 = _p3;
                        }
                    }
                    uint v2485 = (1u & v2367);
                    bool v2486 = (v2485 == 1u);
                    bool v2487 = (v2355 == 0u);
                    float v2488 = select(v2486, v2447, v2465);
                    if (v2487)
                    {
                        {
                            uint _p0 = v2433;
                            uint _p1 = v2434;
                            uint _p2 = v2435;
                            uint _p3 = v2436;
                            uint _p4 = v2437;
                            uint _p5 = v2438;
                            uint _p6 = v2439;
                            float _p7 = 0.5f;
                            float _p8 = 0.5f;
                            v2514 = _p0;
                            v2515 = _p1;
                            v2516 = _p2;
                            v2517 = _p3;
                            v2518 = _p4;
                            v2519 = _p5;
                            v2520 = _p6;
                            v2521 = _p7;
                            v2522 = _p8;
                        }
                    }
                    else
                    {
                        uint v2490 = (v2355 & 134217727u);
                        uint v2491 = min(v2490, 606782u);
                        Texture2D<float4> _th_2494 = ResourceDescriptorHeap[v2491]; uint dw_2494, dh_2494, dl_2494; _th_2494.GetDimensions(0u, dw_2494, dh_2494, dl_2494);
                        uint v2495 = dw_2494;
                        uint v2496 = dh_2494;
                        uint v2497 = dl_2494;
                        uint v2498 = (v2495 - 1u);
                        uint v2499 = (v2496 - 1u);
                        uint v2500 = (v2497 - 1u);
                        uint v2501 = (v2498 << 30u);
                        uint v2502 = (v2498 >> 2u) & 16383u;
                        uint v2503 = (v2499 << 14u);
                        uint v2504 = (v2502 | v2503);
                        uint v2505 = (v2500 << 16u);
                        uint v2506 = (2415923116u | v2505);
                        Texture2D<float4> _th_2509 = ResourceDescriptorHeap[v2491]; float4 tx_2509 = _th_2509.Sample(s0, float2(v2374, v2375));
                        float v2510 = tx_2509.x;
                        float v2511 = tx_2509.y;
                        {
                            uint _p0 = v2501;
                            uint _p1 = v2504;
                            uint _p2 = v2506;
                            uint _p3 = 0u;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            float _p7 = v2510;
                            float _p8 = v2511;
                            v2514 = _p0;
                            v2515 = _p1;
                            v2516 = _p2;
                            v2517 = _p3;
                            v2518 = _p4;
                            v2519 = _p5;
                            v2520 = _p6;
                            v2521 = _p7;
                            v2522 = _p8;
                        }
                    }
                    bool v2523 = (v2306 < 0.0f);
                    bool v2524 = (v2306 > 0.0f);
                    bool v2525 = or(v2523, v2524);
                    float v2526 = mad(v2521, 2.0f, -1.0f);
                    float v2527 = (v2281 * v2488);
                    float v2528 = mad(v2522, 2.0f, -1.0f);
                    uint v2529 = (2147483648u & v2307);
                    uint v2530 = (1065353216u | v2529);
                    uint v2531 = select(v2525, v2530, 0u);
                    bool v2532 = (v2312 < 0.0f);
                    bool v2533 = (v2312 > 0.0f);
                    bool v2534 = or(v2532, v2533);
                    float v2535 = (v2527 * v2526);
                    float v2536 = (v2527 * v2528);
                    uint v2537 = (2147483648u & v2313);
                    uint v2538 = (1065353216u | v2537);
                    uint v2539 = select(v2534, v2538, 0u);
                    float v2540 = asfloat(v2531);
                    float v2541 = (v2535 * v2540);
                    float v2542 = asfloat(v2539);
                    float v2543 = (v2536 * v2542);
                    bool v2544 = (v2361 == 0u);
                    float v2545 = (-v2541);
                    float v2546 = mad(v2545, v2318, v2218);
                    float v2547 = mad(v2318, v2543, v2219);
                    v2548 = mad(v2323, v2543, v2546);
                    v2549 = mad(v2323, v2541, v2547);
                    if (v2544)
                    {
                        v2561 = v2217;
                    }
                    else
                    {
                        uint v2551 = (v2361 & 134217727u);
                        uint v2552 = min(v2551, 606782u);
                        Texture2D<float4> _th_2557 = ResourceDescriptorHeap[v2552]; float4 tx_2557 = _th_2557.Sample(s0, float2(v2374, v2375));
                        float v2558 = tx_2557.x;
                        v2561 = v2558;
                    }
                    float v2562 = (v2561 - v2217);
                    uint v2563 = (v2212 + 1u);
                    bool v2564 = (v2563 == v2204);
                    float v2565 = select(v2464, v2463, 0.0f);
                    v2566 = mad(v2562, v2565, v2217);
                    if (v2564)
                    {
                        break;
                    }
                    else
                    {
                        uint v2568 = (v2211 + v2207);
                        uint v2569 = (v2210 + 1u);
                        bool v2570 = (v2569 < 128u);
                        if (!v2570) { discard; return o; }
                        {
                            uint _p0 = v2569;
                            uint _p1 = v2568;
                            uint _p2 = v2563;
                            uint _p3 = v2517;
                            uint _p4 = v2518;
                            uint _p5 = v2519;
                            uint _p6 = v2520;
                            float _p7 = v2566;
                            float _p8 = v2548;
                            float _p9 = v2549;
                            float _p10 = v2481;
                            float _p11 = v2482;
                            float _p12 = v2483;
                            float _p13 = v2484;
                            v2210 = _p0;
                            v2211 = _p1;
                            v2212 = _p2;
                            v2213 = _p3;
                            v2214 = _p4;
                            v2215 = _p5;
                            v2216 = _p6;
                            v2217 = _p7;
                            v2218 = _p8;
                            v2219 = _p9;
                            v2220 = _p10;
                            v2221 = _p11;
                            v2222 = _p12;
                            v2223 = _p13;
                        }
                        continue;
                    }
                }
                {
                    uint _p0 = v2313;
                    uint _p1 = 0u;
                    uint _p2 = v2514;
                    uint _p3 = v2515;
                    uint _p4 = v2516;
                    uint _p5 = v2517;
                    uint _p6 = v2518;
                    uint _p7 = v2519;
                    uint _p8 = v2520;
                    float _p9 = v2566;
                    float _p10 = v2548;
                    float _p11 = v2549;
                    float _p12 = v2481;
                    float _p13 = v2482;
                    float _p14 = v2483;
                    float _p15 = v2484;
                    v2576 = _p0;
                    v2577 = _p1;
                    v2578 = _p2;
                    v2579 = _p3;
                    v2580 = _p4;
                    v2581 = _p5;
                    v2582 = _p6;
                    v2583 = _p7;
                    v2584 = _p8;
                    v2585 = _p9;
                    v2586 = _p10;
                    v2587 = _p11;
                    v2588 = _p12;
                    v2589 = _p13;
                    v2590 = _p14;
                    v2591 = _p15;
                }
            }
        }
        float v2592 = (v2591 - v1552);
        float v2593 = (v2590 - v1551);
        bool v2594 = (v1694 < v2589);
        bool v2595 = (v1694 > v2589);
        bool v2596 = or(v2594, v2595);
        bool v2597 = (v1682 < v2592);
        bool v2598 = (v1682 > v2592);
        bool v2599 = or(v2597, v2598);
        bool v2600 = (v1688 < v2593);
        bool v2601 = (v1688 > v2593);
        bool v2602 = or(v2600, v2601);
        bool v2603 = or(v2599, v2596);
        bool v2604 = or(v2602, v2603);
        bool v2605 = (!v2604);
        if (v2605)
        {
            {
                float _p0 = v1678;
                float _p1 = v1699;
                float _p2 = v1704;
                v2628 = _p0;
                v2629 = _p1;
                v2630 = _p2;
            }
        }
        else
        {
            float v2607 = (v2592 + v2592);
            float v2608 = saturate(v2607);
            float v2609 = saturate(v2589);
            float v2610 = saturate(v2593);
            float4 tx_2622 = T21.Sample(s2, float3(v2608, v2609, v2610));
            float v2623 = tx_2622.x;
            float v2624 = tx_2622.y;
            float v2625 = tx_2622.z;
            {
                float _p0 = v2623;
                float _p1 = v2624;
                float _p2 = v2625;
                v2628 = _p0;
                v2629 = _p1;
                v2630 = _p2;
            }
        }
        float v2631 = (asfloat(0x3f372474u) * v2629);
        bool v2632 = (v1694 < v2091);
        bool v2633 = (v1694 > v2091);
        bool v2634 = or(v2632, v2633);
        bool v2635 = (v1682 < v2169);
        bool v2636 = (v1682 > v2169);
        bool v2637 = or(v2635, v2636);
        bool v2638 = (v1688 < v2180);
        bool v2639 = (v1688 > v2180);
        bool v2640 = or(v2638, v2639);
        float v2641 = mad(asfloat(0x3e59999au), v2628, v2631);
        float v2642 = mad(asfloat(0x3d93a92au), v2630, v2641);
        float v2643 = (v2642 - v2630);
        float v2644 = (v2642 - v2629);
        float v2645 = (v2642 - v2628);
        float v2646 = mad(v2643, v2183, v2630);
        float v2647 = mad(v2644, v2183, v2629);
        float v2648 = mad(v2645, v2183, v2628);
        float v2649 = (v2646 * v1710);
        float v2650 = (v2647 * v1709);
        float v2651 = (v2648 * v1708);
        bool v2652 = or(v2637, v2634);
        bool v2653 = or(v2640, v2652);
        bool v2654 = (!v2653);
        if (v2654)
        {
            {
                float _p0 = v1678;
                float _p1 = v1699;
                float _p2 = v1704;
                v2676 = _p0;
                v2677 = _p1;
                v2678 = _p2;
            }
        }
        else
        {
            float v2656 = (v2169 + v2169);
            float v2657 = saturate(v2656);
            float v2658 = saturate(v2091);
            float4 tx_2670 = T21.Sample(s2, float3(v2657, v2658, v2180));
            float v2671 = tx_2670.x;
            float v2672 = tx_2670.y;
            float v2673 = tx_2670.z;
            {
                float _p0 = v2671;
                float _p1 = v2672;
                float _p2 = v2673;
                v2676 = _p0;
                v2677 = _p1;
                v2678 = _p2;
            }
        }
        float v2679 = (asfloat(0x3f372474u) * v2677);
        uint v2680 = (v1654 & 4u);
        bool v2681 = (v2680 == 0u);
        float v2682 = mad(asfloat(0x3e59999au), v2676, v2679);
        float v2683 = mad(asfloat(0x3d93a92au), v2678, v2682);
        float v2684 = (v2683 - v2676);
        float v2685 = (v2683 - v2677);
        float v2686 = (v2683 - v2678);
        float v2687 = mad(v2684, v2183, v2676);
        float v2688 = mad(v2685, v2183, v2677);
        float v2689 = mad(v2686, v2183, v2678);
        float v2690 = (v2687 * v1708);
        float v2691 = (v2688 * v1709);
        float v2692 = (v2689 * v1710);
        if (v2681)
        {
            {
                uint _p0 = v2576;
                uint _p1 = v2577;
                uint _p2 = v2578;
                uint _p3 = v2579;
                uint _p4 = v2580;
                uint _p5 = v2581;
                uint _p6 = v2582;
                uint _p7 = v2583;
                uint _p8 = v2584;
                uint _p9 = v1683;
                float _p10 = v2586;
                float _p11 = v2587;
                float _p12 = v2692;
                float _p13 = v2691;
                float _p14 = v2690;
                v2967 = _p0;
                v2968 = _p1;
                v2969 = _p2;
                v2970 = _p3;
                v2971 = _p4;
                v2972 = _p5;
                v2973 = _p6;
                v2974 = _p7;
                v2975 = _p8;
                v2976 = _p9;
                v2977 = _p10;
                v2978 = _p11;
                v2979 = _p12;
                v2980 = _p13;
                v2981 = _p14;
            }
        }
        else
        {
            uint rl_59 = T10.Load(raw_addr(20u, b10));
            float v2711 = asfloat(rl_59);
            uint v2712 = asuint(v2711);
            uint v2713 = (v2712 >> 28u);
            bool v2714 = (v2713 == 0u);
            if (v2714)
            {
                {
                    uint _p0 = v2576;
                    uint _p1 = v2577;
                    uint _p2 = v2578;
                    uint _p3 = v2579;
                    uint _p4 = v2580;
                    uint _p5 = v2581;
                    uint _p6 = v2582;
                    uint _p7 = v2583;
                    uint _p8 = v2584;
                    uint _p9 = v1683;
                    float _p10 = v2586;
                    float _p11 = v2587;
                    float _p12 = v2692;
                    float _p13 = v2691;
                    float _p14 = v2690;
                    v2967 = _p0;
                    v2968 = _p1;
                    v2969 = _p2;
                    v2970 = _p3;
                    v2971 = _p4;
                    v2972 = _p5;
                    v2973 = _p6;
                    v2974 = _p7;
                    v2975 = _p8;
                    v2976 = _p9;
                    v2977 = _p10;
                    v2978 = _p11;
                    v2979 = _p12;
                    v2980 = _p13;
                    v2981 = _p14;
                }
            }
            else
            {
                uint v2716 = (v2712 >> 16u) & 4095u;
                uint v2717 = (v2712 & 65535u);
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = v2576;
                    uint _p3 = v1683;
                    uint _p4 = v2717;
                    float _p5 = v2586;
                    float _p6 = v2587;
                    float _p7 = v2692;
                    float _p8 = v2691;
                    float _p9 = v2690;
                    v2719 = _p0;
                    v2720 = _p1;
                    v2721 = _p2;
                    v2722 = _p3;
                    v2723 = _p4;
                    v2724 = _p5;
                    v2725 = _p6;
                    v2726 = _p7;
                    v2727 = _p8;
                    v2728 = _p9;
                }
                uint v2794 = 0u;
                uint v2800 = 0u;
                uint v2806 = 0u;
                uint v2812 = 0u;
                uint v2818 = 0u;
                uint v2824 = 0u;
                uint v2830 = 0u;
                uint v2836 = 0u;
                float v2911 = 0.0f;
                float v2912 = 0.0f;
                float v2913 = 0.0f;
                float v2957 = 0.0f;
                float v2958 = 0.0f;
                while (true) // loop %2718
                {
                    uint4 rl_60 = T10.Load4(raw_addr(v2723, b10));
                    float v2749 = asfloat(rl_60.x);
                    uint v2750 = asuint(v2749);
                    float v2755 = asfloat(rl_60.y);
                    uint v2756 = asuint(v2755);
                    float v2761 = asfloat(rl_60.z);
                    uint v2762 = asuint(v2761);
                    float v2767 = asfloat(rl_60.w);
                    uint v2768 = asuint(v2767);
                    uint4 rl_61 = T10.Load4(raw_addr(v2723 + 16u, b10));
                    float v2773 = asfloat(rl_61.x);
                    float v2778 = asfloat(rl_61.y);
                    float v2783 = asfloat(rl_61.z);
                    uint v2784 = asuint(v2783);
                    float v2789 = asfloat(rl_61.w);
                    uint4 rl_63 = T10.Load4(raw_addr(v2723 + 48u, b10));
                    float v2793 = asfloat(rl_63.x);
                    v2794 = asuint(v2793);
                    float v2799 = asfloat(rl_63.y);
                    v2800 = asuint(v2799);
                    float v2805 = asfloat(rl_63.z);
                    v2806 = asuint(v2805);
                    float v2811 = asfloat(rl_63.w);
                    v2812 = asuint(v2811);
                    uint4 rl_62 = T10.Load4(raw_addr(v2723 + 32u, b10));
                    float v2817 = asfloat(rl_62.x);
                    v2818 = asuint(v2817);
                    float v2823 = asfloat(rl_62.y);
                    v2824 = asuint(v2823);
                    float v2829 = asfloat(rl_62.z);
                    v2830 = asuint(v2829);
                    float v2835 = asfloat(rl_62.w);
                    v2836 = asuint(v2835);
                    uint v2837 = (v2784 >> 8u) & 255u;
                    float v2838 = float(v2837);
                    float v2839 = (v2793 * v197);
                    float v2840 = (v2799 * v197);
                    uint v2841 = (v2784 & 255u);
                    float v2842 = float(v2841);
                    bool v2843 = (v2756 == 0u);
                    float v2844 = (asfloat(0x3b808081u) * v2838);
                    float v2845 = (-v2839);
                    float v2846 = mad(v2799, v196, v2845);
                    float v2847 = mad(v2793, v196, v2840);
                    float v2848 = (asfloat(0x3b808081u) * v2842);
                    float v2849 = mad(v2829, v2846, v2817);
                    float v2850 = mad(v2835, v2847, v2823);
                    if (v2843)
                    {
                        {
                            uint _p0 = v2721;
                            uint _p1 = v2722;
                            float _p2 = 1.0f;
                            v2862 = _p0;
                            v2863 = _p1;
                            v2864 = _p2;
                        }
                    }
                    else
                    {
                        uint v2852 = (v2756 & 134217727u);
                        uint v2853 = min(v2852, 606782u);
                        Texture2D<float4> _th_2858 = ResourceDescriptorHeap[v2853]; float4 tx_2858 = _th_2858.Sample(s0, float2(v2849, v2850));
                        float v2859 = tx_2858.x;
                        {
                            uint _p0 = 0u;
                            uint _p1 = 0u;
                            float _p2 = v2859;
                            v2862 = _p0;
                            v2863 = _p1;
                            v2864 = _p2;
                        }
                    }
                    bool v2865 = (v2750 == 0u);
                    if (v2865)
                    {
                        {
                            uint _p0 = v2862;
                            uint _p1 = v2863;
                            float _p2 = 1.0f;
                            v2877 = _p0;
                            v2878 = _p1;
                            v2879 = _p2;
                        }
                    }
                    else
                    {
                        uint v2867 = (v2750 & 134217727u);
                        uint v2868 = min(v2867, 606782u);
                        Texture2D<float4> _th_2873 = ResourceDescriptorHeap[v2868]; float4 tx_2873 = _th_2873.Sample(s2, float2(v196, v197));
                        float v2874 = tx_2873.x;
                        {
                            uint _p0 = 0u;
                            uint _p1 = 146u;
                            float _p2 = v2874;
                            v2877 = _p0;
                            v2878 = _p1;
                            v2879 = _p2;
                        }
                    }
                    float v2880 = (v2879 * v2778);
                    float v2881 = saturate(v2880);
                    float v2882 = (v2864 * v2773);
                    float v2883 = saturate(v2882);
                    uint v2884 = (v2768 >> 16u) & 255u;
                    float v2885 = float(v2884);
                    uint v2886 = (v2768 >> 24u);
                    float v2887 = float(v2886);
                    float v2888 = (v2844 * v2881);
                    float v2889 = (1.0f - v2848);
                    uint v2890 = (v2768 & 255u);
                    float v2891 = float(v2890);
                    uint v2892 = (v2768 >> 8u) & 255u;
                    float v2893 = float(v2892);
                    float v2894 = (v2888 * v2883);
                    float v2895 = mad(v2848, v2690, v2889);
                    float v2896 = mad(v2848, v2691, v2889);
                    float v2897 = mad(v2848, v2692, v2889);
                    uint v2898 = (1u & v2806);
                    float v2899 = (asfloat(0x3b808081u) * v2894);
                    float v2900 = (asfloat(0x3b808081u) * v2895);
                    float v2901 = (asfloat(0x3b808081u) * v2896);
                    float v2902 = (asfloat(0x3b808081u) * v2897);
                    float v2903 = (v2899 * v2887);
                    float v2904 = (-v2728);
                    float v2905 = mad(v2900, v2891, v2904);
                    float v2906 = (-v2726);
                    float v2907 = mad(v2902, v2885, v2906);
                    float v2908 = (-v2727);
                    float v2909 = mad(v2901, v2893, v2908);
                    bool v2910 = (v2898 == 1u);
                    v2911 = mad(v2903, v2905, v2728);
                    v2912 = mad(v2903, v2907, v2726);
                    v2913 = mad(v2903, v2909, v2727);
                    bool v2914 = (v2762 == 0u);
                    if (v2914)
                    {
                        {
                            uint _p0 = v2877;
                            float _p1 = 0.5f;
                            float _p2 = 0.5f;
                            v2927 = _p0;
                            v2928 = _p1;
                            v2929 = _p2;
                        }
                    }
                    else
                    {
                        uint v2916 = (v2762 & 134217727u);
                        uint v2917 = min(v2916, 606782u);
                        Texture2D<float4> _th_2922 = ResourceDescriptorHeap[v2917]; float4 tx_2922 = _th_2922.Sample(s0, float2(v2849, v2850));
                        float v2923 = tx_2922.x;
                        float v2924 = tx_2922.y;
                        {
                            uint _p0 = 0u;
                            float _p1 = v2923;
                            float _p2 = v2924;
                            v2927 = _p0;
                            v2928 = _p1;
                            v2929 = _p2;
                        }
                    }
                    uint v2930 = (2147483648u & v2830);
                    uint v2931 = (1065353216u | v2930);
                    bool v2932 = (v2829 < 0.0f);
                    bool v2933 = (v2829 > 0.0f);
                    bool v2934 = or(v2932, v2933);
                    uint v2935 = (2147483648u & v2836);
                    uint v2936 = (1065353216u | v2935);
                    float v2937 = mad(v2928, 2.0f, -1.0f);
                    float v2938 = mad(v2929, 2.0f, -1.0f);
                    float v2939 = select(v2910, v2888, v2894);
                    float v2940 = (v2789 * v2939);
                    uint v2941 = select(v2934, v2931, 0u);
                    bool v2942 = (v2835 < 0.0f);
                    bool v2943 = (v2835 > 0.0f);
                    bool v2944 = or(v2942, v2943);
                    uint v2945 = (v2720 + 1u);
                    float v2946 = (v2940 * v2938);
                    float v2947 = (v2940 * v2937);
                    uint v2948 = select(v2944, v2936, 0u);
                    bool v2949 = (v2945 == v2713);
                    float v2950 = asfloat(v2941);
                    float v2951 = (v2947 * v2950);
                    float v2952 = asfloat(v2948);
                    float v2953 = (v2946 * v2952);
                    float v2954 = (-v2951);
                    float v2955 = mad(v2954, v2793, v2724);
                    float v2956 = mad(v2793, v2953, v2725);
                    v2957 = mad(v2799, v2953, v2955);
                    v2958 = mad(v2799, v2951, v2956);
                    if (v2949)
                    {
                        break;
                    }
                    else
                    {
                        uint v2960 = (v2723 + v2716);
                        uint v2961 = (v2719 + 1u);
                        bool v2962 = (v2961 < 128u);
                        if (!v2962) { discard; return o; }
                        {
                            uint _p0 = v2961;
                            uint _p1 = v2945;
                            uint _p2 = v2927;
                            uint _p3 = v2878;
                            uint _p4 = v2960;
                            float _p5 = v2957;
                            float _p6 = v2958;
                            float _p7 = v2912;
                            float _p8 = v2913;
                            float _p9 = v2911;
                            v2719 = _p0;
                            v2720 = _p1;
                            v2721 = _p2;
                            v2722 = _p3;
                            v2723 = _p4;
                            v2724 = _p5;
                            v2725 = _p6;
                            v2726 = _p7;
                            v2727 = _p8;
                            v2728 = _p9;
                        }
                        continue;
                    }
                }
                {
                    uint _p0 = v2927;
                    uint _p1 = v2794;
                    uint _p2 = v2800;
                    uint _p3 = v2806;
                    uint _p4 = v2812;
                    uint _p5 = v2818;
                    uint _p6 = v2824;
                    uint _p7 = v2830;
                    uint _p8 = v2836;
                    uint _p9 = v2878;
                    float _p10 = v2957;
                    float _p11 = v2958;
                    float _p12 = v2912;
                    float _p13 = v2913;
                    float _p14 = v2911;
                    v2967 = _p0;
                    v2968 = _p1;
                    v2969 = _p2;
                    v2970 = _p3;
                    v2971 = _p4;
                    v2972 = _p5;
                    v2973 = _p6;
                    v2974 = _p7;
                    v2975 = _p8;
                    v2976 = _p9;
                    v2977 = _p10;
                    v2978 = _p11;
                    v2979 = _p12;
                    v2980 = _p13;
                    v2981 = _p14;
                }
            }
        }
        uint v2982 = (v1654 & 8u);
        bool v2983 = (v2982 == 0u);
        if (v2983)
        {
            {
                uint _p0 = v2967;
                uint _p1 = v2969;
                float _p2 = v2979;
                float _p3 = v2980;
                float _p4 = v2981;
                v3194 = _p0;
                v3195 = _p1;
                v3196 = _p2;
                v3197 = _p3;
                v3198 = _p4;
            }
        }
        else
        {
            uint rl_64 = T10.Load(raw_addr(24u, b10));
            float v3002 = asfloat(rl_64);
            uint v3003 = asuint(v3002);
            uint v3004 = (v3003 >> 28u);
            bool v3005 = (v3004 == 0u);
            if (v3005)
            {
                {
                    uint _p0 = v2967;
                    uint _p1 = v2969;
                    float _p2 = v2979;
                    float _p3 = v2980;
                    float _p4 = v2981;
                    v3194 = _p0;
                    v3195 = _p1;
                    v3196 = _p2;
                    v3197 = _p3;
                    v3198 = _p4;
                }
            }
            else
            {
                uint v3007 = (v3003 >> 16u) & 4095u;
                uint v3008 = (v3003 & 65535u);
                {
                    uint _p0 = 0u;
                    uint _p1 = v2967;
                    uint _p2 = 0u;
                    uint _p3 = v3008;
                    float _p4 = v2979;
                    float _p5 = v2980;
                    float _p6 = v2981;
                    v3010 = _p0;
                    v3011 = _p1;
                    v3012 = _p2;
                    v3013 = _p3;
                    v3014 = _p4;
                    v3015 = _p5;
                    v3016 = _p6;
                }
                uint v3176 = 0u;
                float v3183 = 0.0f;
                float v3184 = 0.0f;
                float v3185 = 0.0f;
                while (true) // loop %3009
                {
                    uint4 rl_65 = T10.Load4(raw_addr(v3013, b10));
                    float v3037 = asfloat(rl_65.x);
                    uint v3038 = asuint(v3037);
                    float v3043 = asfloat(rl_65.y);
                    uint v3044 = asuint(v3043);
                    float v3049 = asfloat(rl_65.z);
                    float v3054 = asfloat(rl_65.w);
                    uint v3055 = asuint(v3054);
                    uint2 rl_66 = T10.Load2(raw_addr(v3013 + 40u, b10));
                    float v3059 = asfloat(rl_66.x);
                    uint v3060 = asuint(v3059);
                    float v3065 = asfloat(rl_66.y);
                    uint v3066 = (v3038 & 255u);
                    float v3067 = float(v3066);
                    uint v3068 = (v3038 >> 8u) & 255u;
                    float v3069 = float(v3068);
                    uint v3070 = (v3038 >> 16u) & 255u;
                    float v3071 = float(v3070);
                    uint v3072 = (v3055 & 255u);
                    float v3073 = float(v3072);
                    bool v3074 = (v3060 == 0u);
                    float v3075 = (asfloat(0x3b808081u) * v3067);
                    uint v3076 = (v3038 >> 24u);
                    float v3077 = float(v3076);
                    uint v3078 = (v3055 >> 8u) & 255u;
                    float v3079 = float(v3078);
                    float v3080 = (asfloat(0x3b808081u) * v3069);
                    float v3081 = (asfloat(0x3b808081u) * v3071);
                    float v3082 = (asfloat(0x3b808081u) * v3073);
                    if (v3074)
                    {
                        {
                            uint _p0 = v3011;
                            float _p1 = 1.0f;
                            v3147 = _p0;
                            v3148 = _p1;
                        }
                    }
                    else
                    {
                        uint2 rl_68 = T10.Load2(raw_addr(v3013 + 32u, b10));
                        float v3105 = asfloat(rl_68.x);
                        float v3110 = asfloat(rl_68.y);
                        uint4 rl_67 = T10.Load4(raw_addr(v3013 + 16u, b10));
                        float v3114 = asfloat(rl_67.x);
                        float v3119 = asfloat(rl_67.y);
                        float v3124 = asfloat(rl_67.z);
                        float v3129 = asfloat(rl_67.w);
                        float v3130 = (v3110 * v197);
                        float v3131 = (v3105 * v197);
                        float v3132 = mad(v3105, v196, v3130);
                        float v3133 = (-v3131);
                        float v3134 = mad(v3110, v196, v3133);
                        float v3135 = mad(v3129, v3132, v3119);
                        float v3136 = mad(v3124, v3134, v3114);
                        uint v3137 = (v3060 & 134217727u);
                        uint v3138 = min(v3137, 606782u);
                        Texture2D<float4> _th_3143 = ResourceDescriptorHeap[v3138]; float4 tx_3143 = _th_3143.Sample(s0, float2(v3136, v3135));
                        float v3144 = tx_3143.x;
                        {
                            uint _p0 = 0u;
                            float _p1 = v3144;
                            v3147 = _p0;
                            v3148 = _p1;
                        }
                    }
                    bool v3149 = (v3044 == 0u);
                    if (v3149)
                    {
                        {
                            uint _p0 = v3147;
                            float _p1 = 1.0f;
                            v3161 = _p0;
                            v3162 = _p1;
                        }
                    }
                    else
                    {
                        uint v3151 = (v3044 & 134217727u);
                        uint v3152 = min(v3151, 606782u);
                        Texture2D<float4> _th_3157 = ResourceDescriptorHeap[v3152]; float4 tx_3157 = _th_3157.Sample(s2, float2(v196, v197));
                        float v3158 = tx_3157.x;
                        {
                            uint _p0 = 146u;
                            float _p1 = v3158;
                            v3161 = _p0;
                            v3162 = _p1;
                        }
                    }
                    float v3163 = (v3162 * v3049);
                    float v3164 = saturate(v3163);
                    float v3165 = (1.0f - v3082);
                    float v3166 = (asfloat(0x37810183u) * v3077);
                    float v3167 = (v3166 * v3079);
                    float v3168 = mad(v3082, v2690, v3165);
                    float v3169 = (v3167 * v3164);
                    float v3170 = (v3148 * v3065);
                    float v3171 = saturate(v3170);
                    float v3172 = mad(v3082, v2691, v3165);
                    float v3173 = mad(v3082, v2692, v3165);
                    float v3174 = (-v3016);
                    float v3175 = mad(v3075, v3168, v3174);
                    v3176 = (v3012 + 1u);
                    float v3177 = (v3169 * v3171);
                    float v3178 = (-v3015);
                    float v3179 = mad(v3080, v3172, v3178);
                    float v3180 = (-v3014);
                    float v3181 = mad(v3081, v3173, v3180);
                    bool v3182 = (v3176 == v3004);
                    v3183 = mad(v3177, v3175, v3016);
                    v3184 = mad(v3177, v3179, v3015);
                    v3185 = mad(v3177, v3181, v3014);
                    if (v3182)
                    {
                        break;
                    }
                    else
                    {
                        uint v3187 = (v3013 + v3007);
                        uint v3188 = (v3010 + 1u);
                        bool v3189 = (v3188 < 128u);
                        if (!v3189) { discard; return o; }
                        {
                            uint _p0 = v3188;
                            uint _p1 = v3161;
                            uint _p2 = v3176;
                            uint _p3 = v3187;
                            float _p4 = v3185;
                            float _p5 = v3184;
                            float _p6 = v3183;
                            v3010 = _p0;
                            v3011 = _p1;
                            v3012 = _p2;
                            v3013 = _p3;
                            v3014 = _p4;
                            v3015 = _p5;
                            v3016 = _p6;
                        }
                        continue;
                    }
                }
                {
                    uint _p0 = v3161;
                    uint _p1 = v3176;
                    float _p2 = v3185;
                    float _p3 = v3184;
                    float _p4 = v3183;
                    v3194 = _p0;
                    v3195 = _p1;
                    v3196 = _p2;
                    v3197 = _p3;
                    v3198 = _p4;
                }
            }
        }
        uint v3217 = sz_T11;
        uint v3218 = (v3217 >> 8u);
        uint v3236 = sz_T12;
        uint v3237 = (v3236 >> 7u);
        uint v3238 = (v228 << 8u);
        float v3239 = (v3198 - v2651);
        float v3240 = (v3197 - v2650);
        float v3241 = (v3196 - v2649);
        float v3242 = saturate(v2588);
        float v3243 = (v2651 - v890);
        float v3244 = (v2650 - v891);
        float v3245 = (v2649 - v892);
        float v3246 = mad(v3242, v3239, v3243);
        float v3247 = mad(v3242, v3240, v3244);
        float v3248 = mad(v3242, v3241, v3245);
        float v3249 = mad(v3246, v1718, v890);
        float v3250 = mad(v3247, v1718, v891);
        float v3251 = mad(v3248, v1718, v892);
        uint rl_69 = T12.Load(raw_addr(72u, b12));
        float v3254 = asfloat(rl_69);
        uint v3255 = asuint(v3254);
        uint v3256 = (v3255 << 2u);
        uint v3257 = (v3238 + v3256);
        uint rl_70 = T11.Load(raw_addr(v3257, b11));
        float v3262 = asfloat(rl_70);
        uint v3263 = asuint(v3262);
        bool v3264 = (int(v3263) < 0);
        bool v3265 = (int(v3263) > -1);
        if (v3265)
        {
            {
                uint _p0 = v3263;
                uint _p1 = v3218;
                v3303 = _p0;
                v3304 = _p1;
            }
        }
        else
        {
            uint v3267 = (v329 >> 16u) & 255u;
            bool v3268 = (v3267 == 255u);
            if (v3268)
            {
                {
                    uint _p0 = v3218;
                    uint _p1 = v3263;
                    v3299 = _p0;
                    v3300 = _p1;
                }
            }
            else
            {
                uint v3288 = sz_T11;
                uint v3289 = (v3288 >> 8u);
                uint v3290 = (v3267 << 2u);
                uint v3291 = (v3238 + v3290);
                uint rl_71 = T11.Load(raw_addr(v3291, b11));
                float v3295 = asfloat(rl_71);
                uint v3296 = asuint(v3295);
                {
                    uint _p0 = v3289;
                    uint _p1 = v3296;
                    v3299 = _p0;
                    v3300 = _p1;
                }
            }
            {
                uint _p0 = v3300;
                uint _p1 = v3299;
                v3303 = _p0;
                v3304 = _p1;
            }
        }
        bool v3305 = (int(v3303) < 0);
        if (v3305)
        {
            {
                uint _p0 = 0u;
                uint _p1 = 0u;
                uint _p2 = v3304;
                uint _p3 = 0u;
                uint _p4 = 0u;
                uint _p5 = 0u;
                uint _p6 = v3237;
                uint _p7 = 0u;
                uint _p8 = v3194;
                uint _p9 = v2968;
                uint _p10 = v3195;
                uint _p11 = v2970;
                uint _p12 = v2971;
                uint _p13 = v2976;
                uint _p14 = 0u;
                v3405 = _p0;
                v3406 = _p1;
                v3407 = _p2;
                v3408 = _p3;
                v3409 = _p4;
                v3410 = _p5;
                v3411 = _p6;
                v3412 = _p7;
                v3413 = _p8;
                v3414 = _p9;
                v3415 = _p10;
                v3416 = _p11;
                v3417 = _p12;
                v3418 = _p13;
                v3419 = _p14;
            }
        }
        else
        {
            uint v3307 = (v3303 * 100u);
            uint3 rl_72 = T3.Load3(raw_addr(v3307, b3));
            float v3316 = asfloat(rl_72.x);
            uint v3317 = asuint(v3316);
            float v3321 = asfloat(rl_72.z);
            uint v3322 = asuint(v3321);
            uint rl_73 = T3.Load(raw_addr(v3307 + 32u, b3));
            float v3326 = asfloat(rl_73);
            uint v3327 = asuint(v3326);
            uint4 rl_74 = T3.Load4(raw_addr(v3307 + 52u, b3));
            float v3333 = asfloat(rl_74.x);
            uint v3334 = asuint(v3333);
            float v3339 = asfloat(rl_74.y);
            uint v3340 = asuint(v3339);
            float v3345 = asfloat(rl_74.z);
            uint v3346 = asuint(v3345);
            float v3351 = asfloat(rl_74.w);
            uint v3352 = asuint(v3351);
            uint4 rl_75 = T3.Load4(raw_addr(v3307 + 68u, b3));
            float v3357 = asfloat(rl_75.x);
            uint v3358 = asuint(v3357);
            float v3363 = asfloat(rl_75.y);
            uint v3364 = asuint(v3363);
            float v3369 = asfloat(rl_75.z);
            uint v3370 = asuint(v3369);
            float v3375 = asfloat(rl_75.w);
            uint v3376 = asuint(v3375);
            uint4 rl_76 = T3.Load4(raw_addr(v3307 + 84u, b3));
            float v3380 = asfloat(rl_76.x);
            uint v3381 = asuint(v3380);
            float v3386 = asfloat(rl_76.y);
            uint v3387 = asuint(v3386);
            float v3392 = asfloat(rl_76.z);
            uint v3393 = asuint(v3392);
            float v3398 = asfloat(rl_76.w);
            uint v3399 = asuint(v3398);
            uint v3400 = (v3322 | v3317);
            bool v3401 = (v3400 != 0u);
            uint v3402 = select(v3401, 4294967295u, 0u);
            {
                uint _p0 = v3334;
                uint _p1 = v3340;
                uint _p2 = v3346;
                uint _p3 = v3352;
                uint _p4 = v3358;
                uint _p5 = v3364;
                uint _p6 = v3370;
                uint _p7 = v3376;
                uint _p8 = v3317;
                uint _p9 = v3381;
                uint _p10 = v3387;
                uint _p11 = v3393;
                uint _p12 = v3399;
                uint _p13 = v3327;
                uint _p14 = v3402;
                v3405 = _p0;
                v3406 = _p1;
                v3407 = _p2;
                v3408 = _p3;
                v3409 = _p4;
                v3410 = _p5;
                v3411 = _p6;
                v3412 = _p7;
                v3413 = _p8;
                v3414 = _p9;
                v3415 = _p10;
                v3416 = _p11;
                v3417 = _p12;
                v3418 = _p13;
                v3419 = _p14;
            }
        }
        bool v3420 = (4294967295u == v3419);
        bool v3421 = (v3413 == 0u);
        bool v3422 = (!v3420);
        bool v3423 = or(v3421, v3422);
        if (v3423)
        {
            {
                uint _p0 = v3413;
                uint _p1 = v2972;
                uint _p2 = v2973;
                uint _p3 = v2974;
                uint _p4 = v2975;
                float _p5 = v3249;
                float _p6 = v3250;
                float _p7 = v3251;
                v3737 = _p0;
                v3738 = _p1;
                v3739 = _p2;
                v3740 = _p3;
                v3741 = _p4;
                v3742 = _p5;
                v3743 = _p6;
                v3744 = _p7;
            }
        }
        else
        {
            uint v3425 = (v3412 & 1048576u);
            bool v3426 = (v3425 == 0u);
            if (v3426)
            {
                uint v3441 = (v3413 & 134217727u);
                uint v3442 = min(v3441, 606782u);
                Texture2D<float4> _th_3445 = ResourceDescriptorHeap[v3442]; float4 tx_3445 = _th_3445.Sample(smp80, float2(v198, v199));
                float v3446 = tx_3445.x;
                float v3447 = tx_3445.y;
                float v3448 = tx_3445.z;
                float v3449 = tx_3445.w;
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = 0u;
                    uint _p3 = 0u;
                    uint _p4 = 0u;
                    float _p5 = v3446;
                    float _p6 = v3447;
                    float _p7 = v3448;
                    float _p8 = v3449;
                    v3451 = _p0;
                    v3452 = _p1;
                    v3453 = _p2;
                    v3454 = _p3;
                    v3455 = _p4;
                    v3456 = _p5;
                    v3457 = _p6;
                    v3458 = _p7;
                    v3459 = _p8;
                }
            }
            else
            {
                uint v3428 = (v3413 & 255u);
                float v3429 = float(v3428);
                uint v3430 = (v3413 >> 8u) & 255u;
                float v3431 = float(v3430);
                uint v3432 = (v3413 >> 16u) & 255u;
                float v3433 = float(v3432);
                uint v3434 = (v3413 >> 24u);
                float v3435 = float(v3434);
                float v3436 = (asfloat(0x3b808081u) * v3429);
                float v3437 = (asfloat(0x3b808081u) * v3431);
                float v3438 = (asfloat(0x3b808081u) * v3433);
                float v3439 = (asfloat(0x3b808081u) * v3435);
                {
                    uint _p0 = v3413;
                    uint _p1 = v2972;
                    uint _p2 = v2973;
                    uint _p3 = v2974;
                    uint _p4 = v2975;
                    float _p5 = v3436;
                    float _p6 = v3437;
                    float _p7 = v3438;
                    float _p8 = v3439;
                    v3451 = _p0;
                    v3452 = _p1;
                    v3453 = _p2;
                    v3454 = _p3;
                    v3455 = _p4;
                    v3456 = _p5;
                    v3457 = _p6;
                    v3458 = _p7;
                    v3459 = _p8;
                }
            }
            uint v3460 = (v3418 >> 24u);
            float v3461 = float(v3460);
            float v3462 = (asfloat(0x3b808081u) * v3459);
            uint v3463 = (v3412 & 4096u);
            bool v3464 = (v3463 != 0u);
            float v3465 = (v3462 * v3461);
            if (v3464)
            {
                {
                    uint _p0 = v3451;
                    uint _p1 = v3452;
                    uint _p2 = v3453;
                    uint _p3 = v3454;
                    uint _p4 = v3455;
                    float _p5 = v3249;
                    float _p6 = v3250;
                    float _p7 = v3251;
                    v3737 = _p0;
                    v3738 = _p1;
                    v3739 = _p2;
                    v3740 = _p3;
                    v3741 = _p4;
                    v3742 = _p5;
                    v3743 = _p6;
                    v3744 = _p7;
                }
            }
            else
            {
                bool v3467 = (v3406 < 16777216u);
                if (v3467)
                {
                    {
                        float _p0 = 0.0f;
                        float _p1 = 0.0f;
                        float _p2 = 0.0f;
                        float _p3 = 0.0f;
                        float _p4 = v3456;
                        float _p5 = v3458;
                        float _p6 = v3457;
                        v3520 = _p0;
                        v3521 = _p1;
                        v3522 = _p2;
                        v3523 = _p3;
                        v3524 = _p4;
                        v3525 = _p5;
                        v3526 = _p6;
                    }
                }
                else
                {
                    uint v3469 = (v3406 & 255u);
                    float v3470 = float(v3469);
                    uint v3471 = (v3406 >> 8u) & 255u;
                    float v3472 = float(v3471);
                    uint v3473 = (v3406 >> 16u) & 255u;
                    float v3474 = float(v3473);
                    uint v3475 = (v3406 >> 24u);
                    float v3476 = float(v3475);
                    bool v3477 = (0.5f > v3457);
                    if (v3477)
                    {
                        uint v3494 = (v3405 & 255u);
                        float v3495 = float(v3494);
                        uint v3496 = (v3405 >> 8u) & 255u;
                        float v3497 = float(v3496);
                        uint v3498 = (v3405 >> 16u) & 255u;
                        float v3499 = float(v3498);
                        float v3500 = (v3457 + v3457);
                        float v3501 = (v3470 - v3495);
                        float v3502 = (v3472 - v3497);
                        float v3503 = (v3474 - v3499);
                        float v3504 = mad(v3501, v3500, v3495);
                        float v3505 = mad(v3502, v3500, v3497);
                        float v3506 = mad(v3503, v3500, v3499);
                        {
                            float _p0 = v3504;
                            float _p1 = v3505;
                            float _p2 = v3506;
                            v3508 = _p0;
                            v3509 = _p1;
                            v3510 = _p2;
                        }
                    }
                    else
                    {
                        uint v3479 = (v3407 >> 16u) & 255u;
                        float v3480 = float(v3479);
                        uint v3481 = (v3407 >> 8u) & 255u;
                        float v3482 = float(v3481);
                        uint v3483 = (v3407 & 255u);
                        float v3484 = float(v3483);
                        float v3485 = (v3457 + -0.5f);
                        float v3486 = (v3485 * 2.0f);
                        float v3487 = (v3480 - v3474);
                        float v3488 = (v3482 - v3472);
                        float v3489 = (v3484 - v3470);
                        float v3490 = mad(v3487, v3486, v3474);
                        float v3491 = mad(v3488, v3486, v3472);
                        float v3492 = mad(v3489, v3486, v3470);
                        {
                            float _p0 = v3492;
                            float _p1 = v3491;
                            float _p2 = v3490;
                            v3508 = _p0;
                            v3509 = _p1;
                            v3510 = _p2;
                        }
                    }
                    float v3511 = (asfloat(0x3b808081u) * v3510);
                    float v3512 = (asfloat(0x3b808081u) * v3476);
                    float v3513 = (asfloat(0x3b808081u) * v3509);
                    float v3514 = (asfloat(0x3b808081u) * v3508);
                    float v3515 = (v3511 * v3512);
                    float v3516 = (v3513 * v3512);
                    float v3517 = (v3514 * v3512);
                    {
                        float _p0 = v3515;
                        float _p1 = v3465;
                        float _p2 = v3516;
                        float _p3 = v3517;
                        float _p4 = v3517;
                        float _p5 = v3515;
                        float _p6 = v3516;
                        v3520 = _p0;
                        v3521 = _p1;
                        v3522 = _p2;
                        v3523 = _p3;
                        v3524 = _p4;
                        v3525 = _p5;
                        v3526 = _p6;
                    }
                }
                bool v3527 = (v3410 < 16777216u);
                bool _run_3592 = false;
                if (v3527)
                {
                    bool v3590 = (v3415 < 16777216u);
                    if (v3590)
                    {
                        {
                            float _p0 = v3465;
                            float _p1 = v3524;
                            float _p2 = v3525;
                            float _p3 = v3526;
                            v3656 = _p0;
                            v3657 = _p1;
                            v3658 = _p2;
                            v3659 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v3520;
                            float _p1 = v3521;
                            float _p2 = v3522;
                            float _p3 = v3523;
                            v3593 = _p0;
                            v3594 = _p1;
                            v3595 = _p2;
                            v3596 = _p3;
                        }
                        _run_3592 = true;
                    }
                }
                else
                {
                    uint v3529 = (v3410 & 255u);
                    float v3530 = float(v3529);
                    uint v3531 = (v3410 >> 8u) & 255u;
                    float v3532 = float(v3531);
                    uint v3533 = (v3410 >> 16u) & 255u;
                    float v3534 = float(v3533);
                    uint v3535 = (v3410 >> 24u);
                    float v3536 = float(v3535);
                    bool v3537 = (0.5f > v3457);
                    if (v3537)
                    {
                        uint v3554 = (v3409 & 255u);
                        float v3555 = float(v3554);
                        uint v3556 = (v3409 >> 8u) & 255u;
                        float v3557 = float(v3556);
                        uint v3558 = (v3409 >> 16u) & 255u;
                        float v3559 = float(v3558);
                        float v3560 = (v3457 + v3457);
                        float v3561 = (v3530 - v3555);
                        float v3562 = (v3532 - v3557);
                        float v3563 = (v3534 - v3559);
                        float v3564 = mad(v3561, v3560, v3555);
                        float v3565 = mad(v3562, v3560, v3557);
                        float v3566 = mad(v3563, v3560, v3559);
                        {
                            float _p0 = v3564;
                            float _p1 = v3565;
                            float _p2 = v3566;
                            v3568 = _p0;
                            v3569 = _p1;
                            v3570 = _p2;
                        }
                    }
                    else
                    {
                        uint v3539 = (v3411 >> 16u) & 255u;
                        float v3540 = float(v3539);
                        uint v3541 = (v3411 >> 8u) & 255u;
                        float v3542 = float(v3541);
                        uint v3543 = (v3411 & 255u);
                        float v3544 = float(v3543);
                        float v3545 = (v3457 + -0.5f);
                        float v3546 = (v3545 * 2.0f);
                        float v3547 = (v3540 - v3534);
                        float v3548 = (v3542 - v3532);
                        float v3549 = (v3544 - v3530);
                        float v3550 = mad(v3547, v3546, v3534);
                        float v3551 = mad(v3548, v3546, v3532);
                        float v3552 = mad(v3549, v3546, v3530);
                        {
                            float _p0 = v3552;
                            float _p1 = v3551;
                            float _p2 = v3550;
                            v3568 = _p0;
                            v3569 = _p1;
                            v3570 = _p2;
                        }
                    }
                    float v3571 = (asfloat(0x3b808081u) * v3536);
                    float v3572 = (asfloat(0x3b808081u) * v3569);
                    float v3573 = (asfloat(0x3b808081u) * v3570);
                    float v3574 = (asfloat(0x3b808081u) * v3568);
                    float v3575 = max(v3521, v3456);
                    float v3576 = (v3571 * v3456);
                    float v3577 = (-v3571);
                    float v3578 = mad(v3577, v3456, 1.0f);
                    float v3579 = min(v3575, v3465);
                    float v3580 = (v3573 * v3576);
                    float v3581 = (v3572 * v3576);
                    float v3582 = (v3576 * v3574);
                    float v3583 = mad(v3578, v3520, v3580);
                    float v3584 = mad(v3578, v3522, v3581);
                    float v3585 = mad(v3578, v3523, v3582);
                    bool v3586 = (v3415 < 16777216u);
                    if (v3586)
                    {
                        {
                            float _p0 = v3579;
                            float _p1 = v3585;
                            float _p2 = v3583;
                            float _p3 = v3584;
                            v3656 = _p0;
                            v3657 = _p1;
                            v3658 = _p2;
                            v3659 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v3583;
                            float _p1 = v3579;
                            float _p2 = v3584;
                            float _p3 = v3585;
                            v3593 = _p0;
                            v3594 = _p1;
                            v3595 = _p2;
                            v3596 = _p3;
                        }
                        _run_3592 = true;
                    }
                }
                if (_run_3592)
                {
                    uint v3597 = (v3415 & 255u);
                    float v3598 = float(v3597);
                    uint v3599 = (v3415 >> 8u) & 255u;
                    float v3600 = float(v3599);
                    uint v3601 = (v3415 >> 16u) & 255u;
                    float v3602 = float(v3601);
                    uint v3603 = (v3415 >> 24u);
                    float v3604 = float(v3603);
                    bool v3605 = (0.5f > v3457);
                    if (v3605)
                    {
                        uint v3622 = (v3414 & 255u);
                        float v3623 = float(v3622);
                        uint v3624 = (v3414 >> 8u) & 255u;
                        float v3625 = float(v3624);
                        uint v3626 = (v3414 >> 16u) & 255u;
                        float v3627 = float(v3626);
                        float v3628 = (v3457 + v3457);
                        float v3629 = (v3598 - v3623);
                        float v3630 = (v3600 - v3625);
                        float v3631 = (v3602 - v3627);
                        float v3632 = mad(v3629, v3628, v3623);
                        float v3633 = mad(v3630, v3628, v3625);
                        float v3634 = mad(v3631, v3628, v3627);
                        {
                            float _p0 = v3634;
                            float _p1 = v3633;
                            float _p2 = v3632;
                            v3636 = _p0;
                            v3637 = _p1;
                            v3638 = _p2;
                        }
                    }
                    else
                    {
                        uint v3607 = (v3416 >> 16u) & 255u;
                        float v3608 = float(v3607);
                        uint v3609 = (v3416 >> 8u) & 255u;
                        float v3610 = float(v3609);
                        uint v3611 = (v3416 & 255u);
                        float v3612 = float(v3611);
                        float v3613 = (v3457 + -0.5f);
                        float v3614 = (v3613 * 2.0f);
                        float v3615 = (v3608 - v3602);
                        float v3616 = (v3610 - v3600);
                        float v3617 = (v3612 - v3598);
                        float v3618 = mad(v3615, v3614, v3602);
                        float v3619 = mad(v3616, v3614, v3600);
                        float v3620 = mad(v3617, v3614, v3598);
                        {
                            float _p0 = v3618;
                            float _p1 = v3619;
                            float _p2 = v3620;
                            v3636 = _p0;
                            v3637 = _p1;
                            v3638 = _p2;
                        }
                    }
                    float v3639 = (asfloat(0x3b808081u) * v3604);
                    float v3640 = (asfloat(0x3b808081u) * v3638);
                    float v3641 = (asfloat(0x3b808081u) * v3637);
                    float v3642 = (asfloat(0x3b808081u) * v3636);
                    float v3643 = (v3639 * v3458);
                    float v3644 = (-v3639);
                    float v3645 = mad(v3644, v3458, 1.0f);
                    float v3646 = (v3643 * v3640);
                    float v3647 = (v3641 * v3643);
                    float v3648 = (v3642 * v3643);
                    float v3649 = max(v3594, v3458);
                    float v3650 = mad(v3645, v3596, v3646);
                    float v3651 = mad(v3645, v3595, v3647);
                    float v3652 = mad(v3645, v3593, v3648);
                    float v3653 = min(v3649, v3465);
                    {
                        float _p0 = v3653;
                        float _p1 = v3650;
                        float _p2 = v3652;
                        float _p3 = v3651;
                        v3656 = _p0;
                        v3657 = _p1;
                        v3658 = _p2;
                        v3659 = _p3;
                    }
                }
                float v3660 = asfloat(v3408);
                bool v3661 = (v3660 == 1.0f);
                if (v3661)
                {
                    {
                        float _p0 = v3657;
                        float _p1 = v3658;
                        float _p2 = v3659;
                        v3709 = _p0;
                        v3710 = _p1;
                        v3711 = _p2;
                    }
                }
                else
                {
                    float v3663 = max(v3659, v3658);
                    float v3664 = min(v3659, v3658);
                    bool v3665 = (v3659 < v3658);
                    float v3666 = min(v3657, v3663);
                    float v3667 = max(v3657, v3663);
                    float v3668 = select(v3665, -1.0f, 0.0f);
                    float v3669 = select(v3665, asfloat(0x3f2aaaabu), asfloat(0xbeaaaaabu));
                    float v3670 = min(v3666, v3664);
                    bool v3671 = (v3657 < v3663);
                    float v3672 = (v3666 - v3664);
                    float v3673 = (v3667 - v3670);
                    float v3674 = select(v3671, v3669, v3668);
                    float v3675 = (asfloat(0x2edbe6ffu) + v3667);
                    float v3676 = mad(asfloat(0x40c00000u), v3673, asfloat(0x2edbe6ffu));
                    float v3677 = (1.0f / v3675);
                    float v3678 = (1.0f / v3676);
                    float v3679 = (v3673 * v3677);
                    bool v3680 = (v3673 == 0.0f);
                    float v3681 = select(v3680, 0.0f, v3679);
                    float v3682 = mad(v3672, v3678, v3674);
                    float v3683 = asfloat(v3408);
                    float v3684 = (v3683 * v3681);
                    float v3685 = abs(v3682);
                    float v3686 = mad(v3685, asfloat(0x40c00000u), -3.0f);
                    float v3687 = mad(asfloat(0x40c00000u), v3685, -2.0f);
                    float v3688 = mad(asfloat(0x40c00000u), v3685, -4.0f);
                    float v3689 = abs(v3686);
                    float v3690 = (v3689 + -1.0f);
                    float v3691 = saturate(v3690);
                    float v3692 = abs(v3687);
                    float v3693 = (2.0f - v3692);
                    float v3694 = saturate(v3693);
                    float v3695 = abs(v3688);
                    float v3696 = (2.0f - v3695);
                    float v3697 = saturate(v3696);
                    float v3698 = (-1.0f + v3691);
                    float v3699 = (-1.0f + v3694);
                    float v3700 = (-1.0f + v3697);
                    float v3701 = mad(v3698, v3684, 1.0f);
                    float v3702 = mad(v3699, v3684, 1.0f);
                    float v3703 = mad(v3700, v3684, 1.0f);
                    float v3704 = (v3701 * v3667);
                    float v3705 = (v3702 * v3667);
                    float v3706 = (v3703 * v3667);
                    {
                        float _p0 = v3704;
                        float _p1 = v3706;
                        float _p2 = v3705;
                        v3709 = _p0;
                        v3710 = _p1;
                        v3711 = _p2;
                    }
                }
                uint v3712 = (v3417 >> 8u) & 255u;
                float v3713 = float(v3712);
                uint v3714 = (v3412 & 65536u);
                bool v3715 = (v3714 == 0u);
                float v3716 = (asfloat(0x3b808081u) * v3713);
                float v3717 = mad(asfloat(0xbb808081u), v3713, 1.0f);
                float v3718 = mad(v3716, v3249, v3717);
                float v3719 = mad(v3716, v3250, v3717);
                float v3720 = mad(v3716, v3251, v3717);
                float v3721 = (v3709 * v3718);
                float v3722 = (v3711 * v3719);
                float v3723 = (v3710 * v3720);
                float v3724 = (v3721 * v3656);
                float v3725 = (v3722 * v3656);
                float v3726 = (v3723 * v3656);
                float v3727 = (1.0f - v3656);
                float v3728 = select(v3715, v3724, v3721);
                float v3729 = mad(v3727, v3249, v3728);
                float v3730 = select(v3715, v3725, v3722);
                float v3731 = mad(v3727, v3250, v3730);
                float v3732 = select(v3715, v3726, v3723);
                float v3733 = mad(v3727, v3251, v3732);
                {
                    uint _p0 = v3451;
                    uint _p1 = v3452;
                    uint _p2 = v3453;
                    uint _p3 = v3454;
                    uint _p4 = v3455;
                    float _p5 = v3729;
                    float _p6 = v3731;
                    float _p7 = v3733;
                    v3737 = _p0;
                    v3738 = _p1;
                    v3739 = _p2;
                    v3740 = _p3;
                    v3741 = _p4;
                    v3742 = _p5;
                    v3743 = _p6;
                    v3744 = _p7;
                }
            }
        }
        if (v3264)
        {
            uint v3747 = (v329 >> 16u) & 255u;
            bool v3748 = (v3747 == 255u);
            if (v3748)
            {
                {
                    uint _p0 = v3405;
                    uint _p1 = v3406;
                    uint _p2 = v3407;
                    uint _p3 = v3408;
                    uint _p4 = v3263;
                    v3779 = _p0;
                    v3780 = _p1;
                    v3781 = _p2;
                    v3782 = _p3;
                    v3783 = _p4;
                }
            }
            else
            {
                uint v3768 = sz_T11;
                uint v3769 = (v3768 >> 8u);
                uint v3770 = (v3747 << 2u);
                uint v3771 = (v3238 + v3770);
                uint rl_77 = T11.Load(raw_addr(v3771, b11));
                float v3775 = asfloat(rl_77);
                uint v3776 = asuint(v3775);
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = v3769;
                    uint _p3 = 0u;
                    uint _p4 = v3776;
                    v3779 = _p0;
                    v3780 = _p1;
                    v3781 = _p2;
                    v3782 = _p3;
                    v3783 = _p4;
                }
            }
            {
                uint _p0 = v3783;
                uint _p1 = v3779;
                uint _p2 = v3780;
                uint _p3 = v3781;
                uint _p4 = v3782;
                v3785 = _p0;
                v3786 = _p1;
                v3787 = _p2;
                v3788 = _p3;
                v3789 = _p4;
            }
        }
        else
        {
            {
                uint _p0 = v3263;
                uint _p1 = v3405;
                uint _p2 = v3406;
                uint _p3 = v3407;
                uint _p4 = v3408;
                v3785 = _p0;
                v3786 = _p1;
                v3787 = _p2;
                v3788 = _p3;
                v3789 = _p4;
            }
        }
        bool v3790 = (int(v3785) < 0);
        if (v3790)
        {
            {
                uint _p0 = v3786;
                uint _p1 = v3787;
                uint _p2 = v3788;
                uint _p3 = v3789;
                uint _p4 = v3409;
                uint _p5 = v3410;
                uint _p6 = v3411;
                uint _p7 = v3412;
                uint _p8 = v3737;
                uint _p9 = v3414;
                uint _p10 = v3415;
                uint _p11 = v3416;
                uint _p12 = v3417;
                uint _p13 = v3418;
                uint _p14 = 0u;
                v3891 = _p0;
                v3892 = _p1;
                v3893 = _p2;
                v3894 = _p3;
                v3895 = _p4;
                v3896 = _p5;
                v3897 = _p6;
                v3898 = _p7;
                v3899 = _p8;
                v3900 = _p9;
                v3901 = _p10;
                v3902 = _p11;
                v3903 = _p12;
                v3904 = _p13;
                v3905 = _p14;
            }
        }
        else
        {
            uint v3792 = (v3785 + 1u);
            uint v3793 = (v3792 * 100u);
            uint3 rl_78 = T3.Load3(raw_addr(v3793, b3));
            float v3802 = asfloat(rl_78.x);
            uint v3803 = asuint(v3802);
            float v3807 = asfloat(rl_78.z);
            uint v3808 = asuint(v3807);
            uint rl_79 = T3.Load(raw_addr(v3793 + 32u, b3));
            float v3812 = asfloat(rl_79);
            uint v3813 = asuint(v3812);
            uint4 rl_80 = T3.Load4(raw_addr(v3793 + 52u, b3));
            float v3819 = asfloat(rl_80.x);
            uint v3820 = asuint(v3819);
            float v3825 = asfloat(rl_80.y);
            uint v3826 = asuint(v3825);
            float v3831 = asfloat(rl_80.z);
            uint v3832 = asuint(v3831);
            float v3837 = asfloat(rl_80.w);
            uint v3838 = asuint(v3837);
            uint4 rl_81 = T3.Load4(raw_addr(v3793 + 68u, b3));
            float v3843 = asfloat(rl_81.x);
            uint v3844 = asuint(v3843);
            float v3849 = asfloat(rl_81.y);
            uint v3850 = asuint(v3849);
            float v3855 = asfloat(rl_81.z);
            uint v3856 = asuint(v3855);
            float v3861 = asfloat(rl_81.w);
            uint v3862 = asuint(v3861);
            uint4 rl_82 = T3.Load4(raw_addr(v3793 + 84u, b3));
            float v3866 = asfloat(rl_82.x);
            uint v3867 = asuint(v3866);
            float v3872 = asfloat(rl_82.y);
            uint v3873 = asuint(v3872);
            float v3878 = asfloat(rl_82.z);
            uint v3879 = asuint(v3878);
            float v3884 = asfloat(rl_82.w);
            uint v3885 = asuint(v3884);
            uint v3886 = (v3808 | v3803);
            bool v3887 = (v3886 != 0u);
            uint v3888 = select(v3887, 4294967295u, 0u);
            {
                uint _p0 = v3820;
                uint _p1 = v3826;
                uint _p2 = v3832;
                uint _p3 = v3838;
                uint _p4 = v3844;
                uint _p5 = v3850;
                uint _p6 = v3856;
                uint _p7 = v3862;
                uint _p8 = v3803;
                uint _p9 = v3867;
                uint _p10 = v3873;
                uint _p11 = v3879;
                uint _p12 = v3885;
                uint _p13 = v3813;
                uint _p14 = v3888;
                v3891 = _p0;
                v3892 = _p1;
                v3893 = _p2;
                v3894 = _p3;
                v3895 = _p4;
                v3896 = _p5;
                v3897 = _p6;
                v3898 = _p7;
                v3899 = _p8;
                v3900 = _p9;
                v3901 = _p10;
                v3902 = _p11;
                v3903 = _p12;
                v3904 = _p13;
                v3905 = _p14;
            }
        }
        bool v3906 = (4294967295u == v3905);
        bool v3907 = (v3899 == 0u);
        bool v3908 = (!v3906);
        bool v3909 = or(v3907, v3908);
        if (v3909)
        {
            {
                uint _p0 = v3738;
                uint _p1 = v3739;
                uint _p2 = v3740;
                uint _p3 = v3741;
                float _p4 = v3742;
                float _p5 = v3743;
                float _p6 = v3744;
                v4222 = _p0;
                v4223 = _p1;
                v4224 = _p2;
                v4225 = _p3;
                v4226 = _p4;
                v4227 = _p5;
                v4228 = _p6;
            }
        }
        else
        {
            uint v3911 = (v3898 & 1048576u);
            bool v3912 = (v3911 == 0u);
            if (v3912)
            {
                uint v3927 = (v3899 & 134217727u);
                uint v3928 = min(v3927, 606782u);
                Texture2D<float4> _th_3931 = ResourceDescriptorHeap[v3928]; float4 tx_3931 = _th_3931.Sample(smp80, float2(v200, v201));
                float v3932 = tx_3931.x;
                float v3933 = tx_3931.y;
                float v3934 = tx_3931.z;
                float v3935 = tx_3931.w;
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = 0u;
                    uint _p3 = 0u;
                    float _p4 = v3932;
                    float _p5 = v3933;
                    float _p6 = v3934;
                    float _p7 = v3935;
                    v3937 = _p0;
                    v3938 = _p1;
                    v3939 = _p2;
                    v3940 = _p3;
                    v3941 = _p4;
                    v3942 = _p5;
                    v3943 = _p6;
                    v3944 = _p7;
                }
            }
            else
            {
                uint v3914 = (v3899 >> 16u) & 255u;
                float v3915 = float(v3914);
                uint v3916 = (v3899 >> 24u);
                float v3917 = float(v3916);
                uint v3918 = (v3899 & 255u);
                float v3919 = float(v3918);
                uint v3920 = (v3899 >> 8u) & 255u;
                float v3921 = float(v3920);
                float v3922 = (asfloat(0x3b808081u) * v3915);
                float v3923 = (asfloat(0x3b808081u) * v3917);
                float v3924 = (asfloat(0x3b808081u) * v3919);
                float v3925 = (asfloat(0x3b808081u) * v3921);
                {
                    uint _p0 = v3738;
                    uint _p1 = v3739;
                    uint _p2 = v3740;
                    uint _p3 = v3741;
                    float _p4 = v3924;
                    float _p5 = v3925;
                    float _p6 = v3922;
                    float _p7 = v3923;
                    v3937 = _p0;
                    v3938 = _p1;
                    v3939 = _p2;
                    v3940 = _p3;
                    v3941 = _p4;
                    v3942 = _p5;
                    v3943 = _p6;
                    v3944 = _p7;
                }
            }
            uint v3945 = (v3904 >> 24u);
            float v3946 = float(v3945);
            float v3947 = (asfloat(0x3b808081u) * v3944);
            uint v3948 = (v3898 & 4096u);
            bool v3949 = (v3948 != 0u);
            float v3950 = (v3947 * v3946);
            if (v3949)
            {
                {
                    uint _p0 = v3937;
                    uint _p1 = v3938;
                    uint _p2 = v3939;
                    uint _p3 = v3940;
                    float _p4 = v3742;
                    float _p5 = v3743;
                    float _p6 = v3744;
                    v4222 = _p0;
                    v4223 = _p1;
                    v4224 = _p2;
                    v4225 = _p3;
                    v4226 = _p4;
                    v4227 = _p5;
                    v4228 = _p6;
                }
            }
            else
            {
                bool v3952 = (v3892 < 16777216u);
                if (v3952)
                {
                    {
                        float _p0 = 0.0f;
                        float _p1 = 0.0f;
                        float _p2 = 0.0f;
                        float _p3 = 0.0f;
                        float _p4 = v3941;
                        float _p5 = v3943;
                        float _p6 = v3942;
                        v4005 = _p0;
                        v4006 = _p1;
                        v4007 = _p2;
                        v4008 = _p3;
                        v4009 = _p4;
                        v4010 = _p5;
                        v4011 = _p6;
                    }
                }
                else
                {
                    uint v3954 = (v3892 & 255u);
                    float v3955 = float(v3954);
                    uint v3956 = (v3892 >> 8u) & 255u;
                    float v3957 = float(v3956);
                    uint v3958 = (v3892 >> 16u) & 255u;
                    float v3959 = float(v3958);
                    uint v3960 = (v3892 >> 24u);
                    float v3961 = float(v3960);
                    bool v3962 = (0.5f > v3942);
                    if (v3962)
                    {
                        uint v3979 = (v3891 & 255u);
                        float v3980 = float(v3979);
                        uint v3981 = (v3891 >> 8u) & 255u;
                        float v3982 = float(v3981);
                        uint v3983 = (v3891 >> 16u) & 255u;
                        float v3984 = float(v3983);
                        float v3985 = (v3942 + v3942);
                        float v3986 = (v3955 - v3980);
                        float v3987 = (v3957 - v3982);
                        float v3988 = (v3959 - v3984);
                        float v3989 = mad(v3986, v3985, v3980);
                        float v3990 = mad(v3987, v3985, v3982);
                        float v3991 = mad(v3988, v3985, v3984);
                        {
                            float _p0 = v3989;
                            float _p1 = v3990;
                            float _p2 = v3991;
                            v3993 = _p0;
                            v3994 = _p1;
                            v3995 = _p2;
                        }
                    }
                    else
                    {
                        uint v3964 = (v3893 >> 16u) & 255u;
                        float v3965 = float(v3964);
                        uint v3966 = (v3893 >> 8u) & 255u;
                        float v3967 = float(v3966);
                        uint v3968 = (v3893 & 255u);
                        float v3969 = float(v3968);
                        float v3970 = (v3942 + -0.5f);
                        float v3971 = (v3970 * 2.0f);
                        float v3972 = (v3965 - v3959);
                        float v3973 = (v3967 - v3957);
                        float v3974 = (v3969 - v3955);
                        float v3975 = mad(v3972, v3971, v3959);
                        float v3976 = mad(v3973, v3971, v3957);
                        float v3977 = mad(v3974, v3971, v3955);
                        {
                            float _p0 = v3977;
                            float _p1 = v3976;
                            float _p2 = v3975;
                            v3993 = _p0;
                            v3994 = _p1;
                            v3995 = _p2;
                        }
                    }
                    float v3996 = (asfloat(0x3b808081u) * v3995);
                    float v3997 = (asfloat(0x3b808081u) * v3961);
                    float v3998 = (asfloat(0x3b808081u) * v3994);
                    float v3999 = (asfloat(0x3b808081u) * v3993);
                    float v4000 = (v3996 * v3997);
                    float v4001 = (v3998 * v3997);
                    float v4002 = (v3999 * v3997);
                    {
                        float _p0 = v4000;
                        float _p1 = v3950;
                        float _p2 = v4001;
                        float _p3 = v4002;
                        float _p4 = v4002;
                        float _p5 = v4000;
                        float _p6 = v4001;
                        v4005 = _p0;
                        v4006 = _p1;
                        v4007 = _p2;
                        v4008 = _p3;
                        v4009 = _p4;
                        v4010 = _p5;
                        v4011 = _p6;
                    }
                }
                bool v4012 = (v3896 < 16777216u);
                bool _run_4077 = false;
                if (v4012)
                {
                    bool v4075 = (v3901 < 16777216u);
                    if (v4075)
                    {
                        {
                            float _p0 = v3950;
                            float _p1 = v4009;
                            float _p2 = v4010;
                            float _p3 = v4011;
                            v4141 = _p0;
                            v4142 = _p1;
                            v4143 = _p2;
                            v4144 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v4005;
                            float _p1 = v4006;
                            float _p2 = v4007;
                            float _p3 = v4008;
                            v4078 = _p0;
                            v4079 = _p1;
                            v4080 = _p2;
                            v4081 = _p3;
                        }
                        _run_4077 = true;
                    }
                }
                else
                {
                    uint v4014 = (v3896 & 255u);
                    float v4015 = float(v4014);
                    uint v4016 = (v3896 >> 8u) & 255u;
                    float v4017 = float(v4016);
                    uint v4018 = (v3896 >> 16u) & 255u;
                    float v4019 = float(v4018);
                    uint v4020 = (v3896 >> 24u);
                    float v4021 = float(v4020);
                    bool v4022 = (0.5f > v3942);
                    if (v4022)
                    {
                        uint v4039 = (v3895 & 255u);
                        float v4040 = float(v4039);
                        uint v4041 = (v3895 >> 8u) & 255u;
                        float v4042 = float(v4041);
                        uint v4043 = (v3895 >> 16u) & 255u;
                        float v4044 = float(v4043);
                        float v4045 = (v3942 + v3942);
                        float v4046 = (v4015 - v4040);
                        float v4047 = (v4017 - v4042);
                        float v4048 = (v4019 - v4044);
                        float v4049 = mad(v4046, v4045, v4040);
                        float v4050 = mad(v4047, v4045, v4042);
                        float v4051 = mad(v4048, v4045, v4044);
                        {
                            float _p0 = v4049;
                            float _p1 = v4050;
                            float _p2 = v4051;
                            v4053 = _p0;
                            v4054 = _p1;
                            v4055 = _p2;
                        }
                    }
                    else
                    {
                        uint v4024 = (v3897 >> 16u) & 255u;
                        float v4025 = float(v4024);
                        uint v4026 = (v3897 >> 8u) & 255u;
                        float v4027 = float(v4026);
                        uint v4028 = (v3897 & 255u);
                        float v4029 = float(v4028);
                        float v4030 = (v3942 + -0.5f);
                        float v4031 = (v4030 * 2.0f);
                        float v4032 = (v4025 - v4019);
                        float v4033 = (v4027 - v4017);
                        float v4034 = (v4029 - v4015);
                        float v4035 = mad(v4032, v4031, v4019);
                        float v4036 = mad(v4033, v4031, v4017);
                        float v4037 = mad(v4034, v4031, v4015);
                        {
                            float _p0 = v4037;
                            float _p1 = v4036;
                            float _p2 = v4035;
                            v4053 = _p0;
                            v4054 = _p1;
                            v4055 = _p2;
                        }
                    }
                    float v4056 = (asfloat(0x3b808081u) * v4021);
                    float v4057 = (asfloat(0x3b808081u) * v4054);
                    float v4058 = (asfloat(0x3b808081u) * v4055);
                    float v4059 = (asfloat(0x3b808081u) * v4053);
                    float v4060 = max(v4006, v3941);
                    float v4061 = (v4056 * v3941);
                    float v4062 = (-v4056);
                    float v4063 = mad(v4062, v3941, 1.0f);
                    float v4064 = min(v4060, v3950);
                    float v4065 = (v4058 * v4061);
                    float v4066 = (v4057 * v4061);
                    float v4067 = (v4061 * v4059);
                    float v4068 = mad(v4063, v4005, v4065);
                    float v4069 = mad(v4063, v4007, v4066);
                    float v4070 = mad(v4063, v4008, v4067);
                    bool v4071 = (v3901 < 16777216u);
                    if (v4071)
                    {
                        {
                            float _p0 = v4064;
                            float _p1 = v4070;
                            float _p2 = v4068;
                            float _p3 = v4069;
                            v4141 = _p0;
                            v4142 = _p1;
                            v4143 = _p2;
                            v4144 = _p3;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = v4068;
                            float _p1 = v4064;
                            float _p2 = v4069;
                            float _p3 = v4070;
                            v4078 = _p0;
                            v4079 = _p1;
                            v4080 = _p2;
                            v4081 = _p3;
                        }
                        _run_4077 = true;
                    }
                }
                if (_run_4077)
                {
                    uint v4082 = (v3901 & 255u);
                    float v4083 = float(v4082);
                    uint v4084 = (v3901 >> 8u) & 255u;
                    float v4085 = float(v4084);
                    uint v4086 = (v3901 >> 16u) & 255u;
                    float v4087 = float(v4086);
                    uint v4088 = (v3901 >> 24u);
                    float v4089 = float(v4088);
                    bool v4090 = (0.5f > v3942);
                    if (v4090)
                    {
                        uint v4107 = (v3900 & 255u);
                        float v4108 = float(v4107);
                        uint v4109 = (v3900 >> 8u) & 255u;
                        float v4110 = float(v4109);
                        uint v4111 = (v3900 >> 16u) & 255u;
                        float v4112 = float(v4111);
                        float v4113 = (v3942 + v3942);
                        float v4114 = (v4083 - v4108);
                        float v4115 = (v4085 - v4110);
                        float v4116 = (v4087 - v4112);
                        float v4117 = mad(v4114, v4113, v4108);
                        float v4118 = mad(v4115, v4113, v4110);
                        float v4119 = mad(v4116, v4113, v4112);
                        {
                            float _p0 = v4119;
                            float _p1 = v4118;
                            float _p2 = v4117;
                            v4121 = _p0;
                            v4122 = _p1;
                            v4123 = _p2;
                        }
                    }
                    else
                    {
                        uint v4092 = (v3902 >> 16u) & 255u;
                        float v4093 = float(v4092);
                        uint v4094 = (v3902 >> 8u) & 255u;
                        float v4095 = float(v4094);
                        uint v4096 = (v3902 & 255u);
                        float v4097 = float(v4096);
                        float v4098 = (v3942 + -0.5f);
                        float v4099 = (v4098 * 2.0f);
                        float v4100 = (v4093 - v4087);
                        float v4101 = (v4095 - v4085);
                        float v4102 = (v4097 - v4083);
                        float v4103 = mad(v4100, v4099, v4087);
                        float v4104 = mad(v4101, v4099, v4085);
                        float v4105 = mad(v4102, v4099, v4083);
                        {
                            float _p0 = v4103;
                            float _p1 = v4104;
                            float _p2 = v4105;
                            v4121 = _p0;
                            v4122 = _p1;
                            v4123 = _p2;
                        }
                    }
                    float v4124 = (asfloat(0x3b808081u) * v4089);
                    float v4125 = (asfloat(0x3b808081u) * v4123);
                    float v4126 = (asfloat(0x3b808081u) * v4122);
                    float v4127 = (asfloat(0x3b808081u) * v4121);
                    float v4128 = (v4124 * v3943);
                    float v4129 = (-v4124);
                    float v4130 = mad(v4129, v3943, 1.0f);
                    float v4131 = (v4128 * v4125);
                    float v4132 = (v4126 * v4128);
                    float v4133 = (v4127 * v4128);
                    float v4134 = max(v4079, v3943);
                    float v4135 = mad(v4130, v4081, v4131);
                    float v4136 = mad(v4130, v4080, v4132);
                    float v4137 = mad(v4130, v4078, v4133);
                    float v4138 = min(v4134, v3950);
                    {
                        float _p0 = v4138;
                        float _p1 = v4135;
                        float _p2 = v4137;
                        float _p3 = v4136;
                        v4141 = _p0;
                        v4142 = _p1;
                        v4143 = _p2;
                        v4144 = _p3;
                    }
                }
                float v4145 = asfloat(v3894);
                bool v4146 = (v4145 == 1.0f);
                if (v4146)
                {
                    {
                        float _p0 = v4142;
                        float _p1 = v4143;
                        float _p2 = v4144;
                        v4194 = _p0;
                        v4195 = _p1;
                        v4196 = _p2;
                    }
                }
                else
                {
                    float v4148 = max(v4144, v4143);
                    float v4149 = min(v4144, v4143);
                    bool v4150 = (v4144 < v4143);
                    float v4151 = min(v4142, v4148);
                    float v4152 = max(v4142, v4148);
                    float v4153 = select(v4150, -1.0f, 0.0f);
                    float v4154 = select(v4150, asfloat(0x3f2aaaabu), asfloat(0xbeaaaaabu));
                    float v4155 = min(v4151, v4149);
                    bool v4156 = (v4142 < v4148);
                    float v4157 = (v4151 - v4149);
                    float v4158 = (v4152 - v4155);
                    float v4159 = select(v4156, v4154, v4153);
                    float v4160 = (asfloat(0x2edbe6ffu) + v4152);
                    float v4161 = mad(asfloat(0x40c00000u), v4158, asfloat(0x2edbe6ffu));
                    float v4162 = (1.0f / v4160);
                    float v4163 = (1.0f / v4161);
                    float v4164 = (v4158 * v4162);
                    bool v4165 = (v4158 == 0.0f);
                    float v4166 = select(v4165, 0.0f, v4164);
                    float v4167 = mad(v4157, v4163, v4159);
                    float v4168 = asfloat(v3894);
                    float v4169 = (v4168 * v4166);
                    float v4170 = abs(v4167);
                    float v4171 = mad(v4170, asfloat(0x40c00000u), -3.0f);
                    float v4172 = mad(asfloat(0x40c00000u), v4170, -2.0f);
                    float v4173 = mad(asfloat(0x40c00000u), v4170, -4.0f);
                    float v4174 = abs(v4171);
                    float v4175 = (v4174 + -1.0f);
                    float v4176 = saturate(v4175);
                    float v4177 = abs(v4172);
                    float v4178 = (2.0f - v4177);
                    float v4179 = saturate(v4178);
                    float v4180 = abs(v4173);
                    float v4181 = (2.0f - v4180);
                    float v4182 = saturate(v4181);
                    float v4183 = (-1.0f + v4176);
                    float v4184 = (-1.0f + v4179);
                    float v4185 = (-1.0f + v4182);
                    float v4186 = mad(v4183, v4169, 1.0f);
                    float v4187 = mad(v4184, v4169, 1.0f);
                    float v4188 = mad(v4185, v4169, 1.0f);
                    float v4189 = (v4186 * v4152);
                    float v4190 = (v4187 * v4152);
                    float v4191 = (v4188 * v4152);
                    {
                        float _p0 = v4189;
                        float _p1 = v4191;
                        float _p2 = v4190;
                        v4194 = _p0;
                        v4195 = _p1;
                        v4196 = _p2;
                    }
                }
                uint v4197 = (v3903 >> 8u) & 255u;
                float v4198 = float(v4197);
                uint v4199 = (v3898 & 65536u);
                bool v4200 = (v4199 == 0u);
                float v4201 = (asfloat(0x3b808081u) * v4198);
                float v4202 = mad(asfloat(0xbb808081u), v4198, 1.0f);
                float v4203 = mad(v4201, v3742, v4202);
                float v4204 = mad(v4201, v3743, v4202);
                float v4205 = mad(v4201, v3744, v4202);
                float v4206 = (v4194 * v4203);
                float v4207 = (v4196 * v4204);
                float v4208 = (v4195 * v4205);
                float v4209 = (v4206 * v4141);
                float v4210 = (v4207 * v4141);
                float v4211 = (v4208 * v4141);
                float v4212 = (1.0f - v4141);
                float v4213 = select(v4200, v4209, v4206);
                float v4214 = mad(v4212, v3742, v4213);
                float v4215 = select(v4200, v4210, v4207);
                float v4216 = mad(v4212, v3743, v4215);
                float v4217 = select(v4200, v4211, v4208);
                float v4218 = mad(v4212, v3744, v4217);
                {
                    uint _p0 = v3937;
                    uint _p1 = v3938;
                    uint _p2 = v3939;
                    uint _p3 = v3940;
                    float _p4 = v4214;
                    float _p5 = v4216;
                    float _p6 = v4218;
                    v4222 = _p0;
                    v4223 = _p1;
                    v4224 = _p2;
                    v4225 = _p3;
                    v4226 = _p4;
                    v4227 = _p5;
                    v4228 = _p6;
                }
            }
        }
        uint v4229 = (v1654 & 64u);
        bool v4230 = (v4229 == 0u);
        if (v4230)
        {
            if (v3264)
            {
                {
                    uint _p0 = 0u;
                    uint _p1 = v3891;
                    uint _p2 = v3892;
                    uint _p3 = v3893;
                    uint _p4 = v3894;
                    uint _p5 = v3895;
                    uint _p6 = v3896;
                    uint _p7 = v3897;
                    uint _p8 = v3898;
                    uint _p9 = v3900;
                    uint _p10 = v3901;
                    uint _p11 = v3902;
                    uint _p12 = v3903;
                    uint _p13 = v4222;
                    uint _p14 = v4223;
                    uint _p15 = v4224;
                    uint _p16 = v4225;
                    float _p17 = v2585;
                    float _p18 = v1580;
                    float _p19 = v4226;
                    float _p20 = v4227;
                    float _p21 = v4228;
                    float _p22 = 0.0f;
                    uint _p23 = v135;
                    float _p24 = v2977;
                    float _p25 = v2978;
                    v5121 = _p0;
                    v5122 = _p1;
                    v5123 = _p2;
                    v5124 = _p3;
                    v5125 = _p4;
                    v5126 = _p5;
                    v5127 = _p6;
                    v5128 = _p7;
                    v5129 = _p8;
                    v5130 = _p9;
                    v5131 = _p10;
                    v5132 = _p11;
                    v5133 = _p12;
                    v5134 = _p13;
                    v5135 = _p14;
                    v5136 = _p15;
                    v5137 = _p16;
                    v5138 = _p17;
                    v5139 = _p18;
                    v5140 = _p19;
                    v5141 = _p20;
                    v5142 = _p21;
                    v5143 = _p22;
                    v5144 = _p23;
                    v5145 = _p24;
                    v5146 = _p25;
                }
                uint v5147 = (v329 >> 16u) & 255u;
                bool v5148 = (v5147 == 255u);
                if (v5148)
                {
                    {
                        uint _p0 = v5122;
                        uint _p1 = v5123;
                        uint _p2 = v5124;
                        uint _p3 = v5125;
                        uint _p4 = v3263;
                        v5179 = _p0;
                        v5180 = _p1;
                        v5181 = _p2;
                        v5182 = _p3;
                        v5183 = _p4;
                    }
                }
                else
                {
                    uint v5168 = sz_T11;
                    uint v5169 = (v5168 >> 8u);
                    uint v5170 = (v5147 << 2u);
                    uint v5171 = (v3238 + v5170);
                    uint rl_104 = T11.Load(raw_addr(v5171, b11));
                    float v5175 = asfloat(rl_104);
                    uint v5176 = asuint(v5175);
                    {
                        uint _p0 = 0u;
                        uint _p1 = 0u;
                        uint _p2 = v5169;
                        uint _p3 = 0u;
                        uint _p4 = v5176;
                        v5179 = _p0;
                        v5180 = _p1;
                        v5181 = _p2;
                        v5182 = _p3;
                        v5183 = _p4;
                    }
                }
                {
                    uint _p0 = v5121;
                    uint _p1 = v5179;
                    uint _p2 = v5180;
                    uint _p3 = v5181;
                    uint _p4 = v5182;
                    uint _p5 = v5126;
                    uint _p6 = v5127;
                    uint _p7 = v5128;
                    uint _p8 = v5129;
                    uint _p9 = v5130;
                    uint _p10 = v5131;
                    uint _p11 = v5132;
                    uint _p12 = v5133;
                    uint _p13 = v5134;
                    uint _p14 = v5135;
                    uint _p15 = v5136;
                    uint _p16 = v5137;
                    uint _p17 = v5183;
                    float _p18 = v5138;
                    float _p19 = v5139;
                    float _p20 = v5140;
                    float _p21 = v5141;
                    float _p22 = v5142;
                    float _p23 = v5143;
                    uint _p24 = v5144;
                    float _p25 = v5145;
                    float _p26 = v5146;
                    v5185 = _p0;
                    v5186 = _p1;
                    v5187 = _p2;
                    v5188 = _p3;
                    v5189 = _p4;
                    v5190 = _p5;
                    v5191 = _p6;
                    v5192 = _p7;
                    v5193 = _p8;
                    v5194 = _p9;
                    v5195 = _p10;
                    v5196 = _p11;
                    v5197 = _p12;
                    v5198 = _p13;
                    v5199 = _p14;
                    v5200 = _p15;
                    v5201 = _p16;
                    v5202 = _p17;
                    v5203 = _p18;
                    v5204 = _p19;
                    v5205 = _p20;
                    v5206 = _p21;
                    v5207 = _p22;
                    v5208 = _p23;
                    v5209 = _p24;
                    v5210 = _p25;
                    v5211 = _p26;
                }
            }
            else
            {
                {
                    uint _p0 = 0u;
                    uint _p1 = v3891;
                    uint _p2 = v3892;
                    uint _p3 = v3893;
                    uint _p4 = v3894;
                    uint _p5 = v3895;
                    uint _p6 = v3896;
                    uint _p7 = v3897;
                    uint _p8 = v3898;
                    uint _p9 = v3900;
                    uint _p10 = v3901;
                    uint _p11 = v3902;
                    uint _p12 = v3903;
                    uint _p13 = v4222;
                    uint _p14 = v4223;
                    uint _p15 = v4224;
                    uint _p16 = v4225;
                    uint _p17 = v3263;
                    float _p18 = v2585;
                    float _p19 = v1580;
                    float _p20 = v4226;
                    float _p21 = v4227;
                    float _p22 = v4228;
                    float _p23 = 0.0f;
                    uint _p24 = v135;
                    float _p25 = v2977;
                    float _p26 = v2978;
                    v5185 = _p0;
                    v5186 = _p1;
                    v5187 = _p2;
                    v5188 = _p3;
                    v5189 = _p4;
                    v5190 = _p5;
                    v5191 = _p6;
                    v5192 = _p7;
                    v5193 = _p8;
                    v5194 = _p9;
                    v5195 = _p10;
                    v5196 = _p11;
                    v5197 = _p12;
                    v5198 = _p13;
                    v5199 = _p14;
                    v5200 = _p15;
                    v5201 = _p16;
                    v5202 = _p17;
                    v5203 = _p18;
                    v5204 = _p19;
                    v5205 = _p20;
                    v5206 = _p21;
                    v5207 = _p22;
                    v5208 = _p23;
                    v5209 = _p24;
                    v5210 = _p25;
                    v5211 = _p26;
                }
            }
        }
        else
        {
            uint v4250 = sz_T10;
            uint rl_83 = T10.Load(raw_addr(28u, b10));
            float v4253 = asfloat(rl_83);
            uint v4254 = asuint(v4253);
            uint v4255 = (v4254 >> 28u);
            bool v4256 = (v4255 == 0u);
            if (v4256)
            {
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = v4250;
                    uint _p3 = 0u;
                    uint _p4 = v3895;
                    uint _p5 = v3896;
                    uint _p6 = v3897;
                    uint _p7 = v3898;
                    uint _p8 = v3900;
                    uint _p9 = v3901;
                    uint _p10 = v3902;
                    uint _p11 = v3903;
                    uint _p12 = v4222;
                    uint _p13 = v4223;
                    uint _p14 = v4224;
                    uint _p15 = v4225;
                    float _p16 = v2585;
                    float _p17 = v1580;
                    float _p18 = v4226;
                    float _p19 = v4227;
                    float _p20 = v4228;
                    float _p21 = 0.0f;
                    uint _p22 = v135;
                    float _p23 = v2977;
                    float _p24 = v2978;
                    v5090 = _p0;
                    v5091 = _p1;
                    v5092 = _p2;
                    v5093 = _p3;
                    v5094 = _p4;
                    v5095 = _p5;
                    v5096 = _p6;
                    v5097 = _p7;
                    v5098 = _p8;
                    v5099 = _p9;
                    v5100 = _p10;
                    v5101 = _p11;
                    v5102 = _p12;
                    v5103 = _p13;
                    v5104 = _p14;
                    v5105 = _p15;
                    v5106 = _p16;
                    v5107 = _p17;
                    v5108 = _p18;
                    v5109 = _p19;
                    v5110 = _p20;
                    v5111 = _p21;
                    v5112 = _p22;
                    v5113 = _p23;
                    v5114 = _p24;
                }
            }
            else
            {
                uint v4258 = (v4254 & 65535u);
                uint v4259 = (v4254 >> 16u) & 4095u;
                {
                    uint _p0 = 0u;
                    uint _p1 = v4222;
                    uint _p2 = v4223;
                    uint _p3 = v4224;
                    uint _p4 = v4225;
                    uint _p5 = 0u;
                    uint _p6 = v4258;
                    float _p7 = v2585;
                    float _p8 = v1580;
                    float _p9 = v4226;
                    float _p10 = v4227;
                    float _p11 = v4228;
                    float _p12 = 0.0f;
                    uint _p13 = v135;
                    float _p14 = v2977;
                    float _p15 = v2978;
                    v4261 = _p0;
                    v4262 = _p1;
                    v4263 = _p2;
                    v4264 = _p3;
                    v4265 = _p4;
                    v4266 = _p5;
                    v4267 = _p6;
                    v4268 = _p7;
                    v4269 = _p8;
                    v4270 = _p9;
                    v4271 = _p10;
                    v4272 = _p11;
                    v4273 = _p12;
                    v4274 = _p13;
                    v4275 = _p14;
                    v4276 = _p15;
                }
                float v4969 = 0.0f;
                float v4970 = 0.0f;
                float v4971 = 0.0f;
                float v5032 = 0.0f;
                float v5033 = 0.0f;
                float v5070 = 0.0f;
                float v5074 = 0.0f;
                float v5076 = 0.0f;
                uint v5082 = 0u;
                while (true) // loop %4260
                {
                    uint v4295 = sz_T10;
                    uint4 rl_84 = T10.Load4(raw_addr(v4267, b10));
                    float v4301 = asfloat(rl_84.x);
                    uint v4302 = asuint(v4301);
                    float v4307 = asfloat(rl_84.y);
                    uint v4308 = asuint(v4307);
                    float v4313 = asfloat(rl_84.z);
                    uint v4314 = asuint(v4313);
                    float v4319 = asfloat(rl_84.w);
                    uint v4320 = asuint(v4319);
                    uint4 rl_85 = T10.Load4(raw_addr(v4267 + 16u, b10));
                    float v4325 = asfloat(rl_85.x);
                    uint v4326 = asuint(v4325);
                    float v4331 = asfloat(rl_85.y);
                    uint v4332 = asuint(v4331);
                    float v4337 = asfloat(rl_85.z);
                    uint v4338 = asuint(v4337);
                    float v4343 = asfloat(rl_85.w);
                    uint v4344 = asuint(v4343);
                    uint4 rl_86 = T10.Load4(raw_addr(v4267 + 32u, b10));
                    float v4349 = asfloat(rl_86.x);
                    float v4354 = asfloat(rl_86.y);
                    float v4359 = asfloat(rl_86.z);
                    uint v4360 = asuint(v4359);
                    float v4365 = asfloat(rl_86.w);
                    uint v4366 = asuint(v4365);
                    uint4 rl_87 = T10.Load4(raw_addr(v4267 + 48u, b10));
                    float v4371 = asfloat(rl_87.x);
                    float v4376 = asfloat(rl_87.y);
                    float v4381 = asfloat(rl_87.z);
                    float v4386 = asfloat(rl_87.w);
                    uint4 rl_88 = T10.Load4(raw_addr(v4267 + 64u, b10));
                    float v4390 = asfloat(rl_88.x);
                    float v4395 = asfloat(rl_88.w);
                    uint v4396 = asuint(v4395);
                    float v4397 = (v4371 * v197);
                    float v4398 = (v4376 * v197);
                    uint v4399 = (v4338 & 255u);
                    float v4400 = float(v4399);
                    uint v4401 = (v4338 >> 8u) & 255u;
                    float v4402 = float(v4401);
                    bool v4403 = (v4308 == 0u);
                    float v4404 = (-v4397);
                    float v4405 = mad(v4376, v196, v4404);
                    float v4406 = mad(v4371, v196, v4398);
                    float v4407 = (asfloat(0x3b808081u) * v4400);
                    float v4408 = (asfloat(0x3b808081u) * v4402);
                    float v4409 = mad(v4405, v4359, v4349);
                    float v4410 = mad(v4406, v4365, v4354);
                    if (v4403)
                    {
                        {
                            uint _p0 = 0u;
                            uint _p1 = v4295;
                            uint _p2 = 0u;
                            uint _p3 = v4262;
                            uint _p4 = v4263;
                            uint _p5 = v4264;
                            uint _p6 = v4265;
                            float _p7 = 1.0f;
                            float _p8 = 1.0f;
                            float _p9 = 1.0f;
                            float _p10 = 1.0f;
                            v4438 = _p0;
                            v4439 = _p1;
                            v4440 = _p2;
                            v4441 = _p3;
                            v4442 = _p4;
                            v4443 = _p5;
                            v4444 = _p6;
                            v4445 = _p7;
                            v4446 = _p8;
                            v4447 = _p9;
                            v4448 = _p10;
                        }
                    }
                    else
                    {
                        uint v4412 = (v4308 & 134217727u);
                        uint v4413 = min(v4412, 606782u);
                        Texture2D<float4> _th_4416 = ResourceDescriptorHeap[v4413]; uint dw_4416, dh_4416, dl_4416; _th_4416.GetDimensions(0u, dw_4416, dh_4416, dl_4416);
                        uint v4417 = dw_4416;
                        uint v4418 = dh_4416;
                        uint v4419 = dl_4416;
                        uint v4420 = (v4417 - 1u);
                        uint v4421 = (v4418 - 1u);
                        uint v4422 = (v4419 - 1u);
                        uint v4423 = (v4420 << 30u);
                        uint v4424 = (v4420 >> 2u) & 16383u;
                        uint v4425 = (v4421 << 14u);
                        uint v4426 = (v4424 | v4425);
                        uint v4427 = (v4422 << 16u);
                        uint v4428 = (2415923116u | v4427);
                        Texture2D<float4> _th_4431 = ResourceDescriptorHeap[v4413]; float4 tx_4431 = _th_4431.Sample(s0, float2(v4409, v4410));
                        float v4432 = tx_4431.x;
                        float v4433 = tx_4431.y;
                        float v4434 = tx_4431.z;
                        float v4435 = tx_4431.w;
                        {
                            uint _p0 = v4423;
                            uint _p1 = v4426;
                            uint _p2 = v4428;
                            uint _p3 = 0u;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            float _p7 = v4432;
                            float _p8 = v4433;
                            float _p9 = v4434;
                            float _p10 = v4435;
                            v4438 = _p0;
                            v4439 = _p1;
                            v4440 = _p2;
                            v4441 = _p3;
                            v4442 = _p4;
                            v4443 = _p5;
                            v4444 = _p6;
                            v4445 = _p7;
                            v4446 = _p8;
                            v4447 = _p9;
                            v4448 = _p10;
                        }
                    }
                    bool v4450 = (v4302 == 0u);
                    if (v4450)
                    {
                        {
                            uint _p0 = v4438;
                            uint _p1 = v4439;
                            uint _p2 = v4440;
                            uint _p3 = v4441;
                            uint _p4 = v4442;
                            uint _p5 = v4443;
                            uint _p6 = v4444;
                            float _p7 = 1.0f;
                            v4475 = _p0;
                            v4476 = _p1;
                            v4477 = _p2;
                            v4478 = _p3;
                            v4479 = _p4;
                            v4480 = _p5;
                            v4481 = _p6;
                            v4482 = _p7;
                        }
                    }
                    else
                    {
                        uint v4452 = (v4302 & 134217727u);
                        uint v4453 = min(v4452, 606782u);
                        Texture2D<float4> _th_4456 = ResourceDescriptorHeap[v4453]; uint dw_4456, dh_4456, dl_4456; _th_4456.GetDimensions(0u, dw_4456, dh_4456, dl_4456);
                        uint v4457 = dw_4456;
                        uint v4458 = dh_4456;
                        uint v4459 = dl_4456;
                        uint v4460 = (v4457 - 1u);
                        uint v4461 = (v4458 - 1u);
                        uint v4462 = (v4459 - 1u);
                        uint v4463 = (v4460 << 30u);
                        uint v4464 = (v4460 >> 2u) & 16383u;
                        uint v4465 = (v4461 << 14u);
                        uint v4466 = (v4464 | v4465);
                        uint v4467 = (v4462 << 16u);
                        uint v4468 = (2415923116u | v4467);
                        Texture2D<float4> _th_4471 = ResourceDescriptorHeap[v4453]; float4 tx_4471 = _th_4471.Sample(s2, float2(v196, v197));
                        float v4472 = tx_4471.x;
                        {
                            uint _p0 = v4463;
                            uint _p1 = v4466;
                            uint _p2 = v4468;
                            uint _p3 = 0u;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            float _p7 = v4472;
                            v4475 = _p0;
                            v4476 = _p1;
                            v4477 = _p2;
                            v4478 = _p3;
                            v4479 = _p4;
                            v4480 = _p5;
                            v4481 = _p6;
                            v4482 = _p7;
                        }
                    }
                    float v4483 = (v4482 * v4331);
                    float v4484 = saturate(v4483);
                    float v4485 = (v4448 * v4325);
                    float v4486 = saturate(v4485);
                    uint v4487 = (v4396 & 2u);
                    bool v4488 = (v4487 == 0u);
                    float v4489 = log2(v4484);
                    float v4490 = (v4408 * v4484);
                    float v4491 = (v4381 * v4489);
                    bool v4492 = (v4381 == 0.0f);
                    float v4493 = select(v4492, 0.0f, v4491);
                    float v4494 = exp2(v4493);
                    float v4495 = (v4386 + v4494);
                    float v4496 = (1.0f - v4495);
                    float v4497 = saturate(v4496);
                    float v4498 = (1.0f / v4497);
                    float v4499 = (v4486 * v4498);
                    bool v4500 = (v4486 == 0.0f);
                    float v4501 = select(v4500, 0.0f, v4499);
                    float v4502 = saturate(v4501);
                    float v4503 = (v4502 * v4490);
                    if (v4488)
                    {
                        float v4942 = (v4445 * v4445);
                        float v4943 = (v4446 * v4446);
                        float v4944 = (v4447 * v4447);
                        {
                            uint _p0 = v4475;
                            uint _p1 = v4476;
                            uint _p2 = v4477;
                            uint _p3 = v4478;
                            uint _p4 = v4479;
                            uint _p5 = v4480;
                            uint _p6 = v4481;
                            float _p7 = v4942;
                            float _p8 = v4943;
                            float _p9 = v4944;
                            v4946 = _p0;
                            v4947 = _p1;
                            v4948 = _p2;
                            v4949 = _p3;
                            v4950 = _p4;
                            v4951 = _p5;
                            v4952 = _p6;
                            v4953 = _p7;
                            v4954 = _p8;
                            v4955 = _p9;
                        }
                    }
                    else
                    {
                        bool v4505 = (0.5f > v4446);
                        float v4506 = (-0.5f + v4446);
                        float v4507 = select(v4505, v4446, v4506);
                        float v4508 = (v4507 + v4507);
                        if (v4505)
                        {
                            uint3 rl_91 = T10.Load3(raw_addr(v4267 + 80u, b10));
                            float v4582 = asfloat(rl_91.x);
                            float v4587 = asfloat(rl_91.y);
                            float v4592 = asfloat(rl_91.z);
                            uint3 rl_92 = T10.Load3(raw_addr(v4267 + 96u, b10));
                            float v4596 = asfloat(rl_92.x);
                            float v4601 = asfloat(rl_92.y);
                            float v4606 = asfloat(rl_92.z);
                            float v4607 = (v4582 - v4596);
                            float v4608 = (v4587 - v4601);
                            float v4609 = (v4592 - v4606);
                            float v4610 = mad(v4607, v4508, v4596);
                            float v4611 = mad(v4608, v4508, v4601);
                            float v4612 = mad(v4609, v4508, v4606);
                            {
                                float _p0 = v4610;
                                float _p1 = v4611;
                                float _p2 = v4612;
                                v4614 = _p0;
                                v4615 = _p1;
                                v4616 = _p2;
                            }
                        }
                        else
                        {
                            uint3 rl_90 = T10.Load3(raw_addr(v4267 + 112u, b10));
                            float v4530 = asfloat(rl_90.x);
                            float v4535 = asfloat(rl_90.y);
                            float v4540 = asfloat(rl_90.z);
                            uint3 rl_89 = T10.Load3(raw_addr(v4267 + 80u, b10));
                            float v4544 = asfloat(rl_89.x);
                            float v4549 = asfloat(rl_89.y);
                            float v4554 = asfloat(rl_89.z);
                            float v4555 = (v4530 - v4544);
                            float v4556 = (v4535 - v4549);
                            float v4557 = (v4540 - v4554);
                            float v4558 = mad(v4555, v4508, v4544);
                            float v4559 = mad(v4556, v4508, v4549);
                            float v4560 = mad(v4557, v4508, v4554);
                            {
                                float _p0 = v4558;
                                float _p1 = v4559;
                                float _p2 = v4560;
                                v4614 = _p0;
                                v4615 = _p1;
                                v4616 = _p2;
                            }
                        }
                        uint rl_93 = T10.Load(raw_addr(v4267 + 92u, b10));
                        float v4638 = asfloat(rl_93);
                        float v4639 = (v4638 * v4614);
                        float v4640 = (v4638 * v4615);
                        float v4641 = (v4638 * v4616);
                        if (v4505)
                        {
                            uint3 rl_96 = T10.Load3(raw_addr(v4267 + 128u, b10));
                            float v4715 = asfloat(rl_96.x);
                            float v4720 = asfloat(rl_96.y);
                            float v4725 = asfloat(rl_96.z);
                            uint3 rl_97 = T10.Load3(raw_addr(v4267 + 144u, b10));
                            float v4729 = asfloat(rl_97.x);
                            float v4734 = asfloat(rl_97.y);
                            float v4739 = asfloat(rl_97.z);
                            float v4740 = (v4715 - v4729);
                            float v4741 = (v4720 - v4734);
                            float v4742 = (v4725 - v4739);
                            float v4743 = mad(v4740, v4508, v4729);
                            float v4744 = mad(v4741, v4508, v4734);
                            float v4745 = mad(v4742, v4508, v4739);
                            {
                                float _p0 = v4743;
                                float _p1 = v4744;
                                float _p2 = v4745;
                                v4747 = _p0;
                                v4748 = _p1;
                                v4749 = _p2;
                            }
                        }
                        else
                        {
                            uint3 rl_95 = T10.Load3(raw_addr(v4267 + 160u, b10));
                            float v4663 = asfloat(rl_95.x);
                            float v4668 = asfloat(rl_95.y);
                            float v4673 = asfloat(rl_95.z);
                            uint3 rl_94 = T10.Load3(raw_addr(v4267 + 128u, b10));
                            float v4677 = asfloat(rl_94.x);
                            float v4682 = asfloat(rl_94.y);
                            float v4687 = asfloat(rl_94.z);
                            float v4688 = (v4663 - v4677);
                            float v4689 = (v4668 - v4682);
                            float v4690 = (v4673 - v4687);
                            float v4691 = mad(v4688, v4508, v4677);
                            float v4692 = mad(v4689, v4508, v4682);
                            float v4693 = mad(v4690, v4508, v4687);
                            {
                                float _p0 = v4691;
                                float _p1 = v4692;
                                float _p2 = v4693;
                                v4747 = _p0;
                                v4748 = _p1;
                                v4749 = _p2;
                            }
                        }
                        float v4751 = (v4747 - v4639);
                        float v4752 = (v4748 - v4640);
                        float v4753 = (v4749 - v4641);
                        uint rl_98 = T10.Load(raw_addr(v4267 + 140u, b10));
                        float v4774 = asfloat(rl_98);
                        float v4775 = (v4774 * v4445);
                        float v4776 = mad(v4775, v4753, v4641);
                        float v4777 = mad(v4775, v4752, v4640);
                        float v4778 = mad(v4775, v4751, v4639);
                        if (v4505)
                        {
                            uint4 rl_101 = T10.Load4(raw_addr(v4267 + 176u, b10));
                            float v4861 = asfloat(rl_101.x);
                            uint v4862 = asuint(v4861);
                            float v4867 = asfloat(rl_101.y);
                            uint v4868 = asuint(v4867);
                            float v4873 = asfloat(rl_101.z);
                            uint v4874 = asuint(v4873);
                            float v4879 = asfloat(rl_101.w);
                            uint v4880 = asuint(v4879);
                            uint3 rl_102 = T10.Load3(raw_addr(v4267 + 192u, b10));
                            float v4884 = asfloat(rl_102.x);
                            float v4889 = asfloat(rl_102.y);
                            float v4894 = asfloat(rl_102.z);
                            float v4895 = (v4861 - v4884);
                            float v4896 = (v4867 - v4889);
                            float v4897 = (v4873 - v4894);
                            float v4898 = mad(v4895, v4508, v4884);
                            float v4899 = mad(v4896, v4508, v4889);
                            float v4900 = mad(v4897, v4508, v4894);
                            {
                                uint _p0 = v4862;
                                uint _p1 = v4868;
                                uint _p2 = v4874;
                                uint _p3 = v4880;
                                float _p4 = v4898;
                                float _p5 = v4900;
                                float _p6 = v4899;
                                v4902 = _p0;
                                v4903 = _p1;
                                v4904 = _p2;
                                v4905 = _p3;
                                v4906 = _p4;
                                v4907 = _p5;
                                v4908 = _p6;
                            }
                        }
                        else
                        {
                            uint4 rl_100 = T10.Load4(raw_addr(v4267 + 208u, b10));
                            float v4800 = asfloat(rl_100.x);
                            uint v4801 = asuint(v4800);
                            float v4806 = asfloat(rl_100.y);
                            uint v4807 = asuint(v4806);
                            float v4812 = asfloat(rl_100.z);
                            uint v4813 = asuint(v4812);
                            float v4818 = asfloat(rl_100.w);
                            uint v4819 = asuint(v4818);
                            uint3 rl_99 = T10.Load3(raw_addr(v4267 + 176u, b10));
                            float v4823 = asfloat(rl_99.x);
                            float v4828 = asfloat(rl_99.y);
                            float v4833 = asfloat(rl_99.z);
                            float v4834 = (v4800 - v4823);
                            float v4835 = (v4806 - v4828);
                            float v4836 = (v4812 - v4833);
                            float v4837 = mad(v4834, v4508, v4823);
                            float v4838 = mad(v4835, v4508, v4828);
                            float v4839 = mad(v4836, v4508, v4833);
                            {
                                uint _p0 = v4801;
                                uint _p1 = v4807;
                                uint _p2 = v4813;
                                uint _p3 = v4819;
                                float _p4 = v4837;
                                float _p5 = v4839;
                                float _p6 = v4838;
                                v4902 = _p0;
                                v4903 = _p1;
                                v4904 = _p2;
                                v4905 = _p3;
                                v4906 = _p4;
                                v4907 = _p5;
                                v4908 = _p6;
                            }
                        }
                        uint v4927 = sz_T10;
                        float v4929 = (v4906 - v4778);
                        float v4930 = (v4908 - v4777);
                        float v4931 = (v4907 - v4776);
                        uint rl_103 = T10.Load(raw_addr(v4267 + 188u, b10));
                        float v4936 = asfloat(rl_103);
                        float v4937 = (v4936 * v4447);
                        float v4938 = mad(v4937, v4931, v4776);
                        float v4939 = mad(v4937, v4930, v4777);
                        float v4940 = mad(v4937, v4929, v4778);
                        {
                            uint _p0 = 0u;
                            uint _p1 = v4927;
                            uint _p2 = 0u;
                            uint _p3 = v4902;
                            uint _p4 = v4903;
                            uint _p5 = v4904;
                            uint _p6 = v4905;
                            float _p7 = v4940;
                            float _p8 = v4939;
                            float _p9 = v4938;
                            v4946 = _p0;
                            v4947 = _p1;
                            v4948 = _p2;
                            v4949 = _p3;
                            v4950 = _p4;
                            v4951 = _p5;
                            v4952 = _p6;
                            v4953 = _p7;
                            v4954 = _p8;
                            v4955 = _p9;
                        }
                    }
                    float v4956 = (1.0f - v4407);
                    uint v4957 = (1u & v4396);
                    bool v4958 = (v4957 == 1u);
                    float v4959 = mad(v4407, v4270, v4956);
                    float v4960 = mad(v4407, v4271, v4956);
                    float v4961 = mad(v4407, v4272, v4956);
                    bool v4962 = (v4314 == 0u);
                    float v4963 = (-v4270);
                    float v4964 = mad(v4953, v4959, v4963);
                    float v4965 = (-v4271);
                    float v4966 = mad(v4954, v4960, v4965);
                    float v4967 = (-v4272);
                    float v4968 = mad(v4955, v4961, v4967);
                    v4969 = mad(v4964, v4503, v4270);
                    v4970 = mad(v4966, v4503, v4271);
                    v4971 = mad(v4968, v4503, v4272);
                    if (v4962)
                    {
                        {
                            uint _p0 = v4946;
                            uint _p1 = v4947;
                            uint _p2 = v4948;
                            uint _p3 = v4949;
                            uint _p4 = v4950;
                            uint _p5 = v4951;
                            uint _p6 = v4952;
                            float _p7 = 0.5f;
                            float _p8 = 0.5f;
                            v4997 = _p0;
                            v4998 = _p1;
                            v4999 = _p2;
                            v5000 = _p3;
                            v5001 = _p4;
                            v5002 = _p5;
                            v5003 = _p6;
                            v5004 = _p7;
                            v5005 = _p8;
                        }
                    }
                    else
                    {
                        uint v4973 = (v4314 & 134217727u);
                        uint v4974 = min(v4973, 606782u);
                        Texture2D<float4> _th_4977 = ResourceDescriptorHeap[v4974]; uint dw_4977, dh_4977, dl_4977; _th_4977.GetDimensions(0u, dw_4977, dh_4977, dl_4977);
                        uint v4978 = dw_4977;
                        uint v4979 = dh_4977;
                        uint v4980 = dl_4977;
                        uint v4981 = (v4978 - 1u);
                        uint v4982 = (v4979 - 1u);
                        uint v4983 = (v4980 - 1u);
                        uint v4984 = (v4981 << 30u);
                        uint v4985 = (v4981 >> 2u) & 16383u;
                        uint v4986 = (v4982 << 14u);
                        uint v4987 = (v4985 | v4986);
                        uint v4988 = (v4983 << 16u);
                        uint v4989 = (2415923116u | v4988);
                        Texture2D<float4> _th_4992 = ResourceDescriptorHeap[v4974]; float4 tx_4992 = _th_4992.Sample(s0, float2(v4409, v4410));
                        float v4993 = tx_4992.x;
                        float v4994 = tx_4992.y;
                        {
                            uint _p0 = v4984;
                            uint _p1 = v4987;
                            uint _p2 = v4989;
                            uint _p3 = 0u;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            float _p7 = v4993;
                            float _p8 = v4994;
                            v4997 = _p0;
                            v4998 = _p1;
                            v4999 = _p2;
                            v5000 = _p3;
                            v5001 = _p4;
                            v5002 = _p5;
                            v5003 = _p6;
                            v5004 = _p7;
                            v5005 = _p8;
                        }
                    }
                    uint v5006 = (2147483648u & v4360);
                    uint v5007 = (1065353216u | v5006);
                    bool v5008 = (v4359 < 0.0f);
                    bool v5009 = (v4359 > 0.0f);
                    bool v5010 = or(v5008, v5009);
                    uint v5011 = (2147483648u & v4366);
                    uint v5012 = (1065353216u | v5011);
                    float v5013 = mad(v5004, 2.0f, -1.0f);
                    float v5014 = select(v4958, v4490, v4503);
                    float v5015 = (v4343 * v5014);
                    float v5016 = mad(v5005, 2.0f, -1.0f);
                    uint v5017 = select(v5010, v5007, 0u);
                    bool v5018 = (v4365 < 0.0f);
                    bool v5019 = (v4365 > 0.0f);
                    bool v5020 = or(v5018, v5019);
                    bool v5021 = (v4320 == 0u);
                    float v5022 = (v5015 * v5013);
                    float v5023 = (v5015 * v5016);
                    uint v5024 = select(v5020, v5012, 0u);
                    float v5025 = asfloat(v5017);
                    float v5026 = (v5022 * v5025);
                    float v5027 = asfloat(v5024);
                    float v5028 = (v5023 * v5027);
                    float v5029 = (-v5026);
                    float v5030 = mad(v5029, v4371, v4275);
                    float v5031 = mad(v4371, v5028, v4276);
                    v5032 = mad(v4376, v5028, v5030);
                    v5033 = mad(v4376, v5026, v5031);
                    if (v5021)
                    {
                        {
                            uint _p0 = v4302;
                            uint _p1 = v4308;
                            uint _p2 = v4314;
                            uint _p3 = v4320;
                            uint _p4 = v4326;
                            uint _p5 = v4332;
                            uint _p6 = v4338;
                            uint _p7 = v4344;
                            float _p8 = v4268;
                            v5058 = _p0;
                            v5059 = _p1;
                            v5060 = _p2;
                            v5061 = _p3;
                            v5062 = _p4;
                            v5063 = _p5;
                            v5064 = _p6;
                            v5065 = _p7;
                            v5066 = _p8;
                        }
                    }
                    else
                    {
                        uint v5035 = (v4320 & 134217727u);
                        uint v5036 = min(v5035, 606782u);
                        Texture2D<float4> _th_5039 = ResourceDescriptorHeap[v5036]; uint dw_5039, dh_5039, dl_5039; _th_5039.GetDimensions(0u, dw_5039, dh_5039, dl_5039);
                        uint v5040 = dw_5039;
                        uint v5041 = dh_5039;
                        uint v5042 = dl_5039;
                        uint v5043 = (v5040 - 1u);
                        uint v5044 = (v5041 - 1u);
                        uint v5045 = (v5042 - 1u);
                        uint v5046 = (v5043 << 30u);
                        uint v5047 = (v5043 >> 2u) & 16383u;
                        uint v5048 = (v5044 << 14u);
                        uint v5049 = (v5047 | v5048);
                        uint v5050 = (v5045 << 16u);
                        uint v5051 = (2415923116u | v5050);
                        Texture2D<float4> _th_5054 = ResourceDescriptorHeap[v5036]; float4 tx_5054 = _th_5054.Sample(s0, float2(v4409, v4410));
                        float v5055 = tx_5054.x;
                        {
                            uint _p0 = 0u;
                            uint _p1 = v5046;
                            uint _p2 = v5049;
                            uint _p3 = v5051;
                            uint _p4 = 0u;
                            uint _p5 = 0u;
                            uint _p6 = 0u;
                            uint _p7 = 0u;
                            float _p8 = v5055;
                            v5058 = _p0;
                            v5059 = _p1;
                            v5060 = _p2;
                            v5061 = _p3;
                            v5062 = _p4;
                            v5063 = _p5;
                            v5064 = _p6;
                            v5065 = _p7;
                            v5066 = _p8;
                        }
                    }
                    float v5067 = (v4390 - v4273);
                    float v5068 = (v5066 - v4268);
                    uint v5069 = (v4396 >> 2u) & 1u;
                    v5070 = mad(v4503, v5067, v4273);
                    float v5071 = (-v4503);
                    float v5072 = mad(v5071, v4390, 1.0f);
                    bool v5073 = (v5069 == 1u);
                    v5074 = mad(v5068, v4503, v4268);
                    uint v5075 = (v4266 + 1u);
                    v5076 = (v5072 * v4269);
                    float v5077 = (1.0f - v4503);
                    bool v5078 = (v5075 == v4255);
                    float v5079 = asfloat(v4274);
                    float v5080 = (v5077 * v5079);
                    uint v5081 = asuint(v5080);
                    v5082 = select(v5073, v5081, v4274);
                    if (v5078)
                    {
                        break;
                    }
                    else
                    {
                        uint v5084 = (v4267 + v4259);
                        uint v5085 = (v4261 + 1u);
                        bool v5086 = (v5085 < 128u);
                        if (!v5086) { discard; return o; }
                        {
                            uint _p0 = v5085;
                            uint _p1 = v5000;
                            uint _p2 = v5001;
                            uint _p3 = v5002;
                            uint _p4 = v5003;
                            uint _p5 = v5075;
                            uint _p6 = v5084;
                            float _p7 = v5074;
                            float _p8 = v5076;
                            float _p9 = v4969;
                            float _p10 = v4970;
                            float _p11 = v4971;
                            float _p12 = v5070;
                            uint _p13 = v5082;
                            float _p14 = v5032;
                            float _p15 = v5033;
                            v4261 = _p0;
                            v4262 = _p1;
                            v4263 = _p2;
                            v4264 = _p3;
                            v4265 = _p4;
                            v4266 = _p5;
                            v4267 = _p6;
                            v4268 = _p7;
                            v4269 = _p8;
                            v4270 = _p9;
                            v4271 = _p10;
                            v4272 = _p11;
                            v4273 = _p12;
                            v4274 = _p13;
                            v4275 = _p14;
                            v4276 = _p15;
                        }
                        continue;
                    }
                }
                {
                    uint _p0 = v5058;
                    uint _p1 = v5059;
                    uint _p2 = v5060;
                    uint _p3 = v5061;
                    uint _p4 = v5062;
                    uint _p5 = v5063;
                    uint _p6 = v5064;
                    uint _p7 = v5065;
                    uint _p8 = 0u;
                    uint _p9 = v4997;
                    uint _p10 = v4998;
                    uint _p11 = v4999;
                    uint _p12 = v5000;
                    uint _p13 = v5001;
                    uint _p14 = v5002;
                    uint _p15 = v5003;
                    float _p16 = v5074;
                    float _p17 = v5076;
                    float _p18 = v4969;
                    float _p19 = v4970;
                    float _p20 = v4971;
                    float _p21 = v5070;
                    uint _p22 = v5082;
                    float _p23 = v5032;
                    float _p24 = v5033;
                    v5090 = _p0;
                    v5091 = _p1;
                    v5092 = _p2;
                    v5093 = _p3;
                    v5094 = _p4;
                    v5095 = _p5;
                    v5096 = _p6;
                    v5097 = _p7;
                    v5098 = _p8;
                    v5099 = _p9;
                    v5100 = _p10;
                    v5101 = _p11;
                    v5102 = _p12;
                    v5103 = _p13;
                    v5104 = _p14;
                    v5105 = _p15;
                    v5106 = _p16;
                    v5107 = _p17;
                    v5108 = _p18;
                    v5109 = _p19;
                    v5110 = _p20;
                    v5111 = _p21;
                    v5112 = _p22;
                    v5113 = _p23;
                    v5114 = _p24;
                }
            }
            if (v3264)
            {
                {
                    uint _p0 = v4255;
                    uint _p1 = v5090;
                    uint _p2 = v5091;
                    uint _p3 = v5092;
                    uint _p4 = v5093;
                    uint _p5 = v5094;
                    uint _p6 = v5095;
                    uint _p7 = v5096;
                    uint _p8 = v5097;
                    uint _p9 = v5098;
                    uint _p10 = v5099;
                    uint _p11 = v5100;
                    uint _p12 = v5101;
                    uint _p13 = v5102;
                    uint _p14 = v5103;
                    uint _p15 = v5104;
                    uint _p16 = v5105;
                    float _p17 = v5106;
                    float _p18 = v5107;
                    float _p19 = v5108;
                    float _p20 = v5109;
                    float _p21 = v5110;
                    float _p22 = v5111;
                    uint _p23 = v5112;
                    float _p24 = v5113;
                    float _p25 = v5114;
                    v5121 = _p0;
                    v5122 = _p1;
                    v5123 = _p2;
                    v5124 = _p3;
                    v5125 = _p4;
                    v5126 = _p5;
                    v5127 = _p6;
                    v5128 = _p7;
                    v5129 = _p8;
                    v5130 = _p9;
                    v5131 = _p10;
                    v5132 = _p11;
                    v5133 = _p12;
                    v5134 = _p13;
                    v5135 = _p14;
                    v5136 = _p15;
                    v5137 = _p16;
                    v5138 = _p17;
                    v5139 = _p18;
                    v5140 = _p19;
                    v5141 = _p20;
                    v5142 = _p21;
                    v5143 = _p22;
                    v5144 = _p23;
                    v5145 = _p24;
                    v5146 = _p25;
                }
                uint v5147 = (v329 >> 16u) & 255u;
                bool v5148 = (v5147 == 255u);
                if (v5148)
                {
                    {
                        uint _p0 = v5122;
                        uint _p1 = v5123;
                        uint _p2 = v5124;
                        uint _p3 = v5125;
                        uint _p4 = v3263;
                        v5179 = _p0;
                        v5180 = _p1;
                        v5181 = _p2;
                        v5182 = _p3;
                        v5183 = _p4;
                    }
                }
                else
                {
                    uint v5168 = sz_T11;
                    uint v5169 = (v5168 >> 8u);
                    uint v5170 = (v5147 << 2u);
                    uint v5171 = (v3238 + v5170);
                    uint rl_104 = T11.Load(raw_addr(v5171, b11));
                    float v5175 = asfloat(rl_104);
                    uint v5176 = asuint(v5175);
                    {
                        uint _p0 = 0u;
                        uint _p1 = 0u;
                        uint _p2 = v5169;
                        uint _p3 = 0u;
                        uint _p4 = v5176;
                        v5179 = _p0;
                        v5180 = _p1;
                        v5181 = _p2;
                        v5182 = _p3;
                        v5183 = _p4;
                    }
                }
                {
                    uint _p0 = v5121;
                    uint _p1 = v5179;
                    uint _p2 = v5180;
                    uint _p3 = v5181;
                    uint _p4 = v5182;
                    uint _p5 = v5126;
                    uint _p6 = v5127;
                    uint _p7 = v5128;
                    uint _p8 = v5129;
                    uint _p9 = v5130;
                    uint _p10 = v5131;
                    uint _p11 = v5132;
                    uint _p12 = v5133;
                    uint _p13 = v5134;
                    uint _p14 = v5135;
                    uint _p15 = v5136;
                    uint _p16 = v5137;
                    uint _p17 = v5183;
                    float _p18 = v5138;
                    float _p19 = v5139;
                    float _p20 = v5140;
                    float _p21 = v5141;
                    float _p22 = v5142;
                    float _p23 = v5143;
                    uint _p24 = v5144;
                    float _p25 = v5145;
                    float _p26 = v5146;
                    v5185 = _p0;
                    v5186 = _p1;
                    v5187 = _p2;
                    v5188 = _p3;
                    v5189 = _p4;
                    v5190 = _p5;
                    v5191 = _p6;
                    v5192 = _p7;
                    v5193 = _p8;
                    v5194 = _p9;
                    v5195 = _p10;
                    v5196 = _p11;
                    v5197 = _p12;
                    v5198 = _p13;
                    v5199 = _p14;
                    v5200 = _p15;
                    v5201 = _p16;
                    v5202 = _p17;
                    v5203 = _p18;
                    v5204 = _p19;
                    v5205 = _p20;
                    v5206 = _p21;
                    v5207 = _p22;
                    v5208 = _p23;
                    v5209 = _p24;
                    v5210 = _p25;
                    v5211 = _p26;
                }
            }
            else
            {
                {
                    uint _p0 = v4255;
                    uint _p1 = v5090;
                    uint _p2 = v5091;
                    uint _p3 = v5092;
                    uint _p4 = v5093;
                    uint _p5 = v5094;
                    uint _p6 = v5095;
                    uint _p7 = v5096;
                    uint _p8 = v5097;
                    uint _p9 = v5098;
                    uint _p10 = v5099;
                    uint _p11 = v5100;
                    uint _p12 = v5101;
                    uint _p13 = v5102;
                    uint _p14 = v5103;
                    uint _p15 = v5104;
                    uint _p16 = v5105;
                    uint _p17 = v3263;
                    float _p18 = v5106;
                    float _p19 = v5107;
                    float _p20 = v5108;
                    float _p21 = v5109;
                    float _p22 = v5110;
                    float _p23 = v5111;
                    uint _p24 = v5112;
                    float _p25 = v5113;
                    float _p26 = v5114;
                    v5185 = _p0;
                    v5186 = _p1;
                    v5187 = _p2;
                    v5188 = _p3;
                    v5189 = _p4;
                    v5190 = _p5;
                    v5191 = _p6;
                    v5192 = _p7;
                    v5193 = _p8;
                    v5194 = _p9;
                    v5195 = _p10;
                    v5196 = _p11;
                    v5197 = _p12;
                    v5198 = _p13;
                    v5199 = _p14;
                    v5200 = _p15;
                    v5201 = _p16;
                    v5202 = _p17;
                    v5203 = _p18;
                    v5204 = _p19;
                    v5205 = _p20;
                    v5206 = _p21;
                    v5207 = _p22;
                    v5208 = _p23;
                    v5209 = _p24;
                    v5210 = _p25;
                    v5211 = _p26;
                }
            }
        }
        bool v5212 = (int(v5202) < 0);
        if (v5212)
        {
            {
                uint _p0 = v5185;
                uint _p1 = v5186;
                uint _p2 = v5187;
                uint _p3 = v5188;
                uint _p4 = v5189;
                uint _p5 = v5190;
                uint _p6 = v5191;
                uint _p7 = v5192;
                uint _p8 = v5193;
                uint _p9 = v5194;
                uint _p10 = v5195;
                uint _p11 = v5196;
                uint _p12 = v5197;
                uint _p13 = v5198;
                uint _p14 = v5199;
                uint _p15 = v5200;
                uint _p16 = v5201;
                uint _p17 = 0u;
                v5325 = _p0;
                v5326 = _p1;
                v5327 = _p2;
                v5328 = _p3;
                v5329 = _p4;
                v5330 = _p5;
                v5331 = _p6;
                v5332 = _p7;
                v5333 = _p8;
                v5334 = _p9;
                v5335 = _p10;
                v5336 = _p11;
                v5337 = _p12;
                v5338 = _p13;
                v5339 = _p14;
                v5340 = _p15;
                v5341 = _p16;
                v5342 = _p17;
            }
        }
        else
        {
            uint v5214 = (v5202 + 2u);
            uint v5215 = (v5214 * 100u);
            uint3 rl_105 = T3.Load3(raw_addr(v5215, b3));
            float v5224 = asfloat(rl_105.x);
            uint v5225 = asuint(v5224);
            float v5230 = asfloat(rl_105.y);
            uint v5231 = asuint(v5230);
            float v5236 = asfloat(rl_105.z);
            uint v5237 = asuint(v5236);
            uint rl_106 = T3.Load(raw_addr(v5215 + 16u, b3));
            float v5241 = asfloat(rl_106);
            uint v5242 = asuint(v5241);
            uint rl_107 = T3.Load(raw_addr(v5215 + 32u, b3));
            float v5246 = asfloat(rl_107);
            uint v5247 = asuint(v5246);
            uint4 rl_108 = T3.Load4(raw_addr(v5215 + 52u, b3));
            float v5253 = asfloat(rl_108.x);
            uint v5254 = asuint(v5253);
            float v5259 = asfloat(rl_108.y);
            uint v5260 = asuint(v5259);
            float v5265 = asfloat(rl_108.z);
            uint v5266 = asuint(v5265);
            float v5271 = asfloat(rl_108.w);
            uint v5272 = asuint(v5271);
            uint4 rl_109 = T3.Load4(raw_addr(v5215 + 68u, b3));
            float v5277 = asfloat(rl_109.x);
            uint v5278 = asuint(v5277);
            float v5283 = asfloat(rl_109.y);
            uint v5284 = asuint(v5283);
            float v5289 = asfloat(rl_109.z);
            uint v5290 = asuint(v5289);
            float v5295 = asfloat(rl_109.w);
            uint v5296 = asuint(v5295);
            uint4 rl_110 = T3.Load4(raw_addr(v5215 + 84u, b3));
            float v5300 = asfloat(rl_110.x);
            uint v5301 = asuint(v5300);
            float v5306 = asfloat(rl_110.y);
            uint v5307 = asuint(v5306);
            float v5312 = asfloat(rl_110.z);
            uint v5313 = asuint(v5312);
            float v5318 = asfloat(rl_110.w);
            uint v5319 = asuint(v5318);
            uint v5320 = (v5237 | v5225);
            bool v5321 = (v5320 != 0u);
            uint v5322 = select(v5321, 4294967295u, 0u);
            {
                uint _p0 = v5242;
                uint _p1 = v5254;
                uint _p2 = v5260;
                uint _p3 = v5266;
                uint _p4 = v5272;
                uint _p5 = v5278;
                uint _p6 = v5284;
                uint _p7 = v5290;
                uint _p8 = v5296;
                uint _p9 = v5225;
                uint _p10 = v5231;
                uint _p11 = v5237;
                uint _p12 = v5247;
                uint _p13 = v5301;
                uint _p14 = v5307;
                uint _p15 = v5313;
                uint _p16 = v5319;
                uint _p17 = v5322;
                v5325 = _p0;
                v5326 = _p1;
                v5327 = _p2;
                v5328 = _p3;
                v5329 = _p4;
                v5330 = _p5;
                v5331 = _p6;
                v5332 = _p7;
                v5333 = _p8;
                v5334 = _p9;
                v5335 = _p10;
                v5336 = _p11;
                v5337 = _p12;
                v5338 = _p13;
                v5339 = _p14;
                v5340 = _p15;
                v5341 = _p16;
                v5342 = _p17;
            }
        }
        bool v5343 = (4294967295u == v5342);
        if (v5343)
        {
            bool v5346 = (v5334 == 0u);
            if (v5346)
            {
                {
                    float _p0 = v5205;
                    float _p1 = v5206;
                    float _p2 = v5207;
                    float _p3 = 0.0f;
                    v5655 = _p0;
                    v5656 = _p1;
                    v5657 = _p2;
                    v5658 = _p3;
                }
            }
            else
            {
                uint v5348 = (v5333 & 1048576u);
                bool v5349 = (v5348 == 0u);
                if (v5349)
                {
                    uint v5364 = (v5334 & 134217727u);
                    uint v5365 = min(v5364, 606782u);
                    Texture2D<float4> _th_5368 = ResourceDescriptorHeap[v5365]; float4 tx_5368 = _th_5368.Sample(smp80, float2(v202, v203));
                    float v5369 = tx_5368.x;
                    float v5370 = tx_5368.y;
                    float v5371 = tx_5368.z;
                    float v5372 = tx_5368.w;
                    {
                        float _p0 = v5369;
                        float _p1 = v5370;
                        float _p2 = v5371;
                        float _p3 = v5372;
                        v5374 = _p0;
                        v5375 = _p1;
                        v5376 = _p2;
                        v5377 = _p3;
                    }
                }
                else
                {
                    uint v5351 = (v5334 >> 8u) & 255u;
                    float v5352 = float(v5351);
                    uint v5353 = (v5334 >> 16u) & 255u;
                    float v5354 = float(v5353);
                    uint v5355 = (v5334 >> 24u);
                    float v5356 = float(v5355);
                    uint v5357 = (v5334 & 255u);
                    float v5358 = float(v5357);
                    float v5359 = (asfloat(0x3b808081u) * v5352);
                    float v5360 = (asfloat(0x3b808081u) * v5354);
                    float v5361 = (asfloat(0x3b808081u) * v5356);
                    float v5362 = (asfloat(0x3b808081u) * v5358);
                    {
                        float _p0 = v5362;
                        float _p1 = v5359;
                        float _p2 = v5360;
                        float _p3 = v5361;
                        v5374 = _p0;
                        v5375 = _p1;
                        v5376 = _p2;
                        v5377 = _p3;
                    }
                }
                uint v5378 = (v5337 >> 24u);
                float v5379 = float(v5378);
                float v5380 = (asfloat(0x3b808081u) * v5377);
                uint v5381 = (v5333 & 4096u);
                bool v5382 = (v5381 != 0u);
                float v5383 = (v5380 * v5379);
                if (v5382)
                {
                    {
                        float _p0 = v5205;
                        float _p1 = v5206;
                        float _p2 = v5207;
                        float _p3 = v5383;
                        v5655 = _p0;
                        v5656 = _p1;
                        v5657 = _p2;
                        v5658 = _p3;
                    }
                }
                else
                {
                    bool v5385 = (v5327 < 16777216u);
                    if (v5385)
                    {
                        {
                            float _p0 = 0.0f;
                            float _p1 = 0.0f;
                            float _p2 = 0.0f;
                            float _p3 = 0.0f;
                            float _p4 = v5374;
                            float _p5 = v5376;
                            float _p6 = v5375;
                            v5438 = _p0;
                            v5439 = _p1;
                            v5440 = _p2;
                            v5441 = _p3;
                            v5442 = _p4;
                            v5443 = _p5;
                            v5444 = _p6;
                        }
                    }
                    else
                    {
                        uint v5387 = (v5327 & 255u);
                        float v5388 = float(v5387);
                        uint v5389 = (v5327 >> 8u) & 255u;
                        float v5390 = float(v5389);
                        uint v5391 = (v5327 >> 16u) & 255u;
                        float v5392 = float(v5391);
                        uint v5393 = (v5327 >> 24u);
                        float v5394 = float(v5393);
                        bool v5395 = (0.5f > v5375);
                        if (v5395)
                        {
                            uint v5412 = (v5326 & 255u);
                            float v5413 = float(v5412);
                            uint v5414 = (v5326 >> 8u) & 255u;
                            float v5415 = float(v5414);
                            uint v5416 = (v5326 >> 16u) & 255u;
                            float v5417 = float(v5416);
                            float v5418 = (v5375 + v5375);
                            float v5419 = (v5388 - v5413);
                            float v5420 = (v5390 - v5415);
                            float v5421 = (v5392 - v5417);
                            float v5422 = mad(v5419, v5418, v5413);
                            float v5423 = mad(v5420, v5418, v5415);
                            float v5424 = mad(v5421, v5418, v5417);
                            {
                                float _p0 = v5422;
                                float _p1 = v5423;
                                float _p2 = v5424;
                                v5426 = _p0;
                                v5427 = _p1;
                                v5428 = _p2;
                            }
                        }
                        else
                        {
                            uint v5397 = (v5328 >> 16u) & 255u;
                            float v5398 = float(v5397);
                            uint v5399 = (v5328 >> 8u) & 255u;
                            float v5400 = float(v5399);
                            uint v5401 = (v5328 & 255u);
                            float v5402 = float(v5401);
                            float v5403 = (v5375 + -0.5f);
                            float v5404 = (v5403 * 2.0f);
                            float v5405 = (v5398 - v5392);
                            float v5406 = (v5400 - v5390);
                            float v5407 = (v5402 - v5388);
                            float v5408 = mad(v5405, v5404, v5392);
                            float v5409 = mad(v5406, v5404, v5390);
                            float v5410 = mad(v5407, v5404, v5388);
                            {
                                float _p0 = v5410;
                                float _p1 = v5409;
                                float _p2 = v5408;
                                v5426 = _p0;
                                v5427 = _p1;
                                v5428 = _p2;
                            }
                        }
                        float v5429 = (asfloat(0x3b808081u) * v5428);
                        float v5430 = (asfloat(0x3b808081u) * v5394);
                        float v5431 = (asfloat(0x3b808081u) * v5427);
                        float v5432 = (asfloat(0x3b808081u) * v5426);
                        float v5433 = (v5429 * v5430);
                        float v5434 = (v5431 * v5430);
                        float v5435 = (v5432 * v5430);
                        {
                            float _p0 = v5433;
                            float _p1 = v5383;
                            float _p2 = v5434;
                            float _p3 = v5435;
                            float _p4 = v5435;
                            float _p5 = v5433;
                            float _p6 = v5434;
                            v5438 = _p0;
                            v5439 = _p1;
                            v5440 = _p2;
                            v5441 = _p3;
                            v5442 = _p4;
                            v5443 = _p5;
                            v5444 = _p6;
                        }
                    }
                    bool v5445 = (v5331 < 16777216u);
                    bool _run_5510 = false;
                    if (v5445)
                    {
                        bool v5508 = (v5339 < 16777216u);
                        if (v5508)
                        {
                            {
                                float _p0 = v5383;
                                float _p1 = v5442;
                                float _p2 = v5443;
                                float _p3 = v5444;
                                v5574 = _p0;
                                v5575 = _p1;
                                v5576 = _p2;
                                v5577 = _p3;
                            }
                        }
                        else
                        {
                            {
                                float _p0 = v5438;
                                float _p1 = v5439;
                                float _p2 = v5440;
                                float _p3 = v5441;
                                v5511 = _p0;
                                v5512 = _p1;
                                v5513 = _p2;
                                v5514 = _p3;
                            }
                            _run_5510 = true;
                        }
                    }
                    else
                    {
                        uint v5447 = (v5331 & 255u);
                        float v5448 = float(v5447);
                        uint v5449 = (v5331 >> 8u) & 255u;
                        float v5450 = float(v5449);
                        uint v5451 = (v5331 >> 16u) & 255u;
                        float v5452 = float(v5451);
                        uint v5453 = (v5331 >> 24u);
                        float v5454 = float(v5453);
                        bool v5455 = (0.5f > v5375);
                        if (v5455)
                        {
                            uint v5472 = (v5330 & 255u);
                            float v5473 = float(v5472);
                            uint v5474 = (v5330 >> 8u) & 255u;
                            float v5475 = float(v5474);
                            uint v5476 = (v5330 >> 16u) & 255u;
                            float v5477 = float(v5476);
                            float v5478 = (v5375 + v5375);
                            float v5479 = (v5448 - v5473);
                            float v5480 = (v5450 - v5475);
                            float v5481 = (v5452 - v5477);
                            float v5482 = mad(v5479, v5478, v5473);
                            float v5483 = mad(v5480, v5478, v5475);
                            float v5484 = mad(v5481, v5478, v5477);
                            {
                                float _p0 = v5482;
                                float _p1 = v5483;
                                float _p2 = v5484;
                                v5486 = _p0;
                                v5487 = _p1;
                                v5488 = _p2;
                            }
                        }
                        else
                        {
                            uint v5457 = (v5332 >> 16u) & 255u;
                            float v5458 = float(v5457);
                            uint v5459 = (v5332 >> 8u) & 255u;
                            float v5460 = float(v5459);
                            uint v5461 = (v5332 & 255u);
                            float v5462 = float(v5461);
                            float v5463 = (v5375 + -0.5f);
                            float v5464 = (v5463 * 2.0f);
                            float v5465 = (v5458 - v5452);
                            float v5466 = (v5460 - v5450);
                            float v5467 = (v5462 - v5448);
                            float v5468 = mad(v5465, v5464, v5452);
                            float v5469 = mad(v5466, v5464, v5450);
                            float v5470 = mad(v5467, v5464, v5448);
                            {
                                float _p0 = v5470;
                                float _p1 = v5469;
                                float _p2 = v5468;
                                v5486 = _p0;
                                v5487 = _p1;
                                v5488 = _p2;
                            }
                        }
                        float v5489 = (asfloat(0x3b808081u) * v5454);
                        float v5490 = (asfloat(0x3b808081u) * v5487);
                        float v5491 = (asfloat(0x3b808081u) * v5488);
                        float v5492 = (asfloat(0x3b808081u) * v5486);
                        float v5493 = max(v5439, v5374);
                        float v5494 = (v5489 * v5374);
                        float v5495 = (-v5489);
                        float v5496 = mad(v5495, v5374, 1.0f);
                        float v5497 = min(v5493, v5383);
                        float v5498 = (v5491 * v5494);
                        float v5499 = (v5490 * v5494);
                        float v5500 = (v5494 * v5492);
                        float v5501 = mad(v5496, v5438, v5498);
                        float v5502 = mad(v5496, v5440, v5499);
                        float v5503 = mad(v5496, v5441, v5500);
                        bool v5504 = (v5339 < 16777216u);
                        if (v5504)
                        {
                            {
                                float _p0 = v5497;
                                float _p1 = v5503;
                                float _p2 = v5501;
                                float _p3 = v5502;
                                v5574 = _p0;
                                v5575 = _p1;
                                v5576 = _p2;
                                v5577 = _p3;
                            }
                        }
                        else
                        {
                            {
                                float _p0 = v5501;
                                float _p1 = v5497;
                                float _p2 = v5502;
                                float _p3 = v5503;
                                v5511 = _p0;
                                v5512 = _p1;
                                v5513 = _p2;
                                v5514 = _p3;
                            }
                            _run_5510 = true;
                        }
                    }
                    if (_run_5510)
                    {
                        uint v5515 = (v5339 & 255u);
                        float v5516 = float(v5515);
                        uint v5517 = (v5339 >> 8u) & 255u;
                        float v5518 = float(v5517);
                        uint v5519 = (v5339 >> 16u) & 255u;
                        float v5520 = float(v5519);
                        uint v5521 = (v5339 >> 24u);
                        float v5522 = float(v5521);
                        bool v5523 = (0.5f > v5375);
                        if (v5523)
                        {
                            uint v5540 = (v5338 & 255u);
                            float v5541 = float(v5540);
                            uint v5542 = (v5338 >> 8u) & 255u;
                            float v5543 = float(v5542);
                            uint v5544 = (v5338 >> 16u) & 255u;
                            float v5545 = float(v5544);
                            float v5546 = (v5375 + v5375);
                            float v5547 = (v5516 - v5541);
                            float v5548 = (v5518 - v5543);
                            float v5549 = (v5520 - v5545);
                            float v5550 = mad(v5547, v5546, v5541);
                            float v5551 = mad(v5548, v5546, v5543);
                            float v5552 = mad(v5549, v5546, v5545);
                            {
                                float _p0 = v5552;
                                float _p1 = v5551;
                                float _p2 = v5550;
                                v5554 = _p0;
                                v5555 = _p1;
                                v5556 = _p2;
                            }
                        }
                        else
                        {
                            uint v5525 = (v5340 >> 16u) & 255u;
                            float v5526 = float(v5525);
                            uint v5527 = (v5340 >> 8u) & 255u;
                            float v5528 = float(v5527);
                            uint v5529 = (v5340 & 255u);
                            float v5530 = float(v5529);
                            float v5531 = (v5375 + -0.5f);
                            float v5532 = (v5531 * 2.0f);
                            float v5533 = (v5526 - v5520);
                            float v5534 = (v5528 - v5518);
                            float v5535 = (v5530 - v5516);
                            float v5536 = mad(v5533, v5532, v5520);
                            float v5537 = mad(v5534, v5532, v5518);
                            float v5538 = mad(v5535, v5532, v5516);
                            {
                                float _p0 = v5536;
                                float _p1 = v5537;
                                float _p2 = v5538;
                                v5554 = _p0;
                                v5555 = _p1;
                                v5556 = _p2;
                            }
                        }
                        float v5557 = (asfloat(0x3b808081u) * v5522);
                        float v5558 = (asfloat(0x3b808081u) * v5556);
                        float v5559 = (asfloat(0x3b808081u) * v5555);
                        float v5560 = (asfloat(0x3b808081u) * v5554);
                        float v5561 = (v5557 * v5376);
                        float v5562 = (-v5557);
                        float v5563 = mad(v5562, v5376, 1.0f);
                        float v5564 = (v5561 * v5558);
                        float v5565 = (v5559 * v5561);
                        float v5566 = (v5560 * v5561);
                        float v5567 = max(v5512, v5376);
                        float v5568 = mad(v5563, v5514, v5564);
                        float v5569 = mad(v5563, v5513, v5565);
                        float v5570 = mad(v5563, v5511, v5566);
                        float v5571 = min(v5567, v5383);
                        {
                            float _p0 = v5571;
                            float _p1 = v5568;
                            float _p2 = v5570;
                            float _p3 = v5569;
                            v5574 = _p0;
                            v5575 = _p1;
                            v5576 = _p2;
                            v5577 = _p3;
                        }
                    }
                    float v5578 = asfloat(v5329);
                    bool v5579 = (v5578 == 1.0f);
                    if (v5579)
                    {
                        {
                            float _p0 = v5575;
                            float _p1 = v5576;
                            float _p2 = v5577;
                            v5627 = _p0;
                            v5628 = _p1;
                            v5629 = _p2;
                        }
                    }
                    else
                    {
                        float v5581 = max(v5577, v5576);
                        float v5582 = min(v5577, v5576);
                        bool v5583 = (v5577 < v5576);
                        float v5584 = min(v5575, v5581);
                        float v5585 = max(v5575, v5581);
                        float v5586 = select(v5583, -1.0f, 0.0f);
                        float v5587 = select(v5583, asfloat(0x3f2aaaabu), asfloat(0xbeaaaaabu));
                        float v5588 = min(v5584, v5582);
                        bool v5589 = (v5575 < v5581);
                        float v5590 = (v5584 - v5582);
                        float v5591 = (v5585 - v5588);
                        float v5592 = select(v5589, v5587, v5586);
                        float v5593 = (asfloat(0x2edbe6ffu) + v5585);
                        float v5594 = mad(asfloat(0x40c00000u), v5591, asfloat(0x2edbe6ffu));
                        float v5595 = (1.0f / v5593);
                        float v5596 = (1.0f / v5594);
                        float v5597 = (v5591 * v5595);
                        bool v5598 = (v5591 == 0.0f);
                        float v5599 = select(v5598, 0.0f, v5597);
                        float v5600 = mad(v5590, v5596, v5592);
                        float v5601 = asfloat(v5329);
                        float v5602 = (v5601 * v5599);
                        float v5603 = abs(v5600);
                        float v5604 = mad(v5603, asfloat(0x40c00000u), -3.0f);
                        float v5605 = mad(asfloat(0x40c00000u), v5603, -2.0f);
                        float v5606 = mad(asfloat(0x40c00000u), v5603, -4.0f);
                        float v5607 = abs(v5604);
                        float v5608 = (v5607 + -1.0f);
                        float v5609 = saturate(v5608);
                        float v5610 = abs(v5605);
                        float v5611 = (2.0f - v5610);
                        float v5612 = saturate(v5611);
                        float v5613 = abs(v5606);
                        float v5614 = (2.0f - v5613);
                        float v5615 = saturate(v5614);
                        float v5616 = (-1.0f + v5609);
                        float v5617 = (-1.0f + v5612);
                        float v5618 = (-1.0f + v5615);
                        float v5619 = mad(v5616, v5602, 1.0f);
                        float v5620 = mad(v5617, v5602, 1.0f);
                        float v5621 = mad(v5618, v5602, 1.0f);
                        float v5622 = (v5619 * v5585);
                        float v5623 = (v5620 * v5585);
                        float v5624 = (v5621 * v5585);
                        {
                            float _p0 = v5622;
                            float _p1 = v5624;
                            float _p2 = v5623;
                            v5627 = _p0;
                            v5628 = _p1;
                            v5629 = _p2;
                        }
                    }
                    uint v5630 = (v5341 >> 8u) & 255u;
                    float v5631 = float(v5630);
                    uint v5632 = (v5333 & 65536u);
                    float v5633 = (1.0f - v5574);
                    bool v5634 = (v5632 == 0u);
                    float v5635 = (asfloat(0x3b808081u) * v5631);
                    float v5636 = mad(asfloat(0xbb808081u), v5631, 1.0f);
                    float v5637 = mad(v5635, v5205, v5636);
                    float v5638 = mad(v5635, v5206, v5636);
                    float v5639 = mad(v5635, v5207, v5636);
                    float v5640 = (v5627 * v5637);
                    float v5641 = (v5629 * v5638);
                    float v5642 = (v5628 * v5639);
                    float v5643 = (v5640 * v5574);
                    float v5644 = (v5641 * v5574);
                    float v5645 = (v5642 * v5574);
                    float v5646 = select(v5634, v5643, v5640);
                    float v5647 = mad(v5633, v5205, v5646);
                    float v5648 = select(v5634, v5644, v5641);
                    float v5649 = mad(v5633, v5206, v5648);
                    float v5650 = select(v5634, v5645, v5642);
                    float v5651 = mad(v5633, v5207, v5650);
                    {
                        float _p0 = v5647;
                        float _p1 = v5649;
                        float _p2 = v5651;
                        float _p3 = v5574;
                        v5655 = _p0;
                        v5656 = _p1;
                        v5657 = _p2;
                        v5658 = _p3;
                    }
                }
            }
            bool v5659 = (0.0f < v5658);
            bool v5660 = (v5335 != 0u);
            bool v5661 = and(v5660, v5659);
            bool v5662 = (!v5661);
            if (v5662)
            {
                {
                    float _p0 = v1969;
                    float _p1 = v1970;
                    float _p2 = v1971;
                    uint _p3 = v5209;
                    float _p4 = v5210;
                    float _p5 = v5211;
                    v5713 = _p0;
                    v5714 = _p1;
                    v5715 = _p2;
                    v5716 = _p3;
                    v5717 = _p4;
                    v5718 = _p5;
                }
            }
            else
            {
                uint v5664 = (v5333 & 2097152u);
                bool v5665 = (v5664 == 0u);
                if (v5665)
                {
                    uint v5674 = (v5335 & 134217727u);
                    uint v5675 = min(v5674, 606782u);
                    Texture2D<float4> _th_5680 = ResourceDescriptorHeap[v5675]; float4 tx_5680 = _th_5680.Sample(s2, float2(v202, v203));
                    float v5681 = tx_5680.x;
                    float v5682 = tx_5680.y;
                    {
                        float _p0 = v5681;
                        float _p1 = v5682;
                        v5684 = _p0;
                        v5685 = _p1;
                    }
                }
                else
                {
                    uint v5667 = (v5335 & 255u);
                    float v5668 = float(v5667);
                    uint v5669 = (v5335 >> 8u) & 255u;
                    float v5670 = float(v5669);
                    float v5671 = (asfloat(0x3b808081u) * v5668);
                    float v5672 = (asfloat(0x3b808081u) * v5670);
                    {
                        float _p0 = v5671;
                        float _p1 = v5672;
                        v5684 = _p0;
                        v5685 = _p1;
                    }
                }
                float v5686 = (1.0f - v5658);
                uint v5687 = (v5333 >> 15u) & 1u;
                float v5688 = asfloat(v5209);
                float v5689 = (v5686 * v5688);
                uint v5690 = asuint(v5689);
                bool v5691 = (v5687 == 1u);
                uint v5692 = select(v5691, v5690, v5209);
                uint v5693 = (v5333 & 512u);
                bool v5694 = (v5693 == 0u);
                if (v5694)
                {
                    {
                        float _p0 = v1969;
                        float _p1 = v1970;
                        float _p2 = v1971;
                        v5704 = _p0;
                        v5705 = _p1;
                        v5706 = _p2;
                    }
                }
                else
                {
                    float v5696 = (v318 - v1970);
                    float v5697 = (v317 - v1971);
                    float v5698 = (v319 - v1969);
                    float v5699 = mad(v5658, v5696, v1970);
                    float v5700 = mad(v5658, v5697, v1971);
                    float v5701 = mad(v5658, v5698, v1969);
                    {
                        float _p0 = v5701;
                        float _p1 = v5699;
                        float _p2 = v5700;
                        v5704 = _p0;
                        v5705 = _p1;
                        v5706 = _p2;
                    }
                }
                float v5707 = mad(v5684, 2.0f, -1.0f);
                float v5708 = mad(v5685, 2.0f, -1.0f);
                float v5709 = mad(v5707, v5658, v5211);
                float v5710 = mad(v5708, v5658, v5210);
                {
                    float _p0 = v5704;
                    float _p1 = v5705;
                    float _p2 = v5706;
                    uint _p3 = v5692;
                    float _p4 = v5710;
                    float _p5 = v5709;
                    v5713 = _p0;
                    v5714 = _p1;
                    v5715 = _p2;
                    v5716 = _p3;
                    v5717 = _p4;
                    v5718 = _p5;
                }
            }
            bool v5719 = (v5336 == 0u);
            if (v5719)
            {
                {
                    float _p0 = v5203;
                    float _p1 = 1.0f;
                    float _p2 = v5208;
                    v5756 = _p0;
                    v5757 = _p1;
                    v5758 = _p2;
                }
            }
            else
            {
                uint v5721 = (v5333 & 4194304u);
                bool v5722 = (v5721 == 0u);
                if (v5722)
                {
                    uint v5734 = (v5336 & 134217727u);
                    uint v5735 = min(v5734, 606782u);
                    Texture2D<float4> _th_5740 = ResourceDescriptorHeap[v5735]; float4 tx_5740 = _th_5740.Sample(s2, float2(v202, v203));
                    float v5741 = tx_5740.x;
                    float v5742 = tx_5740.y;
                    float v5743 = tx_5740.z;
                    {
                        float _p0 = v5741;
                        float _p1 = v5742;
                        float _p2 = v5743;
                        v5745 = _p0;
                        v5746 = _p1;
                        v5747 = _p2;
                    }
                }
                else
                {
                    uint v5724 = (v5336 & 255u);
                    float v5725 = float(v5724);
                    uint v5726 = (v5336 >> 8u) & 255u;
                    float v5727 = float(v5726);
                    uint v5728 = (v5336 >> 16u) & 255u;
                    float v5729 = float(v5728);
                    float v5730 = (asfloat(0x3b808081u) * v5725);
                    float v5731 = (asfloat(0x3b808081u) * v5727);
                    float v5732 = (asfloat(0x3b808081u) * v5729);
                    {
                        float _p0 = v5730;
                        float _p1 = v5731;
                        float _p2 = v5732;
                        v5745 = _p0;
                        v5746 = _p1;
                        v5747 = _p2;
                    }
                }
                float v5748 = (1.0f - v5658);
                float v5749 = (v5748 * v5208);
                float v5750 = (v5748 * v5203);
                float v5751 = mad(v5747, v5658, v5748);
                float v5752 = mad(v5745, v5658, v5749);
                float v5753 = mad(v5746, v5658, v5750);
                {
                    float _p0 = v5753;
                    float _p1 = v5751;
                    float _p2 = v5752;
                    v5756 = _p0;
                    v5757 = _p1;
                    v5758 = _p2;
                }
            }
            bool v5759 = (v5325 != 0u);
            bool v5760 = and(v5759, v5659);
            bool v5761 = (!v5760);
            if (v5761)
            {
                {
                    float _p0 = v5717;
                    float _p1 = v5718;
                    v6211 = _p0;
                    v6212 = _p1;
                }
            }
            else
            {
                uint v5763 = (v5333 & 16777216u);
                bool v5764 = (v5763 == 0u);
                if (v5764)
                {
                    uint v5773 = (v5325 & 134217727u);
                    uint v5774 = min(v5773, 606782u);
                    Texture2D<float4> _th_5779 = ResourceDescriptorHeap[v5774]; float4 tx_5779 = _th_5779.Sample(s2, float2(v202, v203));
                    float v5780 = tx_5779.x;
                    float v5781 = tx_5779.y;
                    {
                        float _p0 = v5780;
                        float _p1 = v5781;
                        v5783 = _p0;
                        v5784 = _p1;
                    }
                }
                else
                {
                    uint v5766 = (v5325 & 255u);
                    float v5767 = float(v5766);
                    uint v5768 = (v5325 >> 8u) & 255u;
                    float v5769 = float(v5768);
                    float v5770 = (asfloat(0x3b808081u) * v5767);
                    float v5771 = (asfloat(0x3b808081u) * v5769);
                    {
                        float _p0 = v5770;
                        float _p1 = v5771;
                        v5783 = _p0;
                        v5784 = _p1;
                    }
                }
                bool v5785 = (0.0f < v5783);
                if (v5785)
                {
                    uint v5788 = (v5337 & 255u);
                    float v5789 = float(v5788);
                    float v5790 = (asfloat(0x3b808081u) * v5783);
                    uint v5791 = (v5337 >> 8u) & 255u;
                    float v5792 = float(v5791);
                    uint v5793 = (v5337 >> 16u) & 255u;
                    float v5794 = float(v5793);
                    float v5795 = (v5790 * v5789);
                    float v5796 = (asfloat(0x3b808081u) * v5784);
                    float v5797 = (256.0f + v202);
                    float v5798 = (256.0f + v203);
                    float v5799 = (asfloat(0x3b808081u) * v5794);
                    float v5800 = (v5796 * v5792);
                    float v5801 = (v5799 * v5799);
                    float v5802 = (v5800 * v5800);
                    float v5803 = max(asfloat(0x38d1b717u), v5802);
                    float v5804 = rcp(v5803);
                    float v5805 = (asfloat(0x45f09009u) * v5804);
                    float v5806 = max(1.0f, v5805);
                    float v5807 = sqrt(v5806);
                    float v5808 = ceil(v5807);
                    uint v5809 = uint(v5808);
                    float v5810 = float(v5809);
                    float v5811 = (1.0f / v5810);
                    uint v5812 = asuint(v5811);
                    float v5813 = (1.0f / v5811);
                    uint v5814 = asuint(v5813);
                    uint v5815 = (v5812 & 8388607u);
                    uint v5816 = (v5815 | 8388608u);
                    uint v5817 = (v5812 >> 23u) & 255u;
                    uint v5818 = (v5817 - 1u);
                    bool v5819 = (v5818 <= 250u);
                    uint v5820 = (v5814 & 8388607u);
                    uint v5821 = (v5820 | 8388608u);
                    uint v5822 = (v5816 * v5821);
                    uint v5823 = (v5814 & 2147483647u);
                    float v5824 = asfloat(v5823);
                    uint v5825 = (v5812 & 2139095040u);
                    float v5826 = asfloat(v5825);
                    float v5827 = (v5824 * v5826);
                    float v5828 = (v5827 * asfloat(0x34000000u));
                    float v5829 = float(int(v5822));
                    float v5830 = (v5829 * v5828);
                    float v5831 = round(v5830);
                    uint v5832 = uint(int(v5831));
                    uint v5833 = (v5814 - v5832);
                    uint v5834 = (v5833 & 8388607u);
                    uint v5835 = (v5834 | 8388608u);
                    uint v5836 = (v5816 * v5835);
                    uint v5837 = (v5836 << 1u);
                    uint v5838 = (0u - v5816);
                    bool v5839 = (int(v5837) > int(v5816));
                    uint v5840 = select(v5839, 1u, 0u);
                    uint v5841 = (v5833 - v5840);
                    bool v5842 = (int(v5837) < int(v5838));
                    uint v5843 = select(v5842, 1u, 0u);
                    uint v5844 = (v5841 + v5843);
                    uint v5845 = select(v5819, v5844, v5814);
                    float v5846 = asfloat(v5845);
                    float v5847 = (v5797 * v5846);
                    bool v5848 = (v5797 == 0.0f);
                    float v5849 = select(v5848, 0.0f, v5847);
                    float v5850 = (v5798 * v5846);
                    bool v5851 = (v5798 == 0.0f);
                    float v5852 = select(v5851, 0.0f, v5850);
                    float v5853 = floor(v5849);
                    float v5854 = floor(v5852);
                    float v5855 = frac(v5849);
                    bool v5856 = (v5855 >= 1.0f);
                    float v5857 = select(v5856, asfloat(0x3f7fffffu), v5855);
                    float v5858 = frac(v5852);
                    bool v5859 = (v5858 >= 1.0f);
                    float v5860 = select(v5859, asfloat(0x3f7fffffu), v5858);
                    float v5861 = (-1.0f + v5853);
                    float v5862 = (-1.0f + v5854);
                    uint v5863 = uint(v5861);
                    uint v5864 = uint(v5862);
                    uint v5865 = (v5863 & 16777215u);
                    uint v5866 = mad(12616645u, v5865, 1013904223u);
                    uint v5867 = (v5864 & 16777215u);
                    uint v5868 = mad(12616645u, v5867, 1013904223u);
                    uint v5869 = (v5868 & 16777215u);
                    uint v5870 = mad(12616645u, v5869, v5866);
                    uint v5871 = (v5870 & 16777215u);
                    uint v5872 = mad(12616645u, v5871, v5868);
                    uint v5873 = (v5870 >> 12u);
                    uint v5874 = (v5872 >> 12u);
                    uint v5875 = (v5873 ^ v5870);
                    uint v5876 = (v5874 ^ v5872);
                    uint v5877 = (v5876 & 16777215u);
                    uint v5878 = mad(12616645u, v5877, v5875);
                    uint v5879 = (v5878 & 16777215u);
                    uint v5880 = mad(12616645u, v5879, v5876);
                    uint v5881 = (v5878 >> 12u);
                    uint v5882 = (v5880 >> 12u);
                    uint v5883 = (16777215u & v5880);
                    uint v5884 = (v5879 ^ v5881);
                    float v5885 = (-1.0f - v5857);
                    uint v5886 = (v5883 ^ v5882);
                    float v5887 = float(v5884);
                    float v5888 = float(v5886);
                    float v5889 = mad(asfloat(0x33800000u), v5887, v5885);
                    float v5890 = (-1.0f - v5860);
                    float v5891 = mad(asfloat(0x33800000u), v5888, v5890);
                    float v5892 = (v5891 * v5891);
                    uint v5893 = uint(v5853);
                    float v5894 = (1.0f + v5853);
                    float v5895 = mad(v5889, v5889, v5892);
                    uint v5896 = (v5893 & 16777215u);
                    uint v5897 = mad(12616645u, v5896, 1013904223u);
                    uint v5898 = uint(v5894);
                    bool v5899 = (1.0f >= v5895);
                    uint v5900 = mad(12616645u, v5869, v5897);
                    float v5901 = select(v5899, v5895, 1.0f);
                    uint v5902 = (v5900 & 16777215u);
                    uint v5903 = mad(12616645u, v5902, v5868);
                    uint v5904 = (v5900 >> 12u);
                    uint v5905 = select(v5899, v5863, 0u);
                    uint v5906 = (v5903 >> 12u);
                    uint v5907 = (v5904 ^ v5900);
                    uint v5908 = (v5906 ^ v5903);
                    uint v5909 = (v5908 & 16777215u);
                    uint v5910 = mad(12616645u, v5909, v5907);
                    uint v5911 = (v5910 & 16777215u);
                    uint v5912 = mad(12616645u, v5911, v5908);
                    uint v5913 = (v5910 >> 12u);
                    uint v5914 = (v5912 >> 12u);
                    uint v5915 = (16777215u & v5912);
                    uint v5916 = (v5911 ^ v5913);
                    uint v5917 = (v5915 ^ v5914);
                    float v5918 = float(v5916);
                    float v5919 = float(v5917);
                    float v5920 = (-v5857);
                    float v5921 = mad(asfloat(0x33800000u), v5918, v5920);
                    float v5922 = mad(asfloat(0x33800000u), v5919, v5890);
                    float v5923 = (v5922 * v5922);
                    float v5924 = mad(v5921, v5921, v5923);
                    uint v5925 = (v5898 & 16777215u);
                    uint v5926 = mad(12616645u, v5925, 1013904223u);
                    bool v5927 = (v5924 <= v5901);
                    float v5928 = select(v5927, v5924, v5901);
                    uint v5929 = (v5868 & 16777215u);
                    uint v5930 = mad(12616645u, v5929, v5926);
                    uint v5931 = select(v5927, v5893, v5905);
                    uint v5932 = (v5930 & 16777215u);
                    uint v5933 = mad(12616645u, v5932, v5868);
                    uint v5934 = (v5930 >> 12u);
                    uint v5935 = (v5933 >> 12u);
                    uint v5936 = (v5934 ^ v5930);
                    uint v5937 = (v5935 ^ v5933);
                    uint v5938 = (v5937 & 16777215u);
                    uint v5939 = mad(12616645u, v5938, v5936);
                    uint v5940 = (v5939 & 16777215u);
                    uint v5941 = mad(12616645u, v5940, v5937);
                    uint v5942 = (v5939 >> 12u);
                    uint v5943 = (v5941 >> 12u);
                    uint v5944 = (16777215u & v5941);
                    uint v5945 = (v5940 ^ v5942);
                    float v5946 = (1.0f - v5857);
                    uint v5947 = (v5944 ^ v5943);
                    float v5948 = float(v5945);
                    float v5949 = float(v5947);
                    float v5950 = mad(asfloat(0x33800000u), v5948, v5946);
                    float v5951 = mad(asfloat(0x33800000u), v5949, v5890);
                    float v5952 = (v5951 * v5951);
                    float v5953 = mad(v5950, v5950, v5952);
                    bool v5954 = (v5953 <= v5928);
                    float v5955 = select(v5954, v5953, v5928);
                    uint v5956 = uint(v5854);
                    uint v5957 = select(v5954, v5898, v5931);
                    float v5958 = (1.0f + v5854);
                    bool v5959 = or(v5927, v5899);
                    bool v5960 = or(v5954, v5959);
                    uint v5961 = select(v5960, v5864, 0u);
                    uint v5962 = (v5956 & 16777215u);
                    uint v5963 = mad(12616645u, v5962, 1013904223u);
                    uint v5964 = uint(v5958);
                    uint v5965 = (v5963 & 16777215u);
                    uint v5966 = mad(12616645u, v5965, v5866);
                    uint v5967 = (v5966 & 16777215u);
                    uint v5968 = mad(12616645u, v5967, v5963);
                    uint v5969 = (v5966 >> 12u);
                    uint v5970 = (v5968 >> 12u);
                    uint v5971 = (v5969 ^ v5966);
                    uint v5972 = (v5970 ^ v5968);
                    uint v5973 = (v5972 & 16777215u);
                    uint v5974 = mad(12616645u, v5973, v5971);
                    uint v5975 = (v5974 & 16777215u);
                    uint v5976 = mad(12616645u, v5975, v5972);
                    uint v5977 = (v5974 >> 12u);
                    uint v5978 = (v5976 >> 12u);
                    uint v5979 = (16777215u & v5976);
                    uint v5980 = (v5975 ^ v5977);
                    uint v5981 = (v5979 ^ v5978);
                    float v5982 = float(v5980);
                    float v5983 = float(v5981);
                    float v5984 = mad(asfloat(0x33800000u), v5982, v5885);
                    float v5985 = (-v5860);
                    float v5986 = mad(asfloat(0x33800000u), v5983, v5985);
                    float v5987 = (v5986 * v5986);
                    float v5988 = mad(v5984, v5984, v5987);
                    bool v5989 = (v5988 <= v5955);
                    float v5990 = select(v5989, v5988, v5955);
                    uint v5991 = mad(12616645u, v5965, v5897);
                    uint v5992 = select(v5989, v5863, v5957);
                    uint v5993 = (v5991 & 16777215u);
                    uint v5994 = mad(12616645u, v5993, v5963);
                    uint v5995 = (v5991 >> 12u);
                    uint v5996 = (v5994 >> 12u);
                    uint v5997 = (v5995 ^ v5991);
                    uint v5998 = (v5996 ^ v5994);
                    uint v5999 = (v5998 & 16777215u);
                    uint v6000 = mad(12616645u, v5999, v5997);
                    uint v6001 = (v6000 & 16777215u);
                    uint v6002 = mad(12616645u, v6001, v5998);
                    uint v6003 = (v6000 >> 12u);
                    uint v6004 = (v6002 >> 12u);
                    uint v6005 = (16777215u & v6002);
                    uint v6006 = (v6001 ^ v6003);
                    uint v6007 = (v6005 ^ v6004);
                    float v6008 = float(v6006);
                    float v6009 = float(v6007);
                    float v6010 = mad(asfloat(0x33800000u), v6008, v5920);
                    float v6011 = mad(asfloat(0x33800000u), v6009, v5985);
                    float v6012 = (v6011 * v6011);
                    float v6013 = mad(v6010, v6010, v6012);
                    uint v6014 = mad(12616645u, v5965, v5926);
                    bool v6015 = (v6013 <= v5990);
                    uint v6016 = (v6014 & 16777215u);
                    uint v6017 = mad(12616645u, v6016, v5963);
                    float v6018 = select(v6015, v6013, v5990);
                    uint v6019 = (v6014 >> 12u);
                    uint v6020 = (v6017 >> 12u);
                    uint v6021 = select(v6015, v5893, v5992);
                    uint v6022 = (v6019 ^ v6014);
                    uint v6023 = (v6020 ^ v6017);
                    uint v6024 = (v6023 & 16777215u);
                    uint v6025 = mad(12616645u, v6024, v6022);
                    uint v6026 = (v6025 & 16777215u);
                    uint v6027 = mad(12616645u, v6026, v6023);
                    uint v6028 = (v6025 >> 12u);
                    uint v6029 = (v6027 >> 12u);
                    uint v6030 = (16777215u & v6027);
                    uint v6031 = (v6026 ^ v6028);
                    uint v6032 = (v6030 ^ v6029);
                    float v6033 = float(v6031);
                    float v6034 = float(v6032);
                    float v6035 = mad(asfloat(0x33800000u), v6033, v5946);
                    float v6036 = mad(asfloat(0x33800000u), v6034, v5985);
                    float v6037 = (1.0f - v5860);
                    float v6038 = (v6036 * v6036);
                    float v6039 = mad(v6035, v6035, v6038);
                    bool v6040 = (v6039 <= v6018);
                    float v6041 = select(v6040, v6039, v6018);
                    uint v6042 = select(v6040, v5898, v6021);
                    bool v6043 = or(v6015, v5989);
                    bool v6044 = or(v6040, v6043);
                    uint v6045 = select(v6044, v5956, v5961);
                    uint v6046 = (v5964 & 16777215u);
                    uint v6047 = mad(12616645u, v6046, 1013904223u);
                    uint v6048 = (v6047 & 16777215u);
                    uint v6049 = mad(12616645u, v6048, v5866);
                    uint v6050 = (v6049 & 16777215u);
                    uint v6051 = mad(12616645u, v6050, v6047);
                    uint v6052 = (v6049 >> 12u);
                    uint v6053 = (v6051 >> 12u);
                    uint v6054 = (v6052 ^ v6049);
                    uint v6055 = (v6053 ^ v6051);
                    uint v6056 = (v6055 & 16777215u);
                    uint v6057 = mad(12616645u, v6056, v6054);
                    uint v6058 = (v6057 & 16777215u);
                    uint v6059 = mad(12616645u, v6058, v6055);
                    uint v6060 = (v6057 >> 12u);
                    uint v6061 = (v6059 >> 12u);
                    uint v6062 = (16777215u & v6059);
                    uint v6063 = (v6058 ^ v6060);
                    uint v6064 = (v6062 ^ v6061);
                    float v6065 = float(v6063);
                    float v6066 = float(v6064);
                    float v6067 = mad(asfloat(0x33800000u), v6065, v5885);
                    float v6068 = mad(asfloat(0x33800000u), v6066, v6037);
                    float v6069 = (v6068 * v6068);
                    float v6070 = mad(v6067, v6067, v6069);
                    bool v6071 = (v6070 <= v6041);
                    float v6072 = select(v6071, v6070, v6041);
                    uint v6073 = mad(12616645u, v6048, v5897);
                    uint v6074 = select(v6071, v5863, v6042);
                    uint v6075 = (v6073 & 16777215u);
                    uint v6076 = mad(12616645u, v6075, v6047);
                    uint v6077 = (v6073 >> 12u);
                    uint v6078 = (v6076 >> 12u);
                    uint v6079 = (v6077 ^ v6073);
                    uint v6080 = (v6078 ^ v6076);
                    uint v6081 = (v6080 & 16777215u);
                    uint v6082 = mad(12616645u, v6081, v6079);
                    uint v6083 = (v6082 & 16777215u);
                    uint v6084 = mad(12616645u, v6083, v6080);
                    uint v6085 = (v6082 >> 12u);
                    uint v6086 = (v6084 >> 12u);
                    uint v6087 = (16777215u & v6084);
                    uint v6088 = (v6083 ^ v6085);
                    uint v6089 = (v6087 ^ v6086);
                    float v6090 = float(v6088);
                    float v6091 = float(v6089);
                    float v6092 = mad(asfloat(0x33800000u), v6090, v5920);
                    float v6093 = mad(asfloat(0x33800000u), v6091, v6037);
                    float v6094 = (v6093 * v6093);
                    float v6095 = mad(v6092, v6092, v6094);
                    bool v6096 = (v6095 <= v6072);
                    float v6097 = select(v6096, v6095, v6072);
                    uint v6098 = (v6047 & 16777215u);
                    uint v6099 = mad(12616645u, v6098, v5926);
                    uint v6100 = select(v6096, v5893, v6074);
                    uint v6101 = (v6099 & 16777215u);
                    uint v6102 = mad(12616645u, v6101, v6047);
                    uint v6103 = (v6099 >> 12u);
                    uint v6104 = (v6102 >> 12u);
                    uint v6105 = (v6103 ^ v6099);
                    uint v6106 = (v6104 ^ v6102);
                    uint v6107 = (v6106 & 16777215u);
                    uint v6108 = mad(12616645u, v6107, v6105);
                    uint v6109 = (v6108 & 16777215u);
                    uint v6110 = mad(12616645u, v6109, v6106);
                    uint v6111 = (v6108 >> 12u);
                    uint v6112 = (v6110 >> 12u);
                    uint v6113 = (16777215u & v6110);
                    uint v6114 = (v6109 ^ v6111);
                    uint v6115 = (v6113 ^ v6112);
                    float v6116 = float(v6114);
                    float v6117 = float(v6115);
                    float v6118 = mad(asfloat(0x33800000u), v6116, v5946);
                    float v6119 = mad(asfloat(0x33800000u), v6117, v6037);
                    float v6120 = (v6119 * v6119);
                    float v6121 = mad(v6118, v6118, v6120);
                    bool v6122 = (v6121 <= v6097);
                    uint v6123 = select(v6122, v5898, v6100);
                    bool v6124 = or(v6096, v6071);
                    bool v6125 = or(v6122, v6124);
                    uint v6126 = select(v6125, v5964, v6045);
                    uint v6127 = (v6123 & 16777215u);
                    uint v6128 = mad(12616645u, v6127, 1013904223u);
                    uint v6129 = (v6126 & 16777215u);
                    uint v6130 = mad(12616645u, v6129, 1013904223u);
                    uint v6131 = (v6130 & 16777215u);
                    uint v6132 = mad(v6131, 4910730u, v6128);
                    uint v6133 = (v6132 & 16777215u);
                    uint v6134 = mad(v6133, 4910730u, v6130);
                    uint v6135 = (v6132 >> 12u);
                    uint v6136 = (v6134 & 16777215u);
                    uint v6137 = mad(v6133, v6136, 3125472906u);
                    uint v6138 = (v6134 >> 12u);
                    uint v6139 = (v6135 ^ v6132);
                    uint v6140 = (v6137 >> 12u);
                    uint v6141 = (v6138 ^ v6134);
                    uint v6142 = (v6140 ^ v6137);
                    uint v6143 = (v6141 & 16777215u);
                    uint v6144 = (v6142 & 16777215u);
                    uint v6145 = mad(v6143, v6144, v6139);
                    uint v6146 = (16777215u & v6145);
                    uint v6147 = mad(v6146, v6144, v6141);
                    float v6148 = float(v6146);
                    float v6149 = (asfloat(0x33800000u) * v6148);
                    bool v6150 = (v6149 < v5795);
                    if (v6150)
                    {
                        float v6153 = (v5801 * v5801);
                        float v6154 = (v6153 * 0.5f);
                        uint v6155 = (16777215u & v6147);
                        uint v6156 = (v6145 & 16777215u);
                        uint v6157 = mad(v6156, v6155, v6142);
                        float v6158 = min(asfloat(0x3b752968u), v6154);
                        float v6159 = float(v6155);
                        uint v6160 = (16777215u & v6157);
                        float v6161 = (-v6158);
                        float v6162 = mad(v5801, v5801, v6161);
                        float v6163 = (asfloat(0x33800000u) * v6159);
                        float v6164 = float(v6160);
                        float v6165 = sqrt(v6162);
                        uint2 rl_111 = T4.Load2(raw_addr(1660u, b4));
                        float v6170 = asfloat(rl_111.x);
                        float v6171 = asfloat(rl_111.y);
                        float v6172 = (-1.0f + v6165);
                        float v6173 = (v6171 * v5801);
                        float v6174 = saturate(v6173);
                        float v6175 = (1.0f - v6170);
                        float v6176 = mad(v6170, v6174, v6175);
                        float v6177 = (v6163 * v6176);
                        float v6178 = (-v6163);
                        float v6179 = mad(v6178, v6176, 1.0f);
                        float v6180 = mad(v6177, v6172, 1.0f);
                        float v6181 = (asfloat(0x33800000u) * v6164);
                        float v6182 = (1.0f / v6180);
                        float v6183 = trunc(v6181);
                        float v6184 = (-v6183);
                        float v6185 = mad(asfloat(0x33800000u), v6164, v6184);
                        float v6186 = (-v6179);
                        float v6187 = (v6186 * v6182);
                        bool v6188 = (v6186 == 0.0f);
                        float v6189 = select(v6188, 0.0f, v6187);
                        float v6190 = (v6189 + 1.0f);
                        float v6191 = saturate(v6190);
                        float v6192 = round(v6185);
                        float v6193 = (v6185 - v6192);
                        float v6194 = (v6193 * asfloat(0x40c90fdbu));
                        float v6195 = cos(v6194);
                        float v6196 = sqrt(v6191);
                        float v6197 = sin(v6194);
                        float v6198 = (v6195 * v6196);
                        float v6199 = (v6197 * v6196);
                        {
                            float _p0 = v6199;
                            float _p1 = v6198;
                            uint _p2 = 4294967295u;
                            v6201 = _p0;
                            v6202 = _p1;
                            v6203 = _p2;
                        }
                    }
                    else
                    {
                        {
                            float _p0 = 0.0f;
                            float _p1 = 0.0f;
                            uint _p2 = 0u;
                            v6201 = _p0;
                            v6202 = _p1;
                            v6203 = _p2;
                        }
                    }
                    bool v6204 = (4294967295u == v6203);
                    float v6205 = mad(v6202, v5658, v5718);
                    float v6206 = select(v6204, v6205, v5718);
                    float v6207 = mad(v6201, v5658, v5717);
                    float v6208 = select(v6204, v6207, v5717);
                    {
                        float _p0 = v6208;
                        float _p1 = v6206;
                        v6211 = _p0;
                        v6212 = _p1;
                    }
                }
                else
                {
                    {
                        float _p0 = v5717;
                        float _p1 = v5718;
                        v6211 = _p0;
                        v6212 = _p1;
                    }
                }
            }
            float v6213 = (1.0f - v291);
            float v6214 = min(v5204, v5757);
            float v6215 = mad(v5658, v6213, v291);
            {
                float _p0 = v5756;
                float _p1 = v6214;
                float _p2 = v6215;
                float _p3 = v5655;
                float _p4 = v5656;
                float _p5 = v5657;
                float _p6 = v5713;
                float _p7 = v5714;
                float _p8 = v5715;
                float _p9 = v5758;
                uint _p10 = v5716;
                float _p11 = v6211;
                float _p12 = v6212;
                v6217 = _p0;
                v6218 = _p1;
                v6219 = _p2;
                v6220 = _p3;
                v6221 = _p4;
                v6222 = _p5;
                v6223 = _p6;
                v6224 = _p7;
                v6225 = _p8;
                v6226 = _p9;
                v6227 = _p10;
                v6228 = _p11;
                v6229 = _p12;
            }
        }
        else
        {
            {
                float _p0 = v5203;
                float _p1 = v5204;
                float _p2 = v291;
                float _p3 = v5205;
                float _p4 = v5206;
                float _p5 = v5207;
                float _p6 = v1969;
                float _p7 = v1970;
                float _p8 = v1971;
                float _p9 = v5208;
                uint _p10 = v5209;
                float _p11 = v5210;
                float _p12 = v5211;
                v6217 = _p0;
                v6218 = _p1;
                v6219 = _p2;
                v6220 = _p3;
                v6221 = _p4;
                v6222 = _p5;
                v6223 = _p6;
                v6224 = _p7;
                v6225 = _p8;
                v6226 = _p9;
                v6227 = _p10;
                v6228 = _p11;
                v6229 = _p12;
            }
        }
        uint v6230 = (v1654 & 128u);
        bool v6231 = (v6230 == 0u);
        if (v6231)
        {
            v6330 = v6217;
        }
        else
        {
            uint4 rl_112 = T10.Load4(raw_addr(v1706, b10));
            float v6252 = asfloat(rl_112.x);
            uint v6253 = asuint(v6252);
            float v6254 = asfloat(rl_112.y);
            uint v6255 = asuint(v6254);
            float v6256 = asfloat(rl_112.z);
            uint v6257 = asuint(v6256);
            float v6258 = asfloat(rl_112.w);
            uint4 rl_113 = T10.Load4(raw_addr(v1706 + 16u, b10));
            float v6263 = asfloat(rl_113.x);
            float v6264 = asfloat(rl_113.y);
            float v6265 = asfloat(rl_113.z);
            float v6266 = asfloat(rl_113.w);
            uint4 rl_114 = T10.Load4(raw_addr(v1706 + 32u, b10));
            float v6270 = asfloat(rl_114.x);
            float v6271 = asfloat(rl_114.y);
            float v6272 = asfloat(rl_114.z);
            float v6273 = asfloat(rl_114.w);
            float v6274 = (v6265 * v197);
            float v6275 = (v6266 * v197);
            bool v6276 = (v6255 == 0u);
            float v6277 = (-v6274);
            float v6278 = mad(v6266, v196, v6277);
            float v6279 = mad(v6265, v196, v6275);
            float v6280 = mad(v6263, v6278, v6270);
            float v6281 = mad(v6264, v6279, v6271);
            if (v6276)
            {
                v6293 = 1.0f;
            }
            else
            {
                uint v6283 = (v6255 & 134217727u);
                uint v6284 = min(v6283, 606782u);
                Texture2D<float4> _th_6289 = ResourceDescriptorHeap[v6284]; float4 tx_6289 = _th_6289.Sample(s0, float2(v6280, v6281));
                float v6290 = tx_6289.x;
                v6293 = v6290;
            }
            bool v6294 = (v6253 == 0u);
            if (v6294)
            {
                v6306 = 1.0f;
            }
            else
            {
                uint v6296 = (v6253 & 134217727u);
                uint v6297 = min(v6296, 606782u);
                Texture2D<float4> _th_6302 = ResourceDescriptorHeap[v6297]; float4 tx_6302 = _th_6302.Sample(s2, float2(v196, v197));
                float v6303 = tx_6302.x;
                v6306 = v6303;
            }
            float v6307 = (v6306 * v6273);
            float v6308 = saturate(v6307);
            float v6309 = (v6293 * v6272);
            float v6310 = saturate(v6309);
            bool v6311 = (v6257 == 0u);
            float v6312 = (v6258 * v6308);
            float v6313 = (v6312 * v6310);
            if (v6311)
            {
                v6325 = v6217;
            }
            else
            {
                uint v6315 = (v6257 & 134217727u);
                uint v6316 = min(v6315, 606782u);
                Texture2D<float4> _th_6321 = ResourceDescriptorHeap[v6316]; float4 tx_6321 = _th_6321.Sample(s0, float2(v6280, v6281));
                float v6322 = tx_6321.x;
                v6325 = v6322;
            }
            float v6326 = (v6325 - v6217);
            float v6327 = mad(v6313, v6326, v6217);
            v6330 = v6327;
        }
        uint v6331 = (v1654 & 256u);
        bool v6332 = (v6331 == 0u);
        if (v6332)
        {
            {
                float _p0 = v6330;
                float _p1 = v6219;
                float _p2 = v6220;
                float _p3 = v6221;
                float _p4 = v6222;
                float _p5 = v6226;
                uint _p6 = v6227;
                float _p7 = v6228;
                float _p8 = v6229;
                v6624 = _p0;
                v6625 = _p1;
                v6626 = _p2;
                v6627 = _p3;
                v6628 = _p4;
                v6629 = _p5;
                v6630 = _p6;
                v6631 = _p7;
                v6632 = _p8;
            }
        }
        else
        {
            uint rl_115 = T10.Load(raw_addr(36u, b10));
            float v6351 = asfloat(rl_115);
            uint v6352 = asuint(v6351);
            uint v6353 = (v6352 >> 28u);
            bool v6354 = (v6353 == 0u);
            if (v6354)
            {
                {
                    float _p0 = v6330;
                    float _p1 = v6219;
                    float _p2 = v6220;
                    float _p3 = v6221;
                    float _p4 = v6222;
                    float _p5 = v6226;
                    uint _p6 = v6227;
                    float _p7 = v6228;
                    float _p8 = v6229;
                    v6624 = _p0;
                    v6625 = _p1;
                    v6626 = _p2;
                    v6627 = _p3;
                    v6628 = _p4;
                    v6629 = _p5;
                    v6630 = _p6;
                    v6631 = _p7;
                    v6632 = _p8;
                }
            }
            else
            {
                uint v6356 = (v6352 >> 16u) & 4095u;
                uint v6357 = (v6352 & 65535u);
                {
                    uint _p0 = 0u;
                    uint _p1 = 0u;
                    uint _p2 = v6357;
                    float _p3 = v6330;
                    float _p4 = v6219;
                    float _p5 = v6220;
                    float _p6 = v6221;
                    float _p7 = v6222;
                    float _p8 = v6226;
                    uint _p9 = v6227;
                    float _p10 = v6228;
                    float _p11 = v6229;
                    v6360 = _p0;
                    v6361 = _p1;
                    v6362 = _p2;
                    v6363 = _p3;
                    v6364 = _p4;
                    v6365 = _p5;
                    v6366 = _p6;
                    v6367 = _p7;
                    v6368 = _p8;
                    v6369 = _p9;
                    v6370 = _p10;
                    v6371 = _p11;
                }
                float v6544 = 0.0f;
                float v6545 = 0.0f;
                float v6546 = 0.0f;
                float v6587 = 0.0f;
                float v6588 = 0.0f;
                float v6604 = 0.0f;
                float v6609 = 0.0f;
                uint v6611 = 0u;
                float v6614 = 0.0f;
                while (true) // loop %6359
                {
                    uint4 rl_118 = T10.Load4(raw_addr(v6362 + 32u, b10));
                    float v6392 = asfloat(rl_118.x);
                    uint v6393 = asuint(v6392);
                    float v6398 = asfloat(rl_118.y);
                    uint v6399 = asuint(v6398);
                    float v6404 = asfloat(rl_118.z);
                    float v6409 = asfloat(rl_118.w);
                    uint4 rl_116 = T10.Load4(raw_addr(v6362, b10));
                    float v6413 = asfloat(rl_116.x);
                    uint v6414 = asuint(v6413);
                    float v6419 = asfloat(rl_116.y);
                    uint v6420 = asuint(v6419);
                    float v6425 = asfloat(rl_116.z);
                    uint v6426 = asuint(v6425);
                    float v6431 = asfloat(rl_116.w);
                    uint v6432 = asuint(v6431);
                    uint4 rl_117 = T10.Load4(raw_addr(v6362 + 16u, b10));
                    float v6437 = asfloat(rl_117.x);
                    uint v6438 = asuint(v6437);
                    float v6443 = asfloat(rl_117.y);
                    float v6448 = asfloat(rl_117.z);
                    float v6453 = asfloat(rl_117.w);
                    uint3 rl_119 = T10.Load3(raw_addr(v6362 + 48u, b10));
                    float v6458 = asfloat(rl_119.x);
                    float v6463 = asfloat(rl_119.y);
                    float v6468 = asfloat(rl_119.z);
                    uint v6469 = asuint(v6468);
                    float v6470 = (v6404 * v197);
                    float v6471 = (v6409 * v197);
                    uint v6472 = (v6438 >> 8u) & 255u;
                    float v6473 = float(v6472);
                    uint v6474 = (v6438 >> 16u) & 255u;
                    float v6475 = float(v6474);
                    uint v6476 = (v6438 & 255u);
                    float v6477 = float(v6476);
                    float v6478 = (-v6470);
                    float v6479 = mad(v6409, v196, v6478);
                    float v6480 = mad(v6404, v196, v6471);
                    uint v6481 = (v6438 >> 24u);
                    float v6482 = float(v6481);
                    float v6483 = (asfloat(0x3b808081u) * v6473);
                    float v6484 = (asfloat(0x3b808081u) * v6477);
                    float v6485 = (asfloat(0x3b808081u) * v6475);
                    float v6486 = mad(v6479, v6392, v6458);
                    float v6487 = (asfloat(0x3b808081u) * v6482);
                    float v6488 = mad(v6480, v6398, v6463);
                    uint v6489 = (v6469 & 4u);
                    bool v6490 = (v6489 == 0u);
                    if (v6490)
                    {
                        v6500 = v6487;
                    }
                    else
                    {
                        uint rl_120 = T2.Load(raw_addr(v902 + 132u, b2));
                        float v6496 = asfloat(rl_120);
                        float v6497 = (v6496 * v6487);
                        v6500 = v6497;
                    }
                    bool v6501 = (v6420 == 0u);
                    if (v6501)
                    {
                        v6513 = 1.0f;
                    }
                    else
                    {
                        uint v6503 = (v6420 & 134217727u);
                        uint v6504 = min(v6503, 606782u);
                        Texture2D<float4> _th_6509 = ResourceDescriptorHeap[v6504]; float4 tx_6509 = _th_6509.Sample(s0, float2(v6486, v6488));
                        float v6510 = tx_6509.x;
                        v6513 = v6510;
                    }
                    bool v6514 = (v6414 == 0u);
                    if (v6514)
                    {
                        v6526 = 1.0f;
                    }
                    else
                    {
                        uint v6516 = (v6414 & 134217727u);
                        uint v6517 = min(v6516, 606782u);
                        Texture2D<float4> _th_6522 = ResourceDescriptorHeap[v6517]; float4 tx_6522 = _th_6522.Sample(s2, float2(v196, v197));
                        float v6523 = tx_6522.x;
                        v6526 = v6523;
                    }
                    float v6527 = (v6526 * v6448);
                    float v6528 = saturate(v6527);
                    float v6529 = (v6485 - v6367);
                    uint v6530 = (1u & v6469);
                    float v6531 = (v6484 - v6365);
                    float v6532 = (v6483 - v6366);
                    float v6533 = (v6528 * v6500);
                    float v6534 = (v6513 * v6443);
                    float v6535 = saturate(v6534);
                    float v6536 = (-1.0f + v6364);
                    bool v6537 = (v6530 == 1u);
                    float v6538 = (v6533 * v6535);
                    float v6539 = asfloat(v925);
                    float v6540 = mad(v6539, v6536, 1.0f);
                    bool v6541 = (v6426 == 0u);
                    float v6542 = (v6538 * v6540);
                    float v6543 = (v6540 * v6533);
                    v6544 = mad(v6542, v6529, v6367);
                    v6545 = mad(v6542, v6531, v6365);
                    v6546 = mad(v6542, v6532, v6366);
                    if (v6541)
                    {
                        {
                            float _p0 = 0.5f;
                            float _p1 = 0.5f;
                            v6559 = _p0;
                            v6560 = _p1;
                        }
                    }
                    else
                    {
                        uint v6548 = (v6426 & 134217727u);
                        uint v6549 = min(v6548, 606782u);
                        Texture2D<float4> _th_6554 = ResourceDescriptorHeap[v6549]; float4 tx_6554 = _th_6554.Sample(s0, float2(v6486, v6488));
                        float v6555 = tx_6554.x;
                        float v6556 = tx_6554.y;
                        {
                            float _p0 = v6555;
                            float _p1 = v6556;
                            v6559 = _p0;
                            v6560 = _p1;
                        }
                    }
                    uint v6561 = (2147483648u & v6393);
                    uint v6562 = (1065353216u | v6561);
                    bool v6563 = (v6392 < 0.0f);
                    bool v6564 = (v6392 > 0.0f);
                    bool v6565 = or(v6563, v6564);
                    uint v6566 = (2147483648u & v6399);
                    uint v6567 = (1065353216u | v6566);
                    float v6568 = mad(v6559, 2.0f, -1.0f);
                    float v6569 = select(v6537, v6543, v6542);
                    float v6570 = (v6453 * v6569);
                    float v6571 = mad(v6560, 2.0f, -1.0f);
                    uint v6572 = select(v6565, v6562, 0u);
                    bool v6573 = (v6398 < 0.0f);
                    bool v6574 = (v6398 > 0.0f);
                    bool v6575 = or(v6573, v6574);
                    bool v6576 = (v6432 == 0u);
                    float v6577 = (v6570 * v6568);
                    float v6578 = (v6570 * v6571);
                    uint v6579 = select(v6575, v6567, 0u);
                    float v6580 = asfloat(v6572);
                    float v6581 = (v6577 * v6580);
                    float v6582 = asfloat(v6579);
                    float v6583 = (v6578 * v6582);
                    float v6584 = (-v6581);
                    float v6585 = mad(v6584, v6404, v6370);
                    float v6586 = mad(v6404, v6583, v6371);
                    v6587 = mad(v6409, v6583, v6585);
                    v6588 = mad(v6409, v6581, v6586);
                    if (v6576)
                    {
                        v6600 = v6363;
                    }
                    else
                    {
                        uint v6590 = (v6432 & 134217727u);
                        uint v6591 = min(v6590, 606782u);
                        Texture2D<float4> _th_6596 = ResourceDescriptorHeap[v6591]; float4 tx_6596 = _th_6596.Sample(s0, float2(v6486, v6488));
                        float v6597 = tx_6596.x;
                        v6600 = v6597;
                    }
                    float v6601 = (1.0f - v6542);
                    float v6602 = (v6600 - v6363);
                    uint v6603 = (v6469 >> 1u) & 1u;
                    v6604 = (v6601 * v6368);
                    float v6605 = asfloat(v6369);
                    float v6606 = (v6601 * v6605);
                    uint v6607 = asuint(v6606);
                    bool v6608 = (v6603 == 1u);
                    v6609 = mad(v6602, v6542, v6363);
                    uint v6610 = (v6361 + 1u);
                    v6611 = select(v6608, v6607, v6369);
                    float v6612 = (1.0f - v6364);
                    bool v6613 = (v6610 == v6353);
                    v6614 = mad(v6542, v6612, v6364);
                    if (v6613)
                    {
                        break;
                    }
                    else
                    {
                        uint v6616 = (v6362 + v6356);
                        uint v6617 = (v6360 + 1u);
                        bool v6618 = (v6617 < 128u);
                        if (!v6618) { discard; return o; }
                        {
                            uint _p0 = v6617;
                            uint _p1 = v6610;
                            uint _p2 = v6616;
                            float _p3 = v6609;
                            float _p4 = v6614;
                            float _p5 = v6545;
                            float _p6 = v6546;
                            float _p7 = v6544;
                            float _p8 = v6604;
                            uint _p9 = v6611;
                            float _p10 = v6587;
                            float _p11 = v6588;
                            v6360 = _p0;
                            v6361 = _p1;
                            v6362 = _p2;
                            v6363 = _p3;
                            v6364 = _p4;
                            v6365 = _p5;
                            v6366 = _p6;
                            v6367 = _p7;
                            v6368 = _p8;
                            v6369 = _p9;
                            v6370 = _p10;
                            v6371 = _p11;
                        }
                        continue;
                    }
                }
                {
                    float _p0 = v6609;
                    float _p1 = v6614;
                    float _p2 = v6545;
                    float _p3 = v6546;
                    float _p4 = v6544;
                    float _p5 = v6604;
                    uint _p6 = v6611;
                    float _p7 = v6587;
                    float _p8 = v6588;
                    v6624 = _p0;
                    v6625 = _p1;
                    v6626 = _p2;
                    v6627 = _p3;
                    v6628 = _p4;
                    v6629 = _p5;
                    v6630 = _p6;
                    v6631 = _p7;
                    v6632 = _p8;
                }
            }
        }
        float v6633 = mad(v6632, v1713, v6225);
        float v6634 = mad(v6632, v1714, v6224);
        float v6635 = mad(v6632, v1712, v6223);
        float v6636 = mad(v6631, v1716, v6633);
        float v6637 = mad(v6631, v1717, v6634);
        float v6638 = mad(v6631, v1715, v6635);
        {
            float _p0 = v6624;
            float _p1 = v6218;
            float _p2 = v6625;
            float _p3 = v6626;
            float _p4 = v6627;
            float _p5 = v6628;
            float _p6 = v6638;
            float _p7 = v6637;
            float _p8 = v6636;
            float _p9 = v6629;
            uint _p10 = v6630;
            v8865 = _p0;
            v8866 = _p1;
            v8867 = _p2;
            v8868 = _p3;
            v8869 = _p4;
            v8870 = _p5;
            v8871 = _p6;
            v8872 = _p7;
            v8873 = _p8;
            v8874 = _p9;
            v8875 = _p10;
        }
    }
    float v8876 = (v8873 * v8873);
    float v8877 = mad(v8872, v8872, v8876);
    float v8878 = mad(v8871, v8871, v8877);
    float v8879 = max(v8878, asfloat(0x00800000u));
    float v8880 = rsqrt(v8879);
    float v8881 = (v8880 * v8872);
    float v8882 = (1.0f - v1556);
    float v8883 = (v8880 * v8871);
    float v8884 = (v8880 * v8873);
    float v8885 = mad(v8868, v8882, v1539);
    float v8886 = mad(v8869, v8882, v1540);
    float v8887 = mad(v8870, v8882, v1541);
    if (v1584)
    {
        uint v8890 = (v1562 + 18u);
        uint v8891 = (v8890 & 63u);
        float v8892 = float(v8891);
        float v8893 = mad(asfloat(0x40b2d2d8u), v8892, v940);
        float v8894 = mad(asfloat(0x40b2d2d8u), v8892, v939);
        float v8895 = (asfloat(0x3bbf4590u) * v8893);
        uint v8897 = cb132[10u].x;
        uint v8898 = cb132[10u].y;
        uint v8899 = cb132[10u].z;
        float v8900 = mad(asfloat(0x3d897143u), v8894, v8895);
        float v8901 = frac(v8900);
        bool v8902 = (v8901 >= 1.0f);
        float v8903 = select(v8902, asfloat(0x3f7fffffu), v8901);
        float v8904 = (asfloat(0x4253ee82u) * v8903);
        float v8905 = frac(v8904);
        bool v8906 = (v8905 >= 1.0f);
        float v8907 = select(v8906, asfloat(0x3f7fffffu), v8905);
        float v8908 = asfloat(v8898);
        float v8909 = (v8908 * v1622);
        float v8910 = mad(v8907, 2.0f, -1.0f);
        float v8911 = asfloat(v8897);
        float v8912 = mad(v8911, v1618, v8909);
        float v8913 = (-v8910);
        float v8914 = mad(v8913, v8910, 1.0f);
        float v8915 = saturate(v8914);
        float v8916 = asfloat(v8899);
        float v8917 = mad(v8916, v1619, v8912);
        float v8918 = sqrt(v8915);
        float v8919 = (-v8917);
        float v8920 = mad(v1622, v8919, v8908);
        float v8921 = mad(v1618, v8919, v8911);
        float v8922 = mad(v1619, v8919, v8916);
        float v8923 = (v8920 * v8920);
        float v8924 = mad(v8921, v8921, v8923);
        float v8925 = mad(v8922, v8922, v8924);
        float v8926 = max(v8925, asfloat(0x00800000u));
        float v8927 = rsqrt(v8926);
        float v8928 = (v8921 * v8927);
        float v8929 = (v8922 * v8927);
        float v8930 = (v8920 * v8927);
        float v8931 = (v8928 * v1622);
        float v8932 = (v8929 * v1618);
        float v8933 = (-v8931);
        float v8934 = mad(v8930, v1618, v8933);
        float v8935 = (-v8932);
        float v8936 = mad(v8928, v1619, v8935);
        float v8937 = (v8910 * v8934);
        float v8938 = (v8910 * v8936);
        float v8939 = mad(v8918, v8929, v8937);
        float v8940 = mad(v8918, v8930, v8938);
        float v8941 = (v8930 * v1619);
        float v8942 = (-v8941);
        float v8943 = mad(v8929, v1622, v8942);
        float v8944 = (v8910 * v8943);
        float v8945 = mad(v8918, v8928, v8944);
        {
            float _p0 = v1620;
            float _p1 = v1617;
            float _p2 = v8884;
            float _p3 = v8881;
            float _p4 = v8883;
            float _p5 = v1623;
            float _p6 = v8940;
            float _p7 = v1619;
            float _p8 = v8945;
            float _p9 = v1618;
            float _p10 = v8939;
            float _p11 = v1622;
            float _p12 = v1621;
            v8947 = _p0;
            v8948 = _p1;
            v8949 = _p2;
            v8950 = _p3;
            v8951 = _p4;
            v8952 = _p5;
            v8953 = _p6;
            v8954 = _p7;
            v8955 = _p8;
            v8956 = _p9;
            v8957 = _p10;
            v8958 = _p11;
            v8959 = _p12;
        }
    }
    else
    {
        {
            float _p0 = v418;
            float _p1 = v8865;
            float _p2 = 0.0f;
            float _p3 = 0.0f;
            float _p4 = 0.0f;
            float _p5 = 0.0f;
            float _p6 = 0.0f;
            float _p7 = 1.0f;
            float _p8 = 0.0f;
            float _p9 = 0.0f;
            float _p10 = 0.0f;
            float _p11 = 0.0f;
            float _p12 = 0.0f;
            v8947 = _p0;
            v8948 = _p1;
            v8949 = _p2;
            v8950 = _p3;
            v8951 = _p4;
            v8952 = _p5;
            v8953 = _p6;
            v8954 = _p7;
            v8955 = _p8;
            v8956 = _p9;
            v8957 = _p10;
            v8958 = _p11;
            v8959 = _p12;
        }
    }
    uint rl_147 = T2.Load(raw_addr(v902 + 364u, b2));
    float v8965 = asfloat(rl_147);
    uint v8966 = asuint(v8965);
    uint v8967 = (v8966 & 32u);
    bool v8968 = (v8967 == 0u);
    float v8969 = inp.tc3.w;
    if (v8968)
    {
        {
            float _p0 = v8948;
            float _p1 = v288;
            float _p2 = v8885;
            float _p3 = v8886;
            float _p4 = v8887;
            float _p5 = v8866;
            float _p6 = v8867;
            float _p7 = 0.0f;
            float _p8 = 0.0f;
            float _p9 = 0.0f;
            float _p10 = 0.0f;
            float _p11 = 0.0f;
            v9295 = _p0;
            v9296 = _p1;
            v9297 = _p2;
            v9298 = _p3;
            v9299 = _p4;
            v9300 = _p5;
            v9301 = _p6;
            v9302 = _p7;
            v9303 = _p8;
            v9304 = _p9;
            v9305 = _p10;
            v9306 = _p11;
        }
    }
    else
    {
        float4 tx_8973 = T19.Sample(s0, float2(v380, v415));
        float v8974 = tx_8973.x;
        float v8975 = tx_8973.y;
        float v8976 = tx_8973.z;
        bool v8977 = (0.0f < v8969);
        if (v8977)
        {
            float v8981 = (asfloat(0x3f372474u) * v8886);
            float v8982 = mad(v8975, 2.0f, -1.0f);
            float v8984 = mad(v8974, 2.0f, -1.0f);
            float v8985 = (0.5f * v8969);
            float v8986 = mad(asfloat(0x3e59999au), v8885, v8981);
            float v8987 = (1.0f - v8867);
            float v8988 = saturate(v8969);
            float v8989 = mad(asfloat(0x3d93a92au), v8887, v8986);
            float v8990 = mad(v8987, v8969, v8867);
            float v8991 = (-v8988);
            float v8992 = mad(v8991, v288, v288);
            float v8993 = max(asfloat(0x358637bdu), v8989);
            uint3 rl_148 = T2.Load3(raw_addr(v902 + 20u, b2));
            float v8998 = asfloat(rl_148.x);
            float v8999 = asfloat(rl_148.y);
            float v9000 = asfloat(rl_148.z);
            float v9002 = rcp(v8993);
            uint2 rl_150 = T2.Load2(raw_addr(v902 + 276u, b2));
            float v9005 = asfloat(rl_150.x);
            float v9006 = asfloat(rl_150.y);
            uint2 rl_149 = T2.Load2(raw_addr(v902 + 244u, b2));
            float v9009 = asfloat(rl_149.x);
            float v9010 = asfloat(rl_149.y);
            float v9011 = (asfloat(0x3f372474u) * v8999);
            float v9012 = (v9005 * v8982);
            float v9013 = (v9005 * v8984);
            float v9014 = mad(asfloat(0x3e59999au), v8998, v9011);
            float v9015 = (-v9012);
            float v9016 = mad(v9015, v9012, 1.0f);
            float v9017 = mad(asfloat(0x3d93a92au), v9000, v9014);
            float v9018 = (-v9013);
            float v9019 = mad(v9018, v9013, v9016);
            float v9020 = (-v9017);
            float v9021 = mad(v8969, v9020, v8989);
            float v9022 = saturate(v8989);
            float v9023 = (v9017 * v8969);
            float v9024 = (asfloat(0x41200000u) * v9021);
            float v9025 = saturate(v9024);
            float v9026 = mad(v9022, 2.0f, 1.0f);
            float v9027 = (v9023 * v9002);
            float v9028 = saturate(v9027);
            float v9029 = (v8985 * v9025);
            float v9030 = max(asfloat(0x38d1b717u), v9019);
            float v9031 = (-1.0f + v9028);
            float v9032 = (v9009 - v8948);
            float v9033 = (v9010 - v9009);
            float v9034 = (v9029 * v9026);
            float v9035 = saturate(v9034);
            float v9036 = (v9012 * v340);
            float v9037 = sqrt(v9030);
            float v9038 = mad(v9033, v8976, v9032);
            float v9039 = mad(v9031, v9035, 1.0f);
            float v9040 = (v9012 * v348);
            float v9041 = (v9012 * v343);
            float v9042 = mad(v9013, v231, v9036);
            float v9043 = mad(v8988, v9038, v8948);
            float v9044 = (-v9039);
            float v9045 = mad(v9044, v8885, v8998);
            float v9046 = (v9039 * v8885);
            float v9047 = mad(v9013, v267, v9041);
            float v9048 = mad(v9013, v271, v9040);
            float v9049 = mad(v9044, v8886, v8999);
            float v9050 = (v9039 * v8886);
            float v9051 = mad(v9044, v8887, v9000);
            float v9052 = (v9039 * v8887);
            float v9053 = (1.0f - v8969);
            float v9054 = mad(v9045, v8969, v9046);
            float v9055 = mad(v9049, v8969, v9050);
            float v9056 = mad(v9037, v273, v9048);
            float v9057 = mad(v9051, v8969, v9052);
            float v9058 = (v8866 * v9053);
            float v9059 = (v9006 * v8969);
            float v9060 = saturate(v9059);
            float v9061 = mad(v9037, v229, v9042);
            float v9062 = mad(v9037, v269, v9047);
            {
                float _p0 = v9043;
                float _p1 = v8992;
                float _p2 = v9054;
                float _p3 = v9055;
                float _p4 = v9057;
                float _p5 = v9058;
                float _p6 = v8990;
                float _p7 = v9060;
                float _p8 = v9056;
                float _p9 = v9061;
                float _p10 = v9062;
                v9064 = _p0;
                v9065 = _p1;
                v9066 = _p2;
                v9067 = _p3;
                v9068 = _p4;
                v9069 = _p5;
                v9070 = _p6;
                v9071 = _p7;
                v9072 = _p8;
                v9073 = _p9;
                v9074 = _p10;
            }
        }
        else
        {
            {
                float _p0 = v8948;
                float _p1 = v288;
                float _p2 = v8885;
                float _p3 = v8886;
                float _p4 = v8887;
                float _p5 = v8866;
                float _p6 = v8867;
                float _p7 = 0.0f;
                float _p8 = 0.0f;
                float _p9 = 0.0f;
                float _p10 = 0.0f;
                v9064 = _p0;
                v9065 = _p1;
                v9066 = _p2;
                v9067 = _p3;
                v9068 = _p4;
                v9069 = _p5;
                v9070 = _p6;
                v9071 = _p7;
                v9072 = _p8;
                v9073 = _p9;
                v9074 = _p10;
            }
        }
        float v9076 = inp.tc8;
        float v9077 = (asfloat(0x42c80000u) * v9076);
        float v9078 = saturate(v9077);
        uint3 rl_151 = T2.Load3(raw_addr(v902 + 212u, b2));
        float v9083 = asfloat(rl_151.x);
        float v9084 = asfloat(rl_151.y);
        float v9085 = asfloat(rl_151.z);
        float v9086 = (v9084 * v9076);
        float v9087 = inp.tc7;
        float v9088 = mad(v9083, v9087, v9086);
        float v9089 = mad(v9085, v9078, v9088);
        bool v9090 = (0.0f < v9089);
        bool v9091 = (0.0f > v9089);
        bool v9092 = or(v9090, v9091);
        if (v9092)
        {
            uint rl_152 = T2.Load(raw_addr(v902 + 192u, b2));
            float v9100 = asfloat(rl_152);
            float4 tx_9103 = T18.Sample(s0, float2(v380, v415));
            float v9104 = tx_9103.x;
            float v9105 = tx_9103.y;
            float v9106 = tx_9103.z;
            float v9107 = tx_9103.w;
            uint v9108 = uint(v9100);
            bool v9109 = (v9108 == 1u);
            bool v9110 = (v9108 == 2u);
            float v9111 = select(v9109, v9105, v9104);
            bool v9112 = (v9108 == 3u);
            float v9113 = select(v9110, v9106, v9111);
            float v9114 = select(v9112, v9107, v9113);
            uint4 rl_153 = T2.Load4(raw_addr(v902 + 308u, b2));
            float v9118 = asfloat(rl_153.x);
            float v9119 = asfloat(rl_153.y);
            float v9120 = asfloat(rl_153.z);
            float v9121 = asfloat(rl_153.w);
            float v9122 = (asfloat(0xbe000000u) + v9114);
            float v9123 = (asfloat(0x3f91eb85u) * v9122);
            float v9124 = saturate(v9123);
            float v9125 = (-v9124);
            float v9126 = mad(v9125, v9083, 1.0f);
            float v9127 = mad(v9125, v9084, 1.0f);
            float v9128 = (v9085 * v9124);
            float v9129 = mad(v9125, v9085, 1.0f);
            float v9130 = (-v9126);
            float v9131 = mad(v9126, v9126, v9130);
            float v9132 = (-v9127);
            float v9133 = mad(v9127, v9127, v9132);
            float v9134 = (v9118 * v9131);
            float v9135 = (v9119 * v9133);
            float v9136 = (-v9134);
            float v9137 = mad(v9124, v9083, v9136);
            float v9138 = (-v9135);
            float v9139 = mad(v9124, v9084, v9138);
            float v9140 = (1.0f / v9120);
            float v9141 = mad(v9137, v9087, v9128);
            float v9142 = (-v9129);
            float v9143 = mad(v9129, v9129, v9142);
            float v9144 = mad(v9139, v9076, v9141);
            float v9145 = (-v9118);
            float v9146 = mad(v9145, v9143, v9144);
            float v9147 = saturate(v9146);
            float v9148 = (v9140 * v9147);
            bool v9149 = (v9147 == 0.0f);
            float v9150 = select(v9149, 0.0f, v9148);
            float v9151 = saturate(v9150);
            bool v9152 = (v9121 < v9151);
            float v9153 = select(v9152, v9151, 0.0f);
            v9155 = v9153;
        }
        else
        {
            v9155 = 0.0f;
        }
        bool v9156 = (0.0f < v9155);
        bool v9157 = (0.0f > v9155);
        bool v9158 = or(v9156, v9157);
        if (v9158)
        {
            float v9162 = (asfloat(0x3f372474u) * v9067);
            float v9163 = mad(v8975, 2.0f, -1.0f);
            float v9166 = (0.5f * v9155);
            float v9167 = mad(asfloat(0x3e59999au), v9066, v9162);
            float v9168 = mad(v8974, 2.0f, -1.0f);
            float v9169 = (1.0f - v9070);
            float v9170 = mad(asfloat(0x3d93a92au), v9068, v9167);
            float v9171 = mad(v9155, v9169, v9070);
            float v9172 = max(asfloat(0x358637bdu), v9170);
            uint3 rl_155 = T2.Load3(raw_addr(v902 + 180u, b2));
            float v9177 = asfloat(rl_155.x);
            float v9178 = asfloat(rl_155.y);
            float v9179 = asfloat(rl_155.z);
            float v9181 = rcp(v9172);
            uint2 rl_157 = T2.Load2(raw_addr(v902 + 276u, b2));
            float v9184 = asfloat(rl_157.x);
            float v9185 = asfloat(rl_157.y);
            uint3 rl_156 = T2.Load3(raw_addr(v902 + 244u, b2));
            float v9188 = asfloat(rl_156.x);
            float v9189 = asfloat(rl_156.y);
            float v9190 = asfloat(rl_156.z);
            uint rl_154 = T2.Load(raw_addr(v902 + 112u, b2));
            float v9193 = asfloat(rl_154);
            float v9194 = (asfloat(0x3f372474u) * v9178);
            float v9195 = (v9184 * v9163);
            float v9196 = (v9184 * v9168);
            float v9197 = mad(asfloat(0x3e59999au), v9177, v9194);
            float v9198 = (-v9195);
            float v9199 = mad(v9198, v9195, 1.0f);
            float v9200 = (v9195 * v348);
            float v9201 = mad(asfloat(0x3d93a92au), v9179, v9197);
            float v9202 = (-v9196);
            float v9203 = mad(v9202, v9196, v9199);
            float v9204 = mad(v9196, v271, v9200);
            float v9205 = (-v9201);
            float v9206 = mad(v9155, v9205, v9170);
            float v9207 = saturate(v9170);
            float v9208 = (v9201 * v9155);
            float v9209 = (asfloat(0x41200000u) * v9206);
            float v9210 = saturate(v9209);
            float v9211 = mad(v9207, 2.0f, 1.0f);
            float v9212 = (v9208 * v9181);
            float v9213 = saturate(v9212);
            float v9214 = (v9166 * v9210);
            float v9215 = (1.0f - v9193);
            float v9216 = (-1.0f + v9213);
            float v9217 = (v9188 - v9064);
            float v9218 = (v9214 * v9211);
            float v9219 = saturate(v9218);
            float v9220 = max(asfloat(0x38d1b717u), v9203);
            float v9221 = (v9189 - v9188);
            float v9222 = mad(v9216, v9219, 1.0f);
            float v9223 = (v9195 * v340);
            float v9224 = (v9195 * v343);
            float v9225 = sqrt(v9220);
            float v9226 = mad(v9221, v8976, v9217);
            float v9227 = (v9222 * v9068);
            float v9228 = (v9222 * v9067);
            float v9229 = (v9222 * v9066);
            float v9230 = mad(v9196, v267, v9224);
            float v9231 = (v9190 * v9155);
            float v9232 = saturate(v9231);
            float v9233 = mad(v9196, v231, v9223);
            float v9234 = (v9185 * v9155);
            float v9235 = saturate(v9234);
            float v9236 = (-v9222);
            float v9237 = mad(v9236, v9068, v9179);
            float v9238 = mad(v9236, v9067, v9178);
            float v9239 = mad(v9236, v9066, v9177);
            float v9240 = (-v9215);
            float v9241 = mad(v9240, v9155, 1.0f);
            float v9242 = mad(v9232, v9226, v9064);
            float v9243 = (v9235 + v9071);
            float v9244 = (-v9232);
            float v9245 = mad(v9244, v9065, v9065);
            float v9246 = mad(v9225, v273, v9204);
            float v9247 = (v9241 * v9069);
            float v9248 = mad(v9225, v229, v9233);
            float v9249 = mad(v9225, v269, v9230);
            float v9250 = mad(v9237, v9155, v9227);
            float v9251 = mad(v9238, v9155, v9228);
            float v9252 = mad(v9239, v9155, v9229);
            bool v9253 = (0.0f < v9071);
            bool v9254 = (0.0f > v9071);
            bool v9255 = or(v9253, v9254);
            if (v9255)
            {
                float v9258 = (1.0f / v9243);
                float v9259 = (v9248 - v9073);
                float v9260 = (v9249 - v9074);
                float v9261 = (v9235 * v9258);
                bool v9262 = (v9235 == 0.0f);
                float v9263 = select(v9262, 0.0f, v9261);
                float v9264 = mad(v9263, v9259, v9073);
                float v9265 = (v9246 - v9072);
                float v9266 = mad(v9263, v9260, v9074);
                float v9267 = (v9264 * v9264);
                float v9268 = mad(v9263, v9265, v9072);
                float v9269 = mad(v9266, v9266, v9267);
                float v9270 = mad(v9268, v9268, v9269);
                float v9271 = max(v9270, asfloat(0x00800000u));
                float v9272 = rsqrt(v9271);
                float v9273 = (v9266 * v9272);
                float v9274 = (v9264 * v9272);
                float v9275 = (v9268 * v9272);
                {
                    float _p0 = v9273;
                    float _p1 = v9275;
                    float _p2 = v9274;
                    v9277 = _p0;
                    v9278 = _p1;
                    v9279 = _p2;
                }
            }
            else
            {
                {
                    float _p0 = v9249;
                    float _p1 = v9246;
                    float _p2 = v9248;
                    v9277 = _p0;
                    v9278 = _p1;
                    v9279 = _p2;
                }
            }
            float v9280 = saturate(v9243);
            {
                float _p0 = v9242;
                float _p1 = v9245;
                float _p2 = v9252;
                float _p3 = v9251;
                float _p4 = v9250;
                float _p5 = v9247;
                float _p6 = v9171;
                float _p7 = v9280;
                float _p8 = v9278;
                float _p9 = v9279;
                float _p10 = v9277;
                v9282 = _p0;
                v9283 = _p1;
                v9284 = _p2;
                v9285 = _p3;
                v9286 = _p4;
                v9287 = _p5;
                v9288 = _p6;
                v9289 = _p7;
                v9290 = _p8;
                v9291 = _p9;
                v9292 = _p10;
            }
        }
        else
        {
            {
                float _p0 = v9064;
                float _p1 = v9065;
                float _p2 = v9066;
                float _p3 = v9067;
                float _p4 = v9068;
                float _p5 = v9069;
                float _p6 = v9070;
                float _p7 = v9071;
                float _p8 = v9072;
                float _p9 = v9073;
                float _p10 = v9074;
                v9282 = _p0;
                v9283 = _p1;
                v9284 = _p2;
                v9285 = _p3;
                v9286 = _p4;
                v9287 = _p5;
                v9288 = _p6;
                v9289 = _p7;
                v9290 = _p8;
                v9291 = _p9;
                v9292 = _p10;
            }
        }
        {
            float _p0 = v9282;
            float _p1 = v9283;
            float _p2 = v9284;
            float _p3 = v9285;
            float _p4 = v9286;
            float _p5 = v9287;
            float _p6 = v9288;
            float _p7 = v9289;
            float _p8 = v9290;
            float _p9 = v9291;
            float _p10 = v9292;
            float _p11 = v9155;
            v9295 = _p0;
            v9296 = _p1;
            v9297 = _p2;
            v9298 = _p3;
            v9299 = _p4;
            v9300 = _p5;
            v9301 = _p6;
            v9302 = _p7;
            v9303 = _p8;
            v9304 = _p9;
            v9305 = _p10;
            v9306 = _p11;
        }
    }
    float v9307 = (v9304 - v8884);
    float v9308 = (16.0f * v409);
    float v9309 = max(v8969, v9306);
    float v9310 = mad(v9302, v9307, v8884);
    float v9311 = (v9305 - v8881);
    float v9312 = (v9310 * v9310);
    float v9313 = mad(v9302, v9311, v8881);
    float v9314 = (v9303 - v8883);
    float v9315 = (16.0f * v426);
    float v9316 = mad(v9313, v9313, v9312);
    float v9317 = mad(v9302, v9314, v8883);
    uint v9319 = cb128[11u].y;
    uint v9321 = cb128[10u].x;
    uint v9322 = cb128[10u].y;
    uint v9323 = cb128[10u].z;
    uint v9324 = cb128[10u].w;
    float v9325 = mad(v9317, v9317, v9316);
    float v9326 = max(v9325, asfloat(0x00800000u));
    float v9327 = rsqrt(v9326);
    float v9328 = (v9327 * v9317);
    uint v9329 = asuint(v9328);
    float v9330 = (v9327 * v9310);
    uint v9331 = asuint(v9330);
    float v9332 = asfloat(v9319);
    bool v9333 = (v9332 >= 0.0f);
    float v9334 = (v9327 * v9313);
    uint v9335 = asuint(v9334);
    bool v9336 = (v9332 < 0.0f);
    if (v9333)
    {
        v9368 = v9319;
    }
    else
    {
        float v9338 = (0.5f + v9315);
        uint v9339 = uint(v9338);
        uint v9341 = cb129[1u].x;
        uint v9342 = cb129[1u].y;
        uint v9343 = (v9341 & v330);
        uint v9344 = (v9343 & v9342);
        bool v9345 = (v9344 != 4294967295u);
        if (v9345)
        {
            {
                uint _p0 = v9341;
                uint _p1 = v9342;
                uint _p2 = v330;
                v9353 = _p0;
                v9354 = _p1;
                v9355 = _p2;
            }
        }
        else
        {
            uint v9348 = cb128[12u].x;
            uint v9349 = cb128[12u].y;
            uint v9350 = cb128[12u].z;
            {
                uint _p0 = v9349;
                uint _p1 = v9350;
                uint _p2 = v9348;
                v9353 = _p0;
                v9354 = _p1;
                v9355 = _p2;
            }
        }
        uint v9356 = (v9339 << 1u);
        uint v9357 = (v9353 >> (v9356 & 31u)) & 3u;
        uint v9358 = (v9354 >> (v9356 & 31u)) & 3u;
        uint v9359 = (v9355 >> (v9356 & 31u)) & 3u;
        uint v9360 = (v9357 << 2u);
        uint v9361 = (v9358 << 4u);
        uint v9362 = (v9360 | v9359);
        uint v9363 = (v9362 | v9361);
        float v9364 = float(v9363);
        uint v9365 = asuint(v9364);
        v9368 = v9365;
    }
    float v9369 = asfloat(v9368);
    float v9370 = trunc(v9369);
    float v9371 = asfloat(v9323);
    float v9372 = (v9371 * v202);
    float v9373 = asfloat(v9324);
    float v9374 = (v9373 * v203);
    float v9375 = round(v9370);
    uint v9376 = (v55 & 134217727u);
    uint v9377 = min(v9376, 606782u);
    Texture2DArray<float4> _th_9380 = ResourceDescriptorHeap[v9377]; float4 tx_9380 = _th_9380.Sample(smp75, float3(v9372, v9374, v9375));
    float v9381 = tx_9380.x;
    float v9382 = tx_9380.y;
    uint v9383 = (v60 & 134217727u);
    uint v9384 = min(v9383, 606782u);
    Texture2DArray<float4> _th_9387 = ResourceDescriptorHeap[v9384]; float4 tx_9387 = _th_9387.Sample(smp75, float3(v9372, v9374, v9375));
    float v9388 = tx_9387.x;
    float v9389 = (v9381 + v9381);
    float v9390 = (v9382 + v9382);
    float v9391 = mad(v9381, 2.0f, -1.0f);
    float v9392 = mad(v9382, 2.0f, -1.0f);
    if (v9336)
    {
        float v9395 = (0.5f + v9315);
        uint v9396 = uint(v9395);
        uint v9398 = cb129[1u].x;
        uint v9399 = cb129[1u].y;
        uint v9400 = (v9398 & v330);
        uint v9401 = (v9400 & v9399);
        bool v9402 = (v9401 != 4294967295u);
        if (v9402)
        {
            {
                uint _p0 = v9398;
                uint _p1 = v9399;
                uint _p2 = v330;
                v9410 = _p0;
                v9411 = _p1;
                v9412 = _p2;
            }
        }
        else
        {
            uint v9405 = cb128[12u].x;
            uint v9406 = cb128[12u].y;
            uint v9407 = cb128[12u].z;
            {
                uint _p0 = v9406;
                uint _p1 = v9407;
                uint _p2 = v9405;
                v9410 = _p0;
                v9411 = _p1;
                v9412 = _p2;
            }
        }
        uint v9413 = (v9396 << 1u);
        uint v9414 = (v9410 >> (v9413 & 31u)) & 3u;
        uint v9415 = (v9411 >> (v9413 & 31u)) & 3u;
        uint v9416 = (v9412 >> (v9413 & 31u)) & 3u;
        uint v9417 = (v9414 << 2u);
        uint v9418 = (v9415 << 4u);
        uint v9419 = (v9417 | v9416);
        uint v9420 = (v9419 | v9418);
        float v9421 = float(v9420);
        uint v9422 = asuint(v9421);
        v9424 = v9422;
    }
    else
    {
        v9424 = v9319;
    }
    float v9425 = asfloat(v9424);
    uint v9426 = uint(v9425);
    uint v9427 = (v9426 << 2u);
    uint rl_158 = T4.Load(raw_addr(v9427 + 12u, b4));
    float v9435 = asfloat(rl_158);
    bool v9436 = (v9308 < v9315);
    bool v9437 = (v9308 > v9315);
    bool v9438 = or(v9436, v9437);
    if (v9438)
    {
        if (v9336)
        {
            float v9443 = (0.5f + v9308);
            uint v9444 = uint(v9443);
            uint v9446 = cb129[1u].x;
            uint v9447 = cb129[1u].y;
            uint v9448 = (v9446 & v330);
            uint v9449 = (v9448 & v9447);
            bool v9450 = (v9449 != 4294967295u);
            if (v9450)
            {
                {
                    uint _p0 = v9446;
                    uint _p1 = v9447;
                    uint _p2 = v330;
                    v9458 = _p0;
                    v9459 = _p1;
                    v9460 = _p2;
                }
            }
            else
            {
                uint v9453 = cb128[12u].x;
                uint v9454 = cb128[12u].y;
                uint v9455 = cb128[12u].z;
                {
                    uint _p0 = v9454;
                    uint _p1 = v9455;
                    uint _p2 = v9453;
                    v9458 = _p0;
                    v9459 = _p1;
                    v9460 = _p2;
                }
            }
            uint v9461 = (v9444 << 1u);
            uint v9462 = (v9458 >> (v9461 & 31u)) & 3u;
            uint v9463 = (v9459 >> (v9461 & 31u)) & 3u;
            uint v9464 = (v9460 >> (v9461 & 31u)) & 3u;
            uint v9465 = (v9462 << 2u);
            uint v9466 = (v9463 << 4u);
            uint v9467 = (v9465 | v9464);
            uint v9468 = (v9467 | v9466);
            float v9469 = float(v9468);
            uint v9470 = asuint(v9469);
            v9472 = v9470;
        }
        else
        {
            v9472 = v9319;
        }
        float v9473 = asfloat(v9472);
        uint v9474 = uint(v9473);
        uint v9475 = (v9474 << 2u);
        uint rl_159 = T4.Load(raw_addr(v9475 + 12u, b4));
        float v9483 = asfloat(rl_159);
        float v9484 = (v9483 + v9435);
        float v9485 = (v9484 * 0.5f);
        if (v9336)
        {
            float v9488 = (0.5f + v9308);
            uint v9489 = uint(v9488);
            uint v9491 = cb129[1u].x;
            uint v9492 = cb129[1u].y;
            uint v9493 = (v9491 & v330);
            uint v9494 = (v9493 & v9492);
            bool v9495 = (v9494 != 4294967295u);
            if (v9495)
            {
                {
                    uint _p0 = v9492;
                    uint _p1 = v9491;
                    uint _p2 = v330;
                    v9503 = _p0;
                    v9504 = _p1;
                    v9505 = _p2;
                }
            }
            else
            {
                uint v9498 = cb128[12u].x;
                uint v9499 = cb128[12u].y;
                uint v9500 = cb128[12u].z;
                {
                    uint _p0 = v9500;
                    uint _p1 = v9499;
                    uint _p2 = v9498;
                    v9503 = _p0;
                    v9504 = _p1;
                    v9505 = _p2;
                }
            }
            uint v9506 = (v9489 << 1u);
            uint v9507 = (v9504 >> (v9506 & 31u)) & 3u;
            uint v9508 = (v9503 >> (v9506 & 31u)) & 3u;
            uint v9509 = (v9505 >> (v9506 & 31u)) & 3u;
            uint v9510 = (v9507 << 2u);
            uint v9511 = (v9508 << 4u);
            uint v9512 = (v9510 | v9509);
            uint v9513 = (v9512 | v9511);
            float v9514 = float(v9513);
            uint v9515 = asuint(v9514);
            v9517 = v9515;
        }
        else
        {
            v9517 = v9319;
        }
        float v9518 = asfloat(v9517);
        float v9519 = trunc(v9518);
        float v9520 = (-2.0f + v9390);
        float v9521 = round(v9519);
        uint v9522 = (v55 & 134217727u);
        uint v9523 = min(v9522, 606782u);
        Texture2DArray<float4> _th_9526 = ResourceDescriptorHeap[v9523]; float4 tx_9526 = _th_9526.Sample(smp75, float3(v9372, v9374, v9521));
        float v9527 = tx_9526.x;
        float v9528 = tx_9526.y;
        uint v9529 = (v60 & 134217727u);
        uint v9530 = min(v9529, 606782u);
        Texture2DArray<float4> _th_9533 = ResourceDescriptorHeap[v9530]; float4 tx_9533 = _th_9533.Sample(smp75, float3(v9372, v9374, v9521));
        float v9534 = tx_9533.x;
        float v9535 = (-2.0f + v9389);
        float v9536 = mad(v9527, 2.0f, v9535);
        float v9537 = (v9536 * 0.5f);
        float v9538 = mad(v9528, 2.0f, v9520);
        float v9539 = (v9538 * 0.5f);
        float v9540 = (v9534 + v9388);
        float v9541 = (v9540 * 0.5f);
        {
            float _p0 = v9541;
            float _p1 = v9537;
            float _p2 = v9539;
            float _p3 = v9485;
            v9543 = _p0;
            v9544 = _p1;
            v9545 = _p2;
            v9546 = _p3;
        }
    }
    else
    {
        {
            float _p0 = v9388;
            float _p1 = v9391;
            float _p2 = v9392;
            float _p3 = v9435;
            v9543 = _p0;
            v9544 = _p1;
            v9545 = _p2;
            v9546 = _p3;
        }
    }
    float v9548 = asfloat(v9323);
    float v9549 = (v9548 * v196);
    float v9550 = asfloat(v9324);
    float v9551 = (v9550 * v197);
    float v9552 = asfloat(v323);
    float v9553 = (v9552 + 1.0f);
    uint v9555 = cb130[0u].x;
    uint v9556 = cb130[0u].y;
    uint v9557 = cb130[0u].z;
    uint v9558 = cb130[0u].w;
    uint4 rl_160 = T4.Load4(raw_addr(1460u, b4));
    float v9563 = asfloat(rl_160.x);
    float v9564 = asfloat(rl_160.y);
    float v9565 = asfloat(rl_160.z);
    float v9566 = asfloat(rl_160.w);
    uint v9568 = cb131[0u].w;
    uint2 rl_161 = T4.Load2(raw_addr(1476u, b4));
    float v9571 = asfloat(rl_161.x);
    float v9572 = asfloat(rl_161.y);
    uint v9574 = cb130[7u].x;
    uint v9575 = cb130[7u].y;
    float v9576 = asfloat(v9556);
    float v9577 = (v9576 * v202);
    float v9578 = (v9563 * v9549);
    float v9579 = (v9563 * v9551);
    float v9580 = (v9576 * v203);
    float v9581 = asfloat(v926);
    float v9582 = asfloat(v9574);
    float v9583 = mad(v9543, v9581, v9582);
    float v9584 = saturate(v9583);
    float4 tx_9587 = T20.Sample(s0, float2(v9578, v9579));
    float v9588 = tx_9587.x;
    float v9589 = (v9548 * v9577);
    float v9590 = (v9550 * v9580);
    float v9591 = log2(v9584);
    uint rl_162 = T7.Load(raw_addr(v1655 + 56u, b7));
    float v9598 = asfloat(rl_162);
    float v9599 = asfloat(v9558);
    float4 tx_9600 = T17.SampleBias(s0, float2(v9589, v9590), v9599);
    float v9601 = tx_9600.x;
    float v9602 = inp.tc4.y;
    float v9603 = (v9602 * v9602);
    float v9604 = inp.tc4.x;
    float v9605 = mad(v9604, v9604, v9603);
    float v9606 = inp.tc4.z;
    float v9607 = mad(v9606, v9606, v9605);
    float v9608 = max(v9607, asfloat(0x00800000u));
    float v9609 = rsqrt(v9608);
    float v9610 = (v9602 * v9609);
    float v9611 = (v9604 * v9609);
    float v9612 = (v9606 * v9609);
    float v9613 = asfloat(v9321);
    float v9614 = (v9613 * v9296);
    float v9615 = (v9330 * v9610);
    float v9616 = (-v9611);
    float v9617 = (-v9615);
    float v9618 = mad(v9334, v9616, v9617);
    float v9619 = mad(v9543, 2.0f, -1.0f);
    float v9620 = asfloat(v9555);
    float v9621 = (v9620 * v9620);
    float v9622 = (-v9328);
    float v9623 = mad(v9622, v9612, v9618);
    float v9624 = asfloat(v9575);
    float v9625 = (v9624 * v9591);
    bool v9626 = (v9624 == 0.0f);
    float v9627 = select(v9626, 0.0f, v9625);
    float v9628 = (v9619 * v9546);
    float v9629 = (1.0f - v9623);
    float v9630 = saturate(v9629);
    float v9631 = exp2(v9627);
    float v9632 = mad(v9628, v9614, v9295);
    float v9633 = saturate(v9632);
    float v9634 = (v9630 * v9630);
    float v9635 = (v9634 * v9634);
    float v9636 = (-1.0f + v9631);
    float v9637 = (v9635 * v9635);
    float v9638 = mad(v9636, v9614, 1.0f);
    float v9639 = asfloat(v324);
    float v9640 = mad(v9639, asfloat(0x3d23d70au), asfloat(0x3d23d70au));
    float v9641 = saturate(v9640);
    float v9642 = (v9637 * v9634);
    float v9643 = (v9638 * v9301);
    float v9644 = log2(v9588);
    float v9645 = (v9621 * v9601);
    float v9646 = (v9564 * v9644);
    bool v9647 = (v9564 == 0.0f);
    float v9648 = select(v9647, 0.0f, v9646);
    float v9649 = asfloat(v9557);
    float v9650 = (v9649 * v9645);
    float v9651 = exp2(v9648);
    float v9652 = mad(v9598, v9633, v9650);
    float v9653 = asfloat(v8875);
    float v9654 = (v9653 * v1718);
    float v9655 = (-v9633);
    float v9656 = mad(v9553, v9633, v9655);
    float v9657 = inp.tc0.w;
    float v9658 = mad(v9657, v9571, v9572);
    float v9659 = saturate(v9658);
    float v9660 = min(v9652, v9633);
    float v9661 = mad(v9565, v9651, v9566);
    float v9662 = asfloat(v9568);
    float v9663 = (v9662 * v9659);
    float v9664 = (v9660 - v9633);
    float v9665 = mad(v9642, v9656, v9633);
    float v9666 = (v9643 * v9641);
    float v9667 = (v9661 * v407);
    float v9668 = mad(v9664, v9654, v9633);
    bool v9669 = (0.0f < v9663);
    bool v9670 = (0.0f > v9663);
    bool v9671 = or(v9669, v9670);
    if (v9671)
    {
        uint v9675 = cb131[0u].x;
        uint v9676 = cb131[0u].z;
        uint v9678 = cb131[2u].x;
        uint v9679 = cb131[2u].y;
        uint v9680 = cb131[2u].z;
        uint v9681 = cb131[2u].w;
        bool v9682 = (v9676 == 0u);
        if (v9682)
        {
            v9716 = 1.0f;
        }
        else
        {
            uint v9685 = cb131[1u].x;
            uint v9686 = cb131[1u].y;
            uint v9687 = cb131[1u].z;
            uint v9688 = cb131[1u].w;
            float v9689 = asfloat(v9688);
            float v9690 = (v9689 * v197);
            float v9691 = asfloat(v9687);
            float v9692 = (v9691 * v197);
            float v9693 = mad(v9691, v196, v9690);
            float v9694 = (-v9692);
            float v9695 = mad(v9689, v196, v9694);
            float v9696 = asfloat(v9686);
            float v9697 = asfloat(v9679);
            float v9698 = mad(v9696, v9693, v9697);
            float v9699 = asfloat(v9685);
            float v9700 = asfloat(v9678);
            float v9701 = mad(v9699, v9695, v9700);
            float v9702 = asfloat(v9324);
            float v9703 = (v9698 * v9702);
            float v9704 = asfloat(v9323);
            float v9705 = (v9701 * v9704);
            uint v9706 = (v9676 & 134217727u);
            uint v9707 = min(v9706, 606782u);
            Texture2D<float4> _th_9712 = ResourceDescriptorHeap[v9707]; float4 tx_9712 = _th_9712.Sample(s0, float2(v9705, v9703));
            float v9713 = tx_9712.x;
            v9716 = v9713;
        }
        bool v9717 = (v9675 == 0u);
        if (v9717)
        {
            v9729 = 1.0f;
        }
        else
        {
            uint v9719 = (v9675 & 134217727u);
            uint v9720 = min(v9719, 606782u);
            Texture2D<float4> _th_9725 = ResourceDescriptorHeap[v9720]; float4 tx_9725 = _th_9725.Sample(s2, float2(v196, v197));
            float v9726 = tx_9725.x;
            v9729 = v9726;
        }
        float v9730 = asfloat(v9681);
        float v9731 = (v9729 * v9730);
        float v9732 = saturate(v9731);
        float v9733 = (v9732 * v9663);
        float v9734 = asfloat(v9680);
        float v9735 = (v9716 * v9734);
        float v9736 = saturate(v9735);
        float v9737 = (v9733 * v9736);
        float v9738 = max(v9667, v9737);
        v9740 = v9738;
    }
    else
    {
        v9740 = v9667;
    }
    float v9742 = min(asfloat(0x3f4ccccdu), v9740);
    float v9743 = asfloat(v8875);
    float v9744 = (v9296 * v9743);
    float v9745 = (1.0f - v9742);
    float v9746 = (v9744 * v9745);
    uint rl_163 = T2.Load(raw_addr(v902 + 116u, b2));
    float v9751 = asfloat(rl_163);
    bool v9752 = (v9751 == 0.0f);
    if (v9752)
    {
        {
            float _p0 = v9299;
            float _p1 = v9298;
            float _p2 = v9297;
            uint _p3 = v9335;
            uint _p4 = v9331;
            uint _p5 = v9329;
            v9807 = _p0;
            v9808 = _p1;
            v9809 = _p2;
            v9810 = _p3;
            v9811 = _p4;
            v9812 = _p5;
        }
    }
    else
    {
        float v9755 = (1.0f - v9302);
        float v9756 = asfloat(v9322);
        float v9757 = (asfloat(0xbfc00000u) + v9756);
        float v9758 = (v9746 * v9755);
        uint rl_164 = T2.Load(raw_addr(v902 + 48u, b2));
        float v9763 = asfloat(rl_164);
        uint v9764 = (v70 & 134217727u);
        uint v9765 = min(v9764, 606782u);
        Texture2D<float4> _th_9768 = ResourceDescriptorHeap[v9765]; float4 tx_9768 = _th_9768.Sample(smp75, float2(v202, v203));
        float v9769 = tx_9768.x;
        float v9770 = tx_9768.y;
        float v9771 = mad(v9757, v9763, asfloat(0x3fc00000u));
        float v9772 = (v9758 * v9771);
        float v9773 = (v9751 * v9772);
        float v9774 = mad(v9770, 2.0f, -1.0f);
        float v9775 = mad(v9769, 2.0f, -1.0f);
        float v9776 = mad(v9773, v9545, v9774);
        float v9777 = mad(v9773, v9544, v9775);
        float v9778 = mad(v9776, v423, v9330);
        float v9779 = mad(v9776, v424, v9334);
        float v9780 = mad(v9776, v422, v9328);
        float v9781 = mad(v9777, v356, v9778);
        float v9782 = mad(v9777, v357, v9779);
        float v9783 = mad(v9777, v358, v9780);
        float v9784 = (v9746 * v9619);
        float v9785 = (v9781 * v9781);
        float v9786 = asfloat(v9321);
        float v9787 = (v9786 * v9784);
        float v9788 = mad(v9782, v9782, v9785);
        float v9789 = mad(v9787, v9751, 1.0f);
        float v9790 = mad(v9783, v9783, v9788);
        float v9791 = (v9789 * v9299);
        float v9792 = saturate(v9791);
        float v9793 = max(v9790, asfloat(0x00800000u));
        float v9794 = rsqrt(v9793);
        float v9795 = (v9789 * v9298);
        float v9796 = saturate(v9795);
        float v9797 = (v9789 * v9297);
        float v9798 = saturate(v9797);
        float v9799 = (v9783 * v9794);
        uint v9800 = asuint(v9799);
        float v9801 = (v9781 * v9794);
        uint v9802 = asuint(v9801);
        float v9803 = (v9782 * v9794);
        uint v9804 = asuint(v9803);
        {
            float _p0 = v9792;
            float _p1 = v9796;
            float _p2 = v9798;
            uint _p3 = v9804;
            uint _p4 = v9802;
            uint _p5 = v9800;
            v9807 = _p0;
            v9808 = _p1;
            v9809 = _p2;
            v9810 = _p3;
            v9811 = _p4;
            v9812 = _p5;
        }
    }
    float v9815 = (1.0f - v9309);
    float v9816 = (v9815 * v9654);
    float4 tx_9819 = T16.Sample(s0, float2(v9589, v9590));
    float v9820 = tx_9819.x;
    float v9821 = tx_9819.y;
    uint rl_166 = T2.Load(raw_addr(v902 + 372u, b2));
    float v9826 = asfloat(rl_166);
    uint v9827 = asuint(v9826);
    uint rl_167 = T9.Load(raw_addr(504u, b9));
    float v9832 = asfloat(rl_167);
    uint v9833 = asuint(v9832);
    uint v9835 = cb128[5u].w;
    uint rl_165 = T2.Load(raw_addr(v902 + 32u, b2));
    float v9838 = asfloat(rl_165);
    bool v9839 = (v9827 != 0u);
    uint v9840 = (v9833 >> 16u);
    float v9841 = f16tof32(v9840);
    float v9842 = (-v9841);
    float v9843 = (asfloat(0x3f010101u) + v9842);
    float v9844 = asfloat(v9835);
    bool v9845 = (v9844 <= 0.0f);
    float v9846 = (v9838 * v9808);
    float v9847 = (v9838 * v9809);
    float v9848 = (v9838 * v9807);
    float v9849 = (v9843 * v9740);
    float v9850 = mad(v9821, 2.0f, -1.0f);
    float v9851 = mad(v9820, 2.0f, -1.0f);
    float v9852 = (v9850 * v9816);
    float v9853 = (v9851 * v9816);
    float v9854 = (v9852 * v423);
    float v9855 = (v9852 * v424);
    float v9856 = (v9852 * v422);
    float v9857 = mad(v9853, v356, v9854);
    float v9858 = mad(v9853, v357, v9855);
    float v9859 = mad(v9853, v358, v9856);
    float v9860 = asfloat(v9555);
    float v9861 = asfloat(v9811);
    float v9862 = mad(v9860, v9857, v9861);
    float v9863 = asfloat(v9810);
    float v9864 = mad(v9860, v9858, v9863);
    float v9865 = asfloat(v9812);
    float v9866 = mad(v9860, v9859, v9865);
    float v9867 = (v9862 * v9862);
    float v9868 = mad(v9864, v9864, v9867);
    float v9869 = mad(v9866, v9866, v9868);
    float v9870 = max(v9869, asfloat(0x00800000u));
    float v9871 = rsqrt(v9870);
    float v9872 = (v9864 * v9871);
    uint v9873 = asuint(v9872);
    float v9874 = (v9862 * v9871);
    uint v9875 = asuint(v9874);
    float v9876 = (v9866 * v9871);
    uint v9877 = asuint(v9876);
    if (v9845)
    {
        {
            float _p0 = v9668;
            float _p1 = v9665;
            v9963 = _p0;
            v9964 = _p1;
        }
    }
    else
    {
        uint v9879 = QuadReadLaneAt(v9875, 0u);
        uint v9880 = QuadReadLaneAt(v9875, 1u);
        uint v9881 = QuadReadLaneAt(v9873, 0u);
        uint v9882 = QuadReadLaneAt(v9873, 1u);
        uint v9883 = QuadReadLaneAt(v9873, 2u);
        uint v9884 = QuadReadLaneAt(v9875, 2u);
        uint v9885 = QuadReadLaneAt(v9811, 0u);
        uint v9886 = QuadReadLaneAt(v9811, 1u);
        uint v9887 = QuadReadLaneAt(v9811, 2u);
        uint v9888 = QuadReadLaneAt(v9877, 0u);
        uint v9889 = QuadReadLaneAt(v9877, 1u);
        uint v9890 = QuadReadLaneAt(v9877, 2u);
        uint v9891 = QuadReadLaneAt(v9810, 0u);
        uint v9892 = QuadReadLaneAt(v9810, 1u);
        uint v9893 = QuadReadLaneAt(v9810, 2u);
        uint v9894 = QuadReadLaneAt(v9812, 0u);
        uint v9895 = QuadReadLaneAt(v9812, 1u);
        uint v9896 = QuadReadLaneAt(v9812, 2u);
        float v9897 = asfloat(v9880);
        float v9898 = asfloat(v9879);
        float v9899 = (v9897 - v9898);
        float v9900 = asfloat(v9882);
        float v9901 = asfloat(v9881);
        float v9902 = (v9900 - v9901);
        float v9903 = asfloat(v9883);
        float v9904 = (v9903 - v9901);
        float v9905 = asfloat(v9884);
        float v9906 = (v9905 - v9898);
        float v9907 = (v9899 * v9899);
        float v9908 = asfloat(v9886);
        float v9909 = asfloat(v9885);
        float v9910 = (v9908 - v9909);
        float v9911 = asfloat(v9887);
        float v9912 = (v9911 - v9909);
        uint rl_168 = T4.Load(raw_addr(1568u, b4));
        float v9917 = asfloat(rl_168);
        float v9918 = (v9906 * v9906);
        float v9919 = asfloat(v9889);
        float v9920 = asfloat(v9888);
        float v9921 = (v9919 - v9920);
        float v9922 = mad(v9902, v9902, v9907);
        float v9923 = asfloat(v9890);
        float v9924 = (v9923 - v9920);
        float v9925 = asfloat(v9892);
        float v9926 = asfloat(v9891);
        float v9927 = (v9925 - v9926);
        float v9928 = (v9910 * v9910);
        float v9929 = asfloat(v9893);
        float v9930 = (v9929 - v9926);
        float v9931 = (v9912 * v9912);
        float v9932 = mad(v9904, v9904, v9918);
        float v9933 = asfloat(v9895);
        float v9934 = asfloat(v9894);
        float v9935 = (v9933 - v9934);
        float v9936 = mad(v9927, v9927, v9928);
        float v9937 = asfloat(v9896);
        float v9938 = (v9937 - v9934);
        float v9939 = mad(v9930, v9930, v9931);
        float v9940 = mad(v9921, v9921, v9922);
        float v9941 = mad(v9924, v9924, v9932);
        float v9942 = mad(v9935, v9935, v9936);
        float v9943 = asfloat(v9835);
        float v9944 = (v9943 * asfloat(0x3e22f983u));
        float v9945 = mad(v9938, v9938, v9939);
        float v9946 = (v9941 + v9940);
        float v9947 = (v9917 + 1.0f);
        float v9948 = (v9945 + v9942);
        float v9949 = (v9944 * v9946);
        float v9950 = (v9944 * v9948);
        float v9951 = (v9949 * v9947);
        float v9952 = (v9950 * v9947);
        float v9953 = min(asfloat(0x3e3851ecu), v9951);
        float v9954 = min(asfloat(0x3e3851ecu), v9952);
        float v9955 = sqrt(v9953);
        float v9956 = sqrt(v9954);
        float v9957 = (v9955 + v9668);
        float v9958 = saturate(v9957);
        float v9959 = (v9665 + v9956);
        float v9960 = saturate(v9959);
        {
            float _p0 = v9958;
            float _p1 = v9960;
            v9963 = _p0;
            v9964 = _p1;
        }
    }
    float v9965 = (1.0f - v9964);
    float v9966 = inp.tc16;
    float v9967 = (1.0f / v9966);
    float v9968 = inp.tc14;
    float v9969 = (v9968 * v9967);
    bool v9970 = (v9968 == 0.0f);
    float v9971 = select(v9970, 0.0f, v9969);
    float v9972 = inp.tc15;
    float v9973 = (v9972 * v9967);
    bool v9974 = (v9972 == 0.0f);
    float v9975 = select(v9974, 0.0f, v9973);
    if (v1584)
    {
        float v10256 = abs(v8953);
        float v10257 = abs(v8955);
        float v10258 = (v10256 + v10257);
        bool v10259 = (0.0f <= v8957);
        float v10260 = (1.0f - v9633);
        float v10261 = (v8958 * v8958);
        float v10262 = abs(v8957);
        float v10263 = (v10258 + v10262);
        float v10264 = saturate(v10260);
        float v10265 = saturate(v407);
        float v10266 = mad(v8956, v8956, v10261);
        float v10267 = (1.0f / v10263);
        float v10268 = mad(v10264, asfloat(0x3e99999au), asfloat(0x3f333333u));
        float v10269 = (1.0f - v10260);
        float v10270 = saturate(v10269);
        float v10271 = mad(v8954, v8954, v10266);
        float v10272 = mad(asfloat(0xbd3e4dd8u), v8959, 1.0f);
        float v10273 = (asfloat(0x3f7d70a4u) * v10265);
        float v10274 = select(v9839, asfloat(0x3e189899u), asfloat(0x3cc0c0c1u));
        float v10275 = (v8955 * v10267);
        bool v10276 = (v8955 == 0.0f);
        float v10277 = select(v10276, 0.0f, v10275);
        float v10278 = (-v10267);
        float v10279 = (v8957 * v10278);
        bool v10280 = (v8957 == 0.0f);
        float v10281 = select(v10280, 0.0f, v10279);
        float v10282 = saturate(v10281);
        uint v10283 = asuint(v10282);
        float v10284 = (v8953 * v10267);
        bool v10285 = (v8953 == 0.0f);
        float v10286 = select(v10285, 0.0f, v10284);
        float v10287 = sqrt(v10272);
        float v10288 = (v9971 - v939);
        bool v10289 = (0.0f <= v10277);
        float v10290 = (v9975 - v940);
        float v10291 = max(v10271, asfloat(0x00800000u));
        float v10292 = rsqrt(v10291);
        uint v10293 = (v10283 ^ 2147483648u);
        uint v10294 = select(v10289, v10283, v10293);
        bool v10295 = (0.0f <= v10286);
        float v10296 = select(v10259, 1.0f, -1.0f);
        float v10297 = (v10296 * v8955);
        float v10298 = (1.0f - v10287);
        float v10299 = asfloat(v10294);
        float v10300 = mad(v8955, v10267, v10299);
        uint v10301 = select(v10295, v10283, v10293);
        float v10302 = (v10296 + v8957);
        float v10303 = (v10292 * v8956);
        float v10304 = mad(asfloat(0x44fff000u), v10300, asfloat(0x44fff000u));
        float v10305 = asfloat(v10301);
        float v10306 = mad(v8953, v10267, v10305);
        float v10307 = (1.0f / v10302);
        float v10308 = (v10268 - v10264);
        float v10309 = mad(asfloat(0x44fff000u), v10306, asfloat(0x44fff000u));
        float v10310 = (v10297 * v8955);
        float v10311 = (-v10308);
        float v10312 = mad(v10311, v10265, v10270);
        float v10313 = (v10273 * v9843);
        uint v10314 = uint(v10304);
        uint v10315 = uint(v10309);
        float v10316 = (v10307 * v8953);
        float v10317 = select(v10285, 0.0f, v10316);
        float v10318 = (1.0f - v10312);
        float v10319 = saturate(v10318);
        float v10320 = (v10292 * v8958);
        uint v10321 = (v10315 << 12u);
        uint v10322 = (v10321 | v10314);
        float v10323 = (v10317 * v8955);
        float v10324 = (-v10296);
        float v10325 = mad(v10317, v8953, v10324);
        uint v10326 = (v10314 & 255u);
        float v10327 = float(v10326);
        uint v10328 = (v10322 >> 8u) & 255u;
        float v10329 = float(v10328);
        float v10330 = (v10323 * v10296);
        uint v10331 = (v10322 >> 16u) & 255u;
        float v10332 = float(v10331);
        float v10333 = (asfloat(0x3b808081u) * v10327);
        float v10334 = mad(v10310, v10307, -1.0f);
        float v10335 = (v10320 * v10325);
        float v10336 = (v10320 * v10330);
        float v10337 = (v10292 * v8954);
        float v10338 = (asfloat(0x3b808081u) * v10332);
        float v10339 = abs(v8949);
        float v10340 = abs(v8950);
        float v10341 = (v10339 + v10340);
        float v10342 = mad(v10303, v10323, v10335);
        float v10343 = mad(v10303, v10334, v10336);
        float v10344 = (asfloat(0x3b808081u) * v10329);
        uint v10345 = (v50 & 255u);
        float v10346 = float(v10345);
        float v10347 = abs(v8951);
        float v10348 = (v10341 + v10347);
        float v10349 = mad(v10337, v8953, v10342);
        float v10350 = mad(v10337, v10297, v10343);
        float v10351 = saturate(v8952);
        uint2 rl_172 = T13.Load2(raw_addr(68u, b13));
        float v10369 = asfloat(rl_172.x);
        float v10370 = asfloat(rl_172.y);
        float v10371 = (1.0f / v10348);
        bool v10372 = (0.0f > v10350);
        float v10373 = abs(v10349);
        float v10374 = abs(v10350);
        bool v10375 = (v10373 < v10374);
        float v10376 = mad(asfloat(0x41700000u), v10351, 0.5f);
        float v10377 = (asfloat(0x3b808081u) * v10346);
        float v10378 = sqrt(v10298);
        uint v10379 = select(v10372, 2u, 0u);
        bool v10380 = (0.0f > v10349);
        uint v10381 = select(v10375, 1u, 0u);
        float v10382 = min(v10373, v10374);
        uint v10383 = select(v10380, 4u, 0u);
        uint v10384 = (v50 >> 8u) & 255u;
        float v10385 = float(v10384);
        uint v10386 = (v10379 | v10383);
        uint v10387 = (v10386 | v10381);
        float v10388 = (v8950 * v10371);
        bool v10389 = (v8950 == 0.0f);
        float v10390 = select(v10389, 0.0f, v10388);
        uint v10391 = uint(v10376);
        float v10392 = (-v10371);
        float v10393 = (v8951 * v10392);
        bool v10394 = (v8951 == 0.0f);
        float v10395 = select(v10394, 0.0f, v10393);
        float v10396 = saturate(v10395);
        uint v10397 = asuint(v10396);
        float v10398 = (v8949 * v10371);
        bool v10399 = (v8949 == 0.0f);
        float v10400 = select(v10399, 0.0f, v10398);
        float v10401 = mad(v10369, 0.5f, v10288);
        bool v10402 = (0.0f <= v10390);
        uint v10403 = (v10387 << 4u);
        uint v10404 = (v10403 | v10391);
        float v10405 = (asfloat(0x3fb504f3u) * v10382);
        float v10406 = (asfloat(0x3b808081u) * v10385);
        float v10407 = mad(v10370, 0.5f, v10290);
        uint v10408 = (v10397 ^ 2147483648u);
        uint v10409 = select(v10402, v10397, v10408);
        bool v10410 = (0.0f <= v10400);
        float v10411 = float(v10404);
        float v10412 = asfloat(v10409);
        float v10413 = mad(v8950, v10371, v10412);
        uint v10414 = select(v10410, v10397, v10408);
        float v10415 = (asfloat(0x3b808081u) * v10411);
        float v10416 = mad(v10413, 0.5f, 0.5f);
        float v10417 = asfloat(v10414);
        float v10418 = mad(v8949, v10371, v10417);
        float v10419 = mad(v10418, 0.5f, 0.5f);
        {
            float _p0 = v10401;
            float _p1 = v10407;
            float _p2 = v10313;
            float _p3 = v10274;
            float _p4 = v10416;
            float _p5 = v10333;
            float _p6 = v10344;
            float _p7 = v10338;
            float _p8 = v10378;
            float _p9 = v10377;
            float _p10 = v10405;
            float _p11 = v9297;
            float _p12 = v9298;
            float _p13 = v9299;
            float _p14 = v10406;
            float _p15 = v10378;
            float _p16 = v10378;
            float _p17 = 0.5f;
            float _p18 = v10419;
            float _p19 = v8947;
            float _p20 = v10319;
            float _p21 = v10415;
            v10421 = _p0;
            v10422 = _p1;
            v10423 = _p2;
            v10424 = _p3;
            v10425 = _p4;
            v10426 = _p5;
            v10427 = _p6;
            v10428 = _p7;
            v10429 = _p8;
            v10430 = _p9;
            v10431 = _p10;
            v10432 = _p11;
            v10433 = _p12;
            v10434 = _p13;
            v10435 = _p14;
            v10436 = _p15;
            v10437 = _p16;
            v10438 = _p17;
            v10439 = _p18;
            v10440 = _p19;
            v10441 = _p20;
            v10442 = _p21;
        }
    }
    else
    {
        float v9977 = asfloat(v9811);
        float v9978 = abs(v9977);
        float v9979 = asfloat(v9810);
        float v9980 = abs(v9979);
        float v9981 = (v9978 + v9980);
        float v9982 = asfloat(v9812);
        float v9983 = abs(v9982);
        float v9984 = (v9981 + v9983);
        float v9985 = max(v9847, v9846);
        float v9986 = max(v9985, v9848);
        float v9987 = (1.0f - v8874);
        float v9988 = saturate(v9987);
        float v9989 = select(v346, v369, 1.0f);
        bool v9990 = (1.0f < v9989);
        bool v9991 = (1.0f > v9989);
        bool v9992 = or(v9990, v9991);
        float v9993 = (1.0f / v9984);
        float v9994 = select(v9839, asfloat(0x3e74f4f5u), asfloat(0x3de8e8e9u));
        uint v9995 = (v50 & 255u);
        float v9996 = float(v9995);
        float v9997 = (v9988 * v9847);
        float v9998 = (v9988 * v9846);
        float v9999 = (v9988 * v9848);
        uint v10000 = select(v9992, 128u, 0u);
        float v10001 = sqrt(v9300);
        uint v10002 = (v50 >> 8u) & 255u;
        float v10003 = float(v10002);
        float v10004 = (v9979 * v9993);
        bool v10005 = (v9979 == 0.0f);
        float v10006 = select(v10005, 0.0f, v10004);
        uint2 rl_169 = T13.Load2(raw_addr(68u, b13));
        float v10024 = asfloat(rl_169.x);
        float v10025 = asfloat(rl_169.y);
        float v10026 = (-v9993);
        float v10027 = (v9982 * v10026);
        bool v10028 = (v9982 == 0.0f);
        float v10029 = select(v10028, 0.0f, v10027);
        float v10030 = saturate(v10029);
        uint v10031 = asuint(v10030);
        float v10032 = (v9977 * v9993);
        bool v10033 = (v9977 == 0.0f);
        float v10034 = select(v10033, 0.0f, v10032);
        float v10035 = (asfloat(0x3b808081u) * v10003);
        bool v10036 = (0.0f <= v10006);
        uint rl_170 = T12.Load(raw_addr(80u, b12));
        float v10051 = asfloat(rl_170);
        uint v10052 = asuint(v10051);
        uint v10053 = (v10031 ^ 2147483648u);
        uint v10054 = select(v10036, v10031, v10053);
        bool v10055 = (0.0f <= v10034);
        float v10056 = asfloat(v10054);
        float v10057 = mad(v9979, v9993, v10056);
        uint v10058 = select(v10055, v10031, v10053);
        uint2 rl_171 = T4.Load2(raw_addr(1728u, b4));
        float v10063 = asfloat(rl_171.x);
        float v10064 = asfloat(rl_171.y);
        float v10065 = mad(asfloat(0x44fff000u), v10057, asfloat(0x44fff000u));
        float v10066 = asfloat(v10058);
        float v10067 = mad(v9977, v9993, v10066);
        uint v10068 = uint(v10065);
        float v10069 = mad(asfloat(0x44fff000u), v10067, asfloat(0x44fff000u));
        uint v10070 = (v10052 & 127u);
        uint v10071 = (v10070 | v10000);
        uint v10072 = uint(v10069);
        float v10073 = float(v10071);
        uint v10074 = (v10072 << 12u);
        uint v10075 = (v10074 | v10068);
        uint v10076 = (v10068 & 255u);
        float v10077 = float(v10076);
        float v10078 = (v9986 - v10063);
        uint v10079 = (v10075 >> 8u) & 255u;
        float v10080 = float(v10079);
        uint v10081 = (v10075 >> 16u) & 255u;
        float v10082 = float(v10081);
        uint v10083 = uint(v10077);
        uint v10084 = uint(v10080);
        uint v10085 = uint(v10082);
        uint v10086 = (v10084 << 8u);
        uint v10087 = (v10086 | v10083);
        uint v10088 = (v10085 << 16u);
        uint v10089 = (v10088 | v10087);
        uint v10090 = (4095u & v10087);
        float v10091 = (v10064 - v10063);
        uint v10092 = (v10089 >> 12u) & 4095u;
        float v10093 = float(v10090);
        float v10094 = (1.0f / v10091);
        uint v10095 = asuint(v10094);
        float v10096 = float(v10092);
        float v10097 = mad(asfloat(0x3a000801u), v10093, -1.0f);
        float v10098 = mad(asfloat(0x3a000801u), v10096, -1.0f);
        float v10099 = abs(v10097);
        float v10100 = (1.0f - v10099);
        uint v10101 = (2147483647u & v10095);
        bool v10102 = isinf(v10094);
        float v10103 = abs(v10098);
        float v10104 = (v10100 - v10103);
        uint v10105 = select(v10102, v10101, v10095);
        bool v10106 = (0.0f <= v10098);
        float v10107 = (-v10104);
        float v10108 = saturate(v10107);
        uint v10109 = asuint(v10108);
        float v10110 = asfloat(v10105);
        float v10111 = (v10110 * v10078);
        bool v10112 = (v10078 == 0.0f);
        float v10113 = select(v10112, 0.0f, v10111);
        float v10114 = saturate(v10113);
        uint v10115 = (v10109 ^ 2147483648u);
        uint v10116 = select(v10106, v10115, v10109);
        bool v10117 = (0.0f <= v10097);
        float v10118 = (-v9666);
        float v10119 = mad(v10118, v10114, v9847);
        float v10120 = mad(v10118, v10114, v9846);
        float v10121 = mad(v10118, v10114, v9848);
        float v10122 = asfloat(v10116);
        float v10123 = (v10122 + v10098);
        float v10124 = mad(v10118, v10114, 1.0f);
        uint v10125 = select(v10117, v10115, v10109);
        float v10126 = (v10025 * 0.5f);
        float v10127 = (v10123 * v10123);
        float v10128 = (-v10119);
        float v10129 = mad(v8874, v10128, v10124);
        float v10130 = (-v10120);
        float v10131 = mad(v8874, v10130, v10124);
        float v10132 = asfloat(v10125);
        float v10133 = (v10132 + v10097);
        float v10134 = (-v10121);
        float v10135 = mad(v10134, v8874, v10124);
        float v10136 = (asfloat(0x3b808081u) * v9996);
        float v10137 = sqrt(v10129);
        float v10138 = (asfloat(0x3b808081u) * v10077);
        float v10139 = mad(v10133, v10133, v10127);
        float v10140 = (asfloat(0x3b808081u) * v10073);
        float v10141 = (asfloat(0x3b808081u) * v10080);
        float v10142 = sqrt(v10131);
        float v10143 = mad(v10104, v10104, v10139);
        float v10144 = sqrt(v10135);
        float v10145 = (1.0f - v10137);
        float v10146 = (v10024 * 0.5f);
        float v10147 = max(v10143, asfloat(0x00800000u));
        float v10148 = rsqrt(v10147);
        float v10149 = (1.0f - v10142);
        float v10150 = (1.0f - v10144);
        float v10151 = sqrt(v10149);
        float v10152 = (asfloat(0x3b808081u) * v10082);
        float v10153 = (v10133 * v10148);
        float v10154 = sqrt(v10145);
        float v10155 = (v10123 * v10148);
        float v10156 = (v10148 * v10104);
        float v10157 = sqrt(v10150);
        float v10158 = (asfloat(0x427c0000u) * v9989);
        uint v10159 = uint(v10158);
        uint v10160 = (128u | v10159);
        float v10161 = float(v10160);
        float v10162 = (asfloat(0x3b808081u) * v10161);
        float v10163 = select(v9992, v10162, v10150);
        float v10164 = select(v9992, 0.0f, v419);
        if (v9992)
        {
            {
                float _p0 = v10164;
                float _p1 = v10163;
                v10249 = _p0;
                v10250 = _p1;
            }
        }
        else
        {
            bool v10166 = (0.0f <= v10156);
            float v10167 = select(v10166, 1.0f, -1.0f);
            float v10168 = (v10167 + v10156);
            float v10169 = (v10153 * v10167);
            float v10170 = (1.0f / v10168);
            float v10171 = (v10169 * v10153);
            float v10172 = (v10170 * v10155);
            bool v10173 = (v10155 == 0.0f);
            float v10174 = select(v10173, 0.0f, v10172);
            float v10175 = mad(v10171, v10170, -1.0f);
            float v10176 = (-v10167);
            float v10177 = mad(v10174, v10155, v10176);
            float v10178 = (v10174 * v10153);
            float v10179 = (v9874 * v10177);
            float v10180 = (v10178 * v10167);
            float v10181 = mad(v9872, v10178, v10179);
            float v10182 = (v9874 * v10180);
            float v10183 = mad(v9876, v10155, v10181);
            float v10184 = mad(v9872, v10175, v10182);
            float v10185 = mad(v9876, v10169, v10184);
            float v10186 = (v10183 * v10183);
            float v10187 = mad(v10185, v10185, v10186);
            bool v10188 = (0.0f < v10187);
            if (v10188)
            {
                float v10191 = (v9874 * v10155);
                float v10192 = mad(v9872, v10153, v10191);
                float v10193 = (v10183 + v10185);
                float v10194 = mad(v9876, v10156, v10192);
                float v10195 = (asfloat(0x427e0000u) * v10193);
                float v10196 = abs(v10185);
                float v10197 = (v10196 + v10194);
                float v10198 = (v10185 - v10183);
                float v10199 = abs(v10183);
                float v10200 = (v10197 + v10199);
                uint v10201 = asuint(v10200);
                float v10202 = (asfloat(0x427e0000u) * v10198);
                float v10203 = (1.0f / v10200);
                uint v10204 = asuint(v10203);
                uint v10205 = (v10201 >> 23u) & 255u;
                uint v10206 = (v10205 - 1u);
                bool v10207 = (v10206 <= 250u);
                bool v10208 = WaveActiveAnyTrue(v10207);
                if (v10208)
                {
                    uint v10210 = (v10201 & 8388607u);
                    uint v10211 = (v10210 | 8388608u);
                    uint v10212 = (v10204 & 8388607u);
                    uint v10213 = (v10212 | 8388608u);
                    uint v10214 = (v10211 * v10213);
                    uint v10215 = (v10204 & 2147483647u);
                    float v10216 = asfloat(v10215);
                    uint v10217 = (v10201 & 2139095040u);
                    float v10218 = asfloat(v10217);
                    float v10219 = (v10216 * v10218);
                    float v10220 = (v10219 * asfloat(0x34000000u));
                    float v10221 = float(int(v10214));
                    float v10222 = (v10221 * v10220);
                    float v10223 = round(v10222);
                    uint v10224 = uint(int(v10223));
                    uint v10225 = (v10204 - v10224);
                    uint v10226 = (v10225 & 8388607u);
                    uint v10227 = (v10226 | 8388608u);
                    uint v10228 = (v10211 * v10227);
                    uint v10229 = (v10228 << 1u);
                    uint v10230 = (0u - v10211);
                    bool v10231 = (int(v10229) > int(v10211));
                    uint v10232 = select(v10231, 1u, 0u);
                    uint v10233 = (v10225 - v10232);
                    bool v10234 = (int(v10229) < int(v10230));
                    uint v10235 = select(v10234, 1u, 0u);
                    uint v10236 = (v10233 + v10235);
                    uint v10237 = select(v10207, v10236, v10204);
                    v10239 = v10237;
                }
                else
                {
                    v10239 = v10204;
                }
                float v10240 = asfloat(v10239);
                float v10241 = mad(v10195, v10240, asfloat(0x427e0000u));
                float v10242 = mad(v10202, v10240, asfloat(0x427e0000u));
                float v10243 = floor(v10241);
                float v10244 = floor(v10242);
                float v10245 = (asfloat(0x3b808081u) * v10243);
                float v10246 = (asfloat(0x3b808081u) * v10244);
                {
                    float _p0 = v10246;
                    float _p1 = v10245;
                    v10249 = _p0;
                    v10250 = _p1;
                }
            }
            else
            {
                {
                    float _p0 = 1.0f;
                    float _p1 = 1.0f;
                    v10249 = _p0;
                    v10250 = _p1;
                }
            }
        }
        float v10251 = (v9971 - v939);
        float v10252 = (v9975 - v940);
        float v10253 = (v10251 + v10146);
        float v10254 = (v10252 + v10126);
        {
            float _p0 = v10253;
            float _p1 = v10254;
            float _p2 = v10249;
            float _p3 = v9994;
            float _p4 = v10001;
            float _p5 = v10138;
            float _p6 = v10141;
            float _p7 = v10152;
            float _p8 = v10154;
            float _p9 = v10136;
            float _p10 = v10140;
            float _p11 = v9997;
            float _p12 = v9998;
            float _p13 = v9999;
            float _p14 = v10035;
            float _p15 = v10151;
            float _p16 = v10157;
            float _p17 = v10250;
            float _p18 = v8947;
            float _p19 = v9849;
            float _p20 = v9965;
            float _p21 = v9963;
            v10421 = _p0;
            v10422 = _p1;
            v10423 = _p2;
            v10424 = _p3;
            v10425 = _p4;
            v10426 = _p5;
            v10427 = _p6;
            v10428 = _p7;
            v10429 = _p8;
            v10430 = _p9;
            v10431 = _p10;
            v10432 = _p11;
            v10433 = _p12;
            v10434 = _p13;
            v10435 = _p14;
            v10436 = _p15;
            v10437 = _p16;
            v10438 = _p17;
            v10439 = _p18;
            v10440 = _p19;
            v10441 = _p20;
            v10442 = _p21;
        }
    }
    o.rt0.x = v10432;
    o.rt0.y = v10433;
    o.rt0.z = v10434;
    o.rt0.w = v10424;
    o.rt1.x = v10441;
    o.rt1.y = v10426;
    o.rt1.z = v10427;
    o.rt1.w = v10428;
    o.rt2.x = v10429;
    o.rt2.y = v10436;
    o.rt2.z = v10437;
    o.rt2.w = v10440;
    o.rt3.x = v10438;
    o.rt3.y = v10423;
    o.rt3.z = v10430;
    o.rt3.w = v10435;
    o.rt4.x = v10421;
    o.rt4.y = v10422;
    o.rt5.x = v10431;
    o.rt5.y = v10442;
    o.rt5.z = v10425;
    o.rt5.w = v10439;
    return o;
}
