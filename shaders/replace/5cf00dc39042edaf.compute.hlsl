// 5cf00dc39042edaf — CS_GenerateShadowMasks_Checkerboard_NoHair_5e982407
// Native [WaveSize(32)] [numthreads(4, 8, 1)] 100% lossless promoted replacement.
//
// Interface (24 root DWORDs total; ZERO t252 / t245 / t253):
// - b0, space0: UserData (8 dwords = uint4[2]); ud[1].w (dword 7) = USER_PROMOTED_SRV_SHIFTS
// - b128..b131, space1: 4 native root CBVs (.cbvs)
// - t128..t130, space1: 3 native root raw SRVs (.srvs, shift 7)
// - t0..t20, space2: 21 descriptor-table SRVs in 1-DWORD promoted_bundle (.tsrvs; t0..t6 raw)
// - u0..u5, space2: 6 descriptor-table UAVs in 1-DWORD promoted_uav_bundle (.tuavs; u0..u2 raw,
//   promoting former t245/t252 slot (1, 7) to u2 raw -> eliminates t252 & t245 completely)
// - s0..s3, space0: 4 immediate static samplers (s1 comparison, s0/s2/s3 linear/point)
// - ResourceDescriptorHeap: direct uniform shadow-map texture fetches (hoisted per block)
//
// Lossless optimizations vs translated DXIL:
// - Eliminates t252 / t245 descriptor-table indirection by promoting (1, 7) to u2 raw in .tuavs.
// - Slashes LDS from 512 B (128 dwords) to 4 B (1 dword) with Blackwell ITS-safe GroupMemoryBarrier().
// - Native [WaveSize(32)] [numthreads(4, 8, 1)] eliminates manual thread-ID wave/Ubfe decoding.
// - Strictly scoped block-local SSA + templated Load<floatN> + hoisted bindless heap handles +
//   natural ipdom merges + branchless BitSelectF32 before WaveActiveMin/Max + DXC -O3 LLVM pipeline.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer Cb128 : register(b128, space1) { uint4 cb128[34]; };
cbuffer Cb129 : register(b129, space1) { uint4 cb129[26]; };
cbuffer Cb130 : register(b130, space1) { uint4 cb130[27]; };
cbuffer Cb131 : register(b131, space1) { uint4 cb131[6];  };

ByteAddressBuffer t128 : register(t128, space1); // (1,  4) shift bits [1:0]
ByteAddressBuffer t129 : register(t129, space1); // (0, 24) shift bits [3:2]
ByteAddressBuffer t130 : register(t130, space1); // (0, 22) shift bits [5:4]

ByteAddressBuffer       t0  : register(t0,  space2); // (0,   0) raw, shift [31:30]
ByteAddressBuffer       t1  : register(t1,  space2); // (0,  27) raw, shift [29:28]
ByteAddressBuffer       t2  : register(t2,  space2); // (1,   1) raw, shift [27:26]
ByteAddressBuffer       t3  : register(t3,  space2); // (0,   7) raw, shift [25:24]
ByteAddressBuffer       t4  : register(t4,  space2); // (0,  42) raw, shift [23:22]
ByteAddressBuffer       t5  : register(t5,  space2); // (1,   3) raw, shift [21:20]
ByteAddressBuffer       t6  : register(t6,  space2); // (0,  31) raw, shift [19:18]
Texture2DArray<float4>  t7  : register(t7,  space2); // (0, 137)
Texture3D<uint4>        t8  : register(t8,  space2); // (1,   6)
Texture2D<float4>       t9  : register(t9,  space2); // (0, 124)
Buffer<float4>          t10 : register(t10, space2); // (0,  13)
Texture2D<float4>       t11 : register(t11, space2); // (0,  46)
Texture2D<uint4>        t12 : register(t12, space2); // (0,  54)
Texture2D<float4>       t13 : register(t13, space2); // (0,  73)
Texture2D<float4>       t14 : register(t14, space2); // (0,  94)
Texture2D<float4>       t15 : register(t15, space2); // (0, 109)
Texture2D<float4>       t16 : register(t16, space2); // (0, 110)
Texture2D<float4>       t17 : register(t17, space2); // (0, 125)
Texture2D<float4>       t18 : register(t18, space2); // (0, 146)
Texture2D<float4>       t19 : register(t19, space2); // (0, 158)
Texture2D<uint4>        t20 : register(t20, space2); // (1,   5)

RWByteAddressBuffer     u0  : register(u0,  space2); // (1,   8) raw, shift [17:16]
RWByteAddressBuffer     u1  : register(u1,  space2); // (1,   9) raw, shift [15:14]
RWByteAddressBuffer     u2  : register(u2,  space2); // (1,   7) raw, shift [13:12] (promoted from t245/t252)
RWTexture2D<float4>     u3  : register(u3,  space2); // (1,  12)
RWTexture2D<float4>     u4  : register(u4,  space2); // (1,  13)
RWTexture2D<float4>     u5  : register(u5,  space2); // (1,  14)

SamplerState           s0 : register(s0, space0);
SamplerComparisonState s1 : register(s1, space0);
SamplerState           s2 : register(s2, space0);
SamplerState           s3 : register(s3, space0);

groupshared uint g_lds;

uint Ubfe(uint width, uint offset, uint val)
{
    uint w = width & 31u;
    uint o = offset & 31u;
    uint mask = (w == 0u) ? 0u : (0xFFFFFFFFu >> (32u - w));
    return (val >> o) & mask;
}

uint UMulHi(uint a, uint b)
{
    uint a0 = a & 0xFFFFu;
    uint a1 = a >> 16u;
    uint b0 = b & 0xFFFFu;
    uint b1 = b >> 16u;
    uint p00 = a0 * b0;
    uint p01 = a0 * b1;
    uint p10 = a1 * b0;
    uint p11 = a1 * b1;
    uint mid = (p00 >> 16u) + (p01 & 0xFFFFu) + (p10 & 0xFFFFu);
    return p11 + (p01 >> 16u) + (p10 >> 16u) + (mid >> 16u);
}

float BitSelectF32(bool c, float a, float b)
{
    uint mask = asuint(-(int)(c ? 1 : 0));
    return asfloat((asuint(a) & mask) | (asuint(b) & ~mask));
}

[WaveSize(32)]
[numthreads(4, 8, 1)]
void main(uint3 gid : SV_GroupID, uint3 gtid : SV_GroupThreadID, uint gi : SV_GroupIndex)
{
    uint shift_u2 = (ud[1].w >> 10u) & 12u;
    uint v6 = 0u, v7 = 0u, v13 = 0u, v14 = 0u, v16 = 0u, v18 = 0u, v27 = 0u, v70 = 0u, v71 = 0u, v74 = 0u, v79 = 0u, v82 = 0u, v156 = 0u, v181 = 0u, v236 = 0u, v325 = 0u;
    uint v326 = 0u, v332 = 0u, v333 = 0u, v334 = 0u, v339 = 0u, v343 = 0u, v346 = 0u, v373 = 0u, v381 = 0u, v463 = 0u, v464 = 0u, v472 = 0u, v473 = 0u, v477 = 0u, v478 = 0u, v482 = 0u;
    uint v483 = 0u, v487 = 0u, v488 = 0u, v495 = 0u, v501 = 0u, v503 = 0u, v507 = 0u, v511 = 0u, v515 = 0u, v530 = 0u, v531 = 0u, v532 = 0u, v534 = 0u, v535 = 0u, v536 = 0u, v548 = 0u;
    uint v549 = 0u, v551 = 0u, v552 = 0u, v553 = 0u, v569 = 0u, v570 = 0u, v571 = 0u, v575 = 0u, v576 = 0u, v577 = 0u, v583 = 0u, v584 = 0u, v585 = 0u, v587 = 0u, v588 = 0u, v589 = 0u;
    uint v590 = 0u, v598 = 0u, v612 = 0u, v651 = 0u, v667 = 0u, v676 = 0u, v679 = 0u, v714 = 0u, v779 = 0u, v790 = 0u, v895 = 0u, v896 = 0u, v898 = 0u, v908 = 0u, v909 = 0u, v915 = 0u;
    uint v916 = 0u, v917 = 0u, v921 = 0u, v924 = 0u, v925 = 0u, v929 = 0u, v932 = 0u, v933 = 0u, v934 = 0u, v938 = 0u, v950 = 0u, v973 = 0u, v981 = 0u, v984 = 0u, v985 = 0u, v986 = 0u;
    uint v990 = 0u, v1027 = 0u, v1028 = 0u, v1030 = 0u, v1031 = 0u, v1032 = 0u, v1041 = 0u, v1042 = 0u, v1043 = 0u, v1045 = 0u, v1046 = 0u, v1081 = 0u, v1082 = 0u, v1083 = 0u, v1084 = 0u, v1085 = 0u;
    uint v1145 = 0u, v1146 = 0u, v1147 = 0u, v1149 = 0u, v1151 = 0u, v1152 = 0u, v1159 = 0u, v1161 = 0u, v1162 = 0u, v1164 = 0u, v1226 = 0u, v1227 = 0u, v1233 = 0u, v1235 = 0u, v1236 = 0u, v1237 = 0u;
    uint v1238 = 0u, v1239 = 0u, v1242 = 0u, v1246 = 0u, v1247 = 0u, v1248 = 0u, v1249 = 0u, v1251 = 0u, v1252 = 0u, v1262 = 0u, v1263 = 0u, v1290 = 0u, v1296 = 0u, v1303 = 0u, v1316 = 0u, v1328 = 0u;
    uint v1329 = 0u, v1376 = 0u, v1395 = 0u, v1396 = 0u, v1398 = 0u, v1461 = 0u, v1472 = 0u, v1480 = 0u, v1714 = 0u, v1759 = 0u, v1760 = 0u, v1761 = 0u, v1764 = 0u, v1767 = 0u, v1769 = 0u, v1772 = 0u;
    uint v1878 = 0u, v1954 = 0u, v2032 = 0u, v2067 = 0u, v2123 = 0u, v2150 = 0u, v2151 = 0u, v2192 = 0u, v2193 = 0u, v2336 = 0u, v2419 = 0u, v2434 = 0u, v2441 = 0u, v3465 = 0u, v3467 = 0u, v3468 = 0u;
    uint v3472 = 0u, v4066 = 0u, v4068 = 0u, v4069 = 0u, v4073 = 0u, v4090 = 0u, v4093 = 0u, v4094 = 0u, v4095 = 0u, v4206 = 0u, v4329 = 0u, v4489 = 0u, v4495 = 0u, v4500 = 0u, v4566 = 0u, v4571 = 0u;
    uint v4585 = 0u, v4590 = 0u, v4597 = 0u, v4601 = 0u, v4607 = 0u, v4612 = 0u, v4613 = 0u, v4616 = 0u, v4620 = 0u, v4621 = 0u, v4746 = 0u, v4781 = 0u, v4863 = 0u, v4889 = 0u, v4890 = 0u, v4931 = 0u;
    uint v4932 = 0u, v5075 = 0u, v5076 = 0u, v5159 = 0u, v5176 = 0u, v5181 = 0u, v6208 = 0u, v6220 = 0u, v6222 = 0u, v6227 = 0u, v6874 = 0u, v6886 = 0u, v6888 = 0u, v6893 = 0u, v7036 = 0u, v7094 = 0u;
    uint v7333 = 0u, v7340 = 0u, v7342 = 0u, v7344 = 0u, v7422 = 0u, v7428 = 0u, v7435 = 0u, v7436 = 0u, v7442 = 0u, v7443 = 0u, v7447 = 0u, v7448 = 0u, v7459 = 0u, v7461 = 0u, v7462 = 0u, v7476 = 0u;
    uint v7489 = 0u, v7646 = 0u, v8092 = 0u, v8098 = 0u, v8107 = 0u, v8108 = 0u, v8168 = 0u, v8170 = 0u, v8202 = 0u, v8213 = 0u, v8214 = 0u, v8215 = 0u, v8216 = 0u, v8261 = 0u, v8262 = 0u, v8310 = 0u;
    uint v8311 = 0u, v8316 = 0u, v8317 = 0u, v8318 = 0u, v8323 = 0u, v8325 = 0u, v8332 = 0u, v8333 = 0u, v8334 = 0u, v8338 = 0u, v8339 = 0u, v8340 = 0u, v8347 = 0u, v8372 = 0u, v8378 = 0u, v8380 = 0u;
    uint v8415 = 0u, v8416 = 0u, v8420 = 0u, v8425 = 0u, v8426 = 0u, v8428 = 0u, v8441 = 0u, v8444 = 0u, v8460 = 0u, v8473 = 0u, v8491 = 0u, v8493 = 0u, v8494 = 0u, v8497 = 0u, v8498 = 0u, v8504 = 0u;
    uint v8511 = 0u, v8525 = 0u, v8541 = 0u, v8570 = 0u, v8572 = 0u, v8586 = 0u, v8588 = 0u, v8589 = 0u, v8590 = 0u, v8598 = 0u, v8600 = 0u, v8622 = 0u, v8623 = 0u, v8628 = 0u, v8653 = 0u, v8654 = 0u;
    uint v8660 = 0u, v8661 = 0u, v8684 = 0u, v8685 = 0u, v8689 = 0u, v8714 = 0u, v8715 = 0u, v8716 = 0u, v8739 = 0u, v8740 = 0u, v8745 = 0u, v8746 = 0u, v8769 = 0u, v8770 = 0u, v8771 = 0u, v8794 = 0u;
    uint v8795 = 0u, v8796 = 0u, v8817 = 0u, v8847 = 0u, v8848 = 0u, v8851 = 0u, v8859 = 0u, v8860 = 0u;
    float v31 = 0.0f, v90 = 0.0f, v91 = 0.0f, v92 = 0.0f, v93 = 0.0f, v116 = 0.0f, v117 = 0.0f, v132 = 0.0f, v133 = 0.0f, v134 = 0.0f, v135 = 0.0f, v138 = 0.0f, v139 = 0.0f, v140 = 0.0f, v141 = 0.0f, v144 = 0.0f;
    float v145 = 0.0f, v146 = 0.0f, v150 = 0.0f, v151 = 0.0f, v152 = 0.0f, v154 = 0.0f, v164 = 0.0f, v165 = 0.0f, v166 = 0.0f, v168 = 0.0f, v169 = 0.0f, v173 = 0.0f, v174 = 0.0f, v175 = 0.0f, v176 = 0.0f, v223 = 0.0f;
    float v224 = 0.0f, v227 = 0.0f, v232 = 0.0f, v336 = 0.0f, v337 = 0.0f, v351 = 0.0f, v364 = 0.0f, v365 = 0.0f, v366 = 0.0f, v372 = 0.0f, v374 = 0.0f, v375 = 0.0f, v376 = 0.0f, v377 = 0.0f, v378 = 0.0f, v379 = 0.0f;
    float v380 = 0.0f, v416 = 0.0f, v417 = 0.0f, v448 = 0.0f, v453 = 0.0f, v456 = 0.0f, v459 = 0.0f, v610 = 0.0f, v645 = 0.0f, v649 = 0.0f, v650 = 0.0f, v654 = 0.0f, v657 = 0.0f, v660 = 0.0f, v698 = 0.0f, v699 = 0.0f;
    float v700 = 0.0f, v713 = 0.0f, v715 = 0.0f, v716 = 0.0f, v720 = 0.0f, v731 = 0.0f, v732 = 0.0f, v733 = 0.0f, v778 = 0.0f, v780 = 0.0f, v781 = 0.0f, v782 = 0.0f, v783 = 0.0f, v784 = 0.0f, v785 = 0.0f, v786 = 0.0f;
    float v787 = 0.0f, v788 = 0.0f, v789 = 0.0f, v796 = 0.0f, v806 = 0.0f, v807 = 0.0f, v808 = 0.0f, v897 = 0.0f, v899 = 0.0f, v900 = 0.0f, v901 = 0.0f, v907 = 0.0f, v910 = 0.0f, v911 = 0.0f, v912 = 0.0f, v913 = 0.0f;
    float v914 = 0.0f, v918 = 0.0f, v919 = 0.0f, v920 = 0.0f, v923 = 0.0f, v926 = 0.0f, v927 = 0.0f, v928 = 0.0f, v930 = 0.0f, v931 = 0.0f, v935 = 0.0f, v936 = 0.0f, v937 = 0.0f, v970 = 0.0f, v971 = 0.0f, v972 = 0.0f;
    float v978 = 0.0f, v979 = 0.0f, v980 = 0.0f, v982 = 0.0f, v983 = 0.0f, v987 = 0.0f, v988 = 0.0f, v989 = 0.0f, v997 = 0.0f, v1017 = 0.0f, v1018 = 0.0f, v1019 = 0.0f, v1020 = 0.0f, v1023 = 0.0f, v1024 = 0.0f, v1025 = 0.0f;
    float v1026 = 0.0f, v1029 = 0.0f, v1034 = 0.0f, v1035 = 0.0f, v1036 = 0.0f, v1037 = 0.0f, v1038 = 0.0f, v1039 = 0.0f, v1040 = 0.0f, v1044 = 0.0f, v1078 = 0.0f, v1079 = 0.0f, v1080 = 0.0f, v1117 = 0.0f, v1124 = 0.0f, v1132 = 0.0f;
    float v1133 = 0.0f, v1135 = 0.0f, v1140 = 0.0f, v1155 = 0.0f, v1178 = 0.0f, v1192 = 0.0f, v1228 = 0.0f, v1229 = 0.0f, v1230 = 0.0f, v1294 = 0.0f, v1300 = 0.0f, v1301 = 0.0f, v1302 = 0.0f, v1313 = 0.0f, v1318 = 0.0f, v1319 = 0.0f;
    float v1320 = 0.0f, v1325 = 0.0f, v1330 = 0.0f, v1358 = 0.0f, v1365 = 0.0f, v1380 = 0.0f, v1384 = 0.0f, v1397 = 0.0f, v1409 = 0.0f, v1410 = 0.0f, v1411 = 0.0f, v1460 = 0.0f, v1471 = 0.0f, v1473 = 0.0f, v1481 = 0.0f, v1482 = 0.0f;
    float v1483 = 0.0f, v1484 = 0.0f, v1485 = 0.0f, v1683 = 0.0f, v1684 = 0.0f, v1690 = 0.0f, v1691 = 0.0f, v1735 = 0.0f, v1780 = 0.0f, v1781 = 0.0f, v1786 = 0.0f, v1791 = 0.0f, v1792 = 0.0f, v1793 = 0.0f, v1798 = 0.0f, v1799 = 0.0f;
    float v1800 = 0.0f, v1804 = 0.0f, v1805 = 0.0f, v1806 = 0.0f, v1809 = 0.0f, v1877 = 0.0f, v1881 = 0.0f, v1882 = 0.0f, v1901 = 0.0f, v1927 = 0.0f, v1931 = 0.0f, v1935 = 0.0f, v1939 = 0.0f, v1940 = 0.0f, v1941 = 0.0f, v1974 = 0.0f;
    float v1979 = 0.0f, v1980 = 0.0f, v1981 = 0.0f, v1989 = 0.0f, v1993 = 0.0f, v2031 = 0.0f, v2039 = 0.0f, v2040 = 0.0f, v2044 = 0.0f, v2065 = 0.0f, v2066 = 0.0f, v2115 = 0.0f, v2118 = 0.0f, v2134 = 0.0f, v2136 = 0.0f, v2138 = 0.0f;
    float v2140 = 0.0f, v2420 = 0.0f, v2435 = 0.0f, v2436 = 0.0f, v2437 = 0.0f, v2443 = 0.0f, v2446 = 0.0f, v2449 = 0.0f, v2460 = 0.0f, v2787 = 0.0f, v2792 = 0.0f, v2793 = 0.0f, v2798 = 0.0f, v2799 = 0.0f, v2800 = 0.0f, v2810 = 0.0f;
    float v2816 = 0.0f, v2817 = 0.0f, v2952 = 0.0f, v2953 = 0.0f, v2954 = 0.0f, v3483 = 0.0f, v3551 = 0.0f, v3552 = 0.0f, v3553 = 0.0f, v4002 = 0.0f, v4084 = 0.0f, v4091 = 0.0f, v4092 = 0.0f, v4196 = 0.0f, v4210 = 0.0f, v4218 = 0.0f;
    float v4222 = 0.0f, v4223 = 0.0f, v4224 = 0.0f, v4227 = 0.0f, v4229 = 0.0f, v4317 = 0.0f, v4320 = 0.0f, v4322 = 0.0f, v4323 = 0.0f, v4324 = 0.0f, v4510 = 0.0f, v4565 = 0.0f, v4567 = 0.0f, v4568 = 0.0f, v4569 = 0.0f, v4570 = 0.0f;
    float v4583 = 0.0f, v4584 = 0.0f, v4589 = 0.0f, v4595 = 0.0f, v4596 = 0.0f, v4599 = 0.0f, v4600 = 0.0f, v4604 = 0.0f, v4605 = 0.0f, v4606 = 0.0f, v4609 = 0.0f, v4610 = 0.0f, v4611 = 0.0f, v4617 = 0.0f, v4618 = 0.0f, v4619 = 0.0f;
    float v4628 = 0.0f, v4654 = 0.0f, v4658 = 0.0f, v4662 = 0.0f, v4682 = 0.0f, v4688 = 0.0f, v4689 = 0.0f, v4691 = 0.0f, v4697 = 0.0f, v4703 = 0.0f, v4704 = 0.0f, v4705 = 0.0f, v4706 = 0.0f, v4744 = 0.0f, v4745 = 0.0f, v4753 = 0.0f;
    float v4754 = 0.0f, v4758 = 0.0f, v4771 = 0.0f, v4772 = 0.0f, v4858 = 0.0f, v4873 = 0.0f, v4875 = 0.0f, v4877 = 0.0f, v4879 = 0.0f, v5158 = 0.0f, v5175 = 0.0f, v5177 = 0.0f, v5182 = 0.0f, v5184 = 0.0f, v5187 = 0.0f, v5190 = 0.0f;
    float v5200 = 0.0f, v5528 = 0.0f, v5533 = 0.0f, v5534 = 0.0f, v5539 = 0.0f, v5540 = 0.0f, v5541 = 0.0f, v5557 = 0.0f, v5558 = 0.0f, v5559 = 0.0f, v5564 = 0.0f, v5570 = 0.0f, v5571 = 0.0f, v5706 = 0.0f, v5707 = 0.0f, v5708 = 0.0f;
    float v6237 = 0.0f, v6302 = 0.0f, v6370 = 0.0f, v6371 = 0.0f, v6372 = 0.0f, v6822 = 0.0f, v6903 = 0.0f, v6976 = 0.0f, v7030 = 0.0f, v7053 = 0.0f, v7057 = 0.0f, v7067 = 0.0f, v7068 = 0.0f, v7069 = 0.0f, v7071 = 0.0f, v7093 = 0.0f;
    float v7095 = 0.0f, v7163 = 0.0f, v7166 = 0.0f, v7168 = 0.0f, v7169 = 0.0f, v7170 = 0.0f, v7356 = 0.0f, v7419 = 0.0f, v7420 = 0.0f, v7421 = 0.0f, v7426 = 0.0f, v7427 = 0.0f, v7434 = 0.0f, v7441 = 0.0f, v7444 = 0.0f, v7446 = 0.0f;
    float v7449 = 0.0f, v7460 = 0.0f, v7463 = 0.0f, v7474 = 0.0f, v7498 = 0.0f, v7503 = 0.0f, v7504 = 0.0f, v7512 = 0.0f, v7562 = 0.0f, v7563 = 0.0f, v7564 = 0.0f, v7565 = 0.0f, v7566 = 0.0f, v7567 = 0.0f, v7591 = 0.0f, v7593 = 0.0f;
    float v7595 = 0.0f, v7621 = 0.0f, v7626 = 0.0f, v7628 = 0.0f, v7630 = 0.0f, v7631 = 0.0f, v7632 = 0.0f, v7638 = 0.0f, v7658 = 0.0f, v7664 = 0.0f, v7682 = 0.0f, v7683 = 0.0f, v8090 = 0.0f, v8091 = 0.0f, v8096 = 0.0f, v8097 = 0.0f;
    float v8104 = 0.0f, v8105 = 0.0f, v8106 = 0.0f, v8109 = 0.0f, v8147 = 0.0f, v8149 = 0.0f, v8151 = 0.0f, v8156 = 0.0f, v8158 = 0.0f, v8160 = 0.0f, v8162 = 0.0f, v8164 = 0.0f, v8166 = 0.0f, v8179 = 0.0f, v8181 = 0.0f, v8183 = 0.0f;
    float v8199 = 0.0f, v8200 = 0.0f, v8201 = 0.0f, v8209 = 0.0f, v8210 = 0.0f, v8211 = 0.0f, v8237 = 0.0f, v8238 = 0.0f, v8239 = 0.0f, v8240 = 0.0f, v8241 = 0.0f, v8242 = 0.0f, v8243 = 0.0f, v8247 = 0.0f, v8343 = 0.0f, v8346 = 0.0f;
    float v8374 = 0.0f, v8376 = 0.0f, v8401 = 0.0f;
    bool v183 = false, v350 = false, v371 = false, v450 = false, v460 = false, v466 = false, v493 = false, v508 = false, v512 = false, v661 = false, v680 = false, v942 = false, v1125 = false, v1137 = false, v1138 = false, v1139 = false;
    bool v1154 = false, v1157 = false, v1165 = false, v1166 = false, v1173 = false, v1174 = false, v1175 = false, v1176 = false, v1179 = false, v1212 = false, v1215 = false, v1216 = false, v1217 = false, v1218 = false, v1223 = false, v1231 = false;
    bool v1491 = false, v1695 = false, v1698 = false, v1699 = false, v1715 = false, v1719 = false, v1740 = false, v2036 = false, v2037 = false, v2125 = false, v2152 = false, v2338 = false, v2378 = false, v2891 = false, v3409 = false, v3411 = false;
    bool v3412 = false, v3420 = false, v3425 = false, v3490 = false, v4010 = false, v4012 = false, v4013 = false, v4021 = false, v4026 = false, v4096 = false, v4097 = false, v4098 = false, v4099 = false, v4100 = false, v4439 = false, v4441 = false;
    bool v4447 = false, v4453 = false, v4460 = false, v4586 = false, v4750 = false, v4751 = false, v4865 = false, v4891 = false, v5078 = false, v5118 = false, v5645 = false, v6165 = false, v6168 = false, v6174 = false, v6175 = false, v6188 = false;
    bool v6238 = false, v6239 = false, v6309 = false, v6831 = false, v6834 = false, v6840 = false, v6841 = false, v6854 = false, v7283 = false, v7286 = false, v7292 = false, v7298 = false, v7304 = false, v7429 = false, v8113 = false, v8249 = false;
    bool v8422 = false, v8547 = false;
    uint4 v126 = uint4(0u,0u,0u,0u);

    v6 = gid.x;
    v7 = gid.y;
    uint v11 = gi;
    uint v12 = gi;
    v13 = gtid.x;
    v14 = gtid.y;
    uint v15 = (v6 << (2u & 31u));
    v16 = (v15 + v13);
    uint v17 = (v7 << (3u & 31u));
    v18 = (v17 + v14);
    uint v19 = Ubfe(28u, 3u, v16);
    uint v20 = (v18 >> (4u & 31u));
    uint4 v23 = t20.Load(int3(asint(v19), asint(v20), 0));
    uint v24 = v23.x;
    v27 = ud[1].w;
    uint v28 = (v27 & 12u);
    uint v29 = (1520u + v28);
    float4 v30 = float4(t129.Load<float>(v29), 0.0f, 0.0f, 0.0f);
    v31 = v30.x;
    uint v32 = (64u & v24);
    bool v33 = (0u == v32);
    if (!(v33))
    {
        return;
    }
    uint v68 = Ubfe(29u, 2u, v16);
    uint v69 = (v18 >> (3u & 31u));
    v70 = WaveReadLaneFirst(v69);
    v71 = WaveReadLaneFirst(v68);
    uint4 v72 = t8.Load(int4(asint(v71), asint(v70), 0, 0));
    uint v73 = v72.x;
    v74 = WaveReadLaneFirst(v73);
    bool v75 = (v74 == 4294967295u);
    if (v75)
    {
        return;
    }
    uint v77 = asuint(v31);
    uint v78 = (v77 + v18);
    v79 = (1u & v78);
    uint v80 = (v16 << (1u & 31u));
    v82 = (v80 | v79);
    float v84 = (float)(v82);
    float v85 = (float)(v18);
    uint v86 = (v27 & 3u);
    uint v87 = (v86 << (2u & 31u));
    uint v88 = (68u + v87);
    float4 v89 = t128.Load<float4>(v88);
    v90 = v89.x;
    v91 = v89.y;
    v92 = v89.z;
    v93 = v89.w;
    bool v94 = (v90 <= v84);
    bool v95 = (v91 <= v85);
    bool v96 = (v95 | v94);
    if (v96)
    {
        return;
    }
    float v98 = (float)(v82);
    float v99 = (float)(v18);
    v116 = (0.5f + v99);
    v117 = (0.5f + v98);
    float v118 = (v116 + v116);
    float v119 = (v117 + v117);
    uint v120 = (v27 & 3u);
    uint v121 = (v120 << (2u & 31u));
    uint v122 = (76u + v121);
    float4 v123 = float4(t128.Load<float2>(v122), 0.0f, 0.0f);
    float v124 = v123.x;
    float v125 = v123.y;
    v126 = cb128[8u];
    float v127 = -(v118);
    float v128 = mad(v127, v125, 1.0f);
    float v129 = mad(v119, v124, -1.0f);
    uint v130 = (8u + v121);
    float4 v131 = t128.Load<float4>(v130);
    v132 = v131.x;
    v133 = v131.y;
    v134 = v131.z;
    v135 = v131.w;
    uint v136 = (24u + v121);
    float4 v137 = t128.Load<float4>(v136);
    v138 = v137.x;
    v139 = v137.y;
    v140 = v137.z;
    v141 = v137.w;
    uint v142 = (40u + v121);
    float4 v143 = float4(t128.Load<float3>(v142), 0.0f);
    v144 = v143.x;
    v145 = v143.y;
    v146 = v143.z;
    float v147 = mad(v135, v128, v138);
    float v148 = mad(v140, v128, v141);
    float v149 = mad(v145, v128, v146);
    v150 = mad(v134, v129, v147);
    v151 = mad(v139, v129, v148);
    v152 = mad(v144, v129, v149);
    float4 v153 = t9.Load(int3(asint(v82), asint(v18), 0));
    v154 = v153.x;
    uint4 v155 = t12.Load(int3(asint(v82), asint(v18), 0));
    v156 = v155.y;
    float4 v157 = t13.Load(int3(asint(v82), asint(v18), 0));
    float v158 = v157.w;
    float4 v159 = t18.Load(int3(asint(v82), asint(v18), 0));
    float v160 = v159.y;
    float v161 = v159.z;
    float v162 = v159.w;
    float4 v163 = t14.Load(int3(asint(v82), asint(v18), 0));
    v164 = v163.y;
    v165 = v163.z;
    v166 = v163.w;
    float4 v167 = t17.Load(int3(asint(v82), asint(v18), 0));
    v168 = v167.x;
    v169 = v167.y;
    float v170 = v167.z;
    float v171 = v167.w;
    float4 v172 = t19.Load(int3(asint(v82), asint(v18), 0));
    v173 = v172.x;
    v174 = v172.y;
    v175 = v172.z;
    v176 = v172.w;
    float v177 = (asfloat(0x437F0000u) * v158);
    float v178 = (asfloat(0x437F0000u) * v161);
    uint v179 = (uint)(v177);
    uint v180 = (uint)(v178);
    v181 = (31u & v179);
    uint v182 = Ubfe(1u, 7u, v179);
    v183 = (1u == v182);
    float v184 = (asfloat(0x437F0000u) * v160);
    float v185 = (asfloat(0x437F0000u) * v162);
    uint v186 = (uint)(v184);
    uint v187 = (v180 << (8u & 31u));
    uint v188 = (v187 | v186);
    uint v189 = (uint)(v185);
    uint v190 = (v189 << (16u & 31u));
    uint v191 = (v190 | v188);
    uint v192 = (4095u & v188);
    uint v193 = Ubfe(12u, 12u, v191);
    float v194 = (float)(v192);
    float v195 = (float)(v193);
    float v196 = mad(asfloat(0x3A000801u), v194, -1.0f);
    float v197 = mad(asfloat(0x3A000801u), v195, -1.0f);
    float v198 = abs(v196);
    float v199 = (1.0f - v198);
    bool v200 = (0.0f <= v196);
    bool v201 = (0.0f <= v197);
    float v202 = abs(v197);
    float v203 = (v199 - v202);
    float v204 = -(v203);
    float v205 = saturate(v204);
    uint v206 = asuint(v205);
    uint v207 = (v206 ^ 2147483648u);
    uint v208 = (v200 ? v207 : v206);
    uint v209 = (v201 ? v207 : v206);
    float v210 = asfloat(v208);
    float v211 = (v210 + v196);
    float v212 = asfloat(v209);
    float v213 = (v212 + v197);
    float v214 = (v213 * v213);
    float v215 = mad(v211, v211, v214);
    float v216 = mad(v203, v203, v215);
    uint v217 = (v27 & 12u);
    uint v218 = (308u + v217);
    float4 v219 = float4(t129.Load<float>(v218), 0.0f, 0.0f, 0.0f);
    float v220 = v219.x;
    float v221 = max(v216, asfloat(0x00800000u));
    float v222 = rsqrt(v221);
    v223 = (v211 * v222);
    v224 = (v213 * v222);
    float v225 = mad(v168, 2.0f, -1.0f);
    float v226 = mad(v168, asfloat(0x40B84A12u), asfloat(0xC0384A12u));
    v227 = (v222 * v203);
    float v228 = (asfloat(0x437F0000u) * v171);
    float v229 = abs(v225);
    float v230 = (v226 * v229);
    uint v231 = (uint)(v228);
    v232 = (v220 * v230);
    float v233 = (asfloat(0x437F0000u) * v170);
    uint v234 = (uint)(v233);
    uint v235 = (v231 << (8u & 31u));
    v236 = (v235 | v234);
    bool v237 = (0u != v181);
    if (v237)
    {
        bool v240 = (1u != v181);
        if (v240)
        {
            bool v243 = (2u != v181);
            if (v243)
            {
                bool v246 = (3u != v181);
                if (v246)
                {
                    bool v249 = (4u != v181);
                    if (v249)
                    {
                        bool v252 = (5u != v181);
                        if (v252)
                        {
                            bool v255 = (6u != v181);
                            if (v255)
                            {
                                bool v258 = (7u != v181);
                                if (v258)
                                {
                                    bool v261 = (8u != v181);
                                    if (v261)
                                    {
                                        bool v264 = (9u != v181);
                                        if (v264)
                                        {
                                            bool v267 = (10u != v181);
                                            if (v267)
                                            {
                                                bool v270 = (11u != v181);
                                                if (v270)
                                                {
                                                    bool v273 = (12u != v181);
                                                    if (v273)
                                                    {
                                                        bool v276 = (28u != v181);
                                                        if (v276)
                                                        {
                                                            bool v279 = (29u != v181);
                                                            if (v279)
                                                            {
                                                                bool v282 = (13u != v181);
                                                                if (v282)
                                                                {
                                                                    bool v285 = (14u != v181);
                                                                    if (v285)
                                                                    {
                                                                        bool v288 = (15u != v181);
                                                                        if (v288)
                                                                        {
                                                                            bool v291 = (16u != v181);
                                                                            if (v291)
                                                                            {
                                                                                bool v294 = (17u != v181);
                                                                                if (v294)
                                                                                {
                                                                                    bool v297 = (18u != v181);
                                                                                    if (v297)
                                                                                    {
                                                                                        bool v300 = (19u != v181);
                                                                                        if (v300)
                                                                                        {
                                                                                            bool v303 = (20u != v181);
                                                                                            if (v303)
                                                                                            {
                                                                                                bool v306 = (21u != v181);
                                                                                                if (v306)
                                                                                                {
                                                                                                    bool v309 = (22u != v181);
                                                                                                    if (v309)
                                                                                                    {
                                                                                                        bool v312 = (23u != v181);
                                                                                                        if (v312)
                                                                                                        {
                                                                                                            bool v315 = (24u != v181);
                                                                                                            uint v316 = (v315 ? 33280u : 32832u);
                                                                                                            bool v317 = (25u != v181);
                                                                                                            bool v318 = (27u == v181);
                                                                                                            bool v319 = (v317 & v315);
                                                                                                            uint v320 = (v318 ? 135184u : 0u);
                                                                                                            bool v321 = (26u != v181);
                                                                                                            uint v322 = (v321 ? v320 : 135168u);
                                                                                                            uint v323 = (v319 ? v322 : v316);
                                                                                                            v325 = v323;
                                                                                                        }
                                                                                                        else
                                                                                                        {
                                                                                                            v325 = 576u;
                                                                                                        }
                                                                                                    }
                                                                                                    else
                                                                                                    {
                                                                                                        v325 = 1570u;
                                                                                                    }
                                                                                                }
                                                                                                else
                                                                                                {
                                                                                                    v325 = 1058u;
                                                                                                }
                                                                                            }
                                                                                            else
                                                                                            {
                                                                                                v325 = 10u;
                                                                                            }
                                                                                        }
                                                                                        else
                                                                                        {
                                                                                            v325 = 44u;
                                                                                        }
                                                                                    }
                                                                                    else
                                                                                    {
                                                                                        v325 = 12u;
                                                                                    }
                                                                                }
                                                                                else
                                                                                {
                                                                                    v325 = 4097u;
                                                                                }
                                                                            }
                                                                            else
                                                                            {
                                                                                v325 = 3u;
                                                                            }
                                                                        }
                                                                        else
                                                                        {
                                                                            v325 = 98305u;
                                                                        }
                                                                    }
                                                                    else
                                                                    {
                                                                        v325 = 32769u;
                                                                    }
                                                                }
                                                                else
                                                                {
                                                                    v325 = 5u;
                                                                }
                                                            }
                                                            else
                                                            {
                                                                v325 = 8224u;
                                                            }
                                                        }
                                                        else
                                                        {
                                                            v325 = 262144u;
                                                        }
                                                    }
                                                    else
                                                    {
                                                        v325 = 98304u;
                                                    }
                                                }
                                                else
                                                {
                                                    v325 = 32768u;
                                                }
                                            }
                                            else
                                            {
                                                v325 = 16384u;
                                            }
                                        }
                                        else
                                        {
                                            v325 = 512u;
                                        }
                                    }
                                    else
                                    {
                                        v325 = 4096u;
                                    }
                                }
                                else
                                {
                                    v325 = 8u;
                                }
                            }
                            else
                            {
                                v325 = 128u;
                            }
                        }
                        else
                        {
                            v325 = 16u;
                        }
                    }
                    else
                    {
                        v325 = 64u;
                    }
                }
                else
                {
                    v325 = 2u;
                }
            }
            else
            {
                v325 = 4u;
            }
        }
        else
        {
            v325 = 1u;
        }
    }
    else
    {
        v325 = 0u;
    }
    v326 = v126.z;
    uint v327 = (v326 << (2u & 31u));
    uint v328 = (v327 ^ 4294967295u);
    uint v329 = asuint(v154);
    uint v330 = (4u & v328);
    uint v331 = (2147483647u & v329);
    v332 = asuint(v166);
    v333 = asuint(v175);
    v334 = asuint(v176);
    float v335 = (float)(asint(v82));
    v336 = (v90 + -1.0f);
    v337 = (v91 + -1.0f);
    float v338 = (float)(asint(v18));
    v339 = (v330 + 4u);
    bool v340 = (v335 == v336);
    float v341 = (v335 + 0.5f);
    float v342 = (v341 * 2.0f);
    v343 = (v340 ? 4294967295u : 1u);
    bool v344 = (v338 == v337);
    float v345 = (v338 + 0.5f);
    v346 = (v344 ? 4294967295u : 1u);
    float v347 = mad(v342, v92, -1.0f);
    float v348 = mad(v345, asfloat(0xC0000000u), -0.0f);
    float v349 = mad(v348, v93, 1.0f);
    v350 = (v343 != v346);
    v351 = (v133 + 1.0f);
    float v352 = (float)(asint(v343));
    float v353 = (v352 * 2.0f);
    float v354 = asfloat(v331);
    float v355 = (v351 - v354);
    float v356 = (float)(asint(v346));
    float v357 = mad(v135, v349, v138);
    float v358 = mad(v145, v349, v146);
    float v359 = mad(v353, v92, v347);
    float v360 = rcp(v355);
    float v361 = mad(v140, v349, v141);
    float v362 = mad(v356, asfloat(0xC0000000u), -0.0f);
    float v363 = mad(v362, v93, v349);
    v364 = mad(v134, v359, v357);
    v365 = mad(v144, v359, v358);
    v366 = mad(v139, v359, v361);
    float v367 = mad(v135, v363, v138);
    float v368 = mad(v145, v363, v146);
    float v369 = mad(v140, v363, v141);
    float v370 = (v132 * v360);
    v371 = (v132 == 0.0f);
    v372 = (v371 ? 0.0f : v370);
    v373 = asuint(v372);
    v374 = (1.0f - v169);
    v375 = mad(v134, v347, v367);
    v376 = mad(v144, v347, v368);
    v377 = mad(v139, v347, v369);
    v378 = (v372 * v150);
    v379 = (v372 * v152);
    v380 = (v372 * v151);
    v381 = (128u & v325);
    if (v371)
    {
        v416 = 0.0f;
        v417 = 0.0f;
    }
    else
    {
        uint v383 = asuint((int)(v337));
        uint v384 = asuint((int)(v336));
        uint v385 = asuint(min(asint(v18), 0));
        uint v386 = asuint(max(asint(v18), 0));
        uint v387 = asuint(min(asint(v386), asint(v383)));
        uint v388 = asuint(max(asint(v385), asint(v387)));
        uint v389 = asuint(min(asint(v82), 0));
        uint v390 = asuint(max(asint(v82), 0));
        uint v391 = asuint(min(asint(v390), asint(v384)));
        uint v392 = asuint(max(asint(v389), asint(v391)));
        uint v393 = (v343 + v82);
        uint v394 = asuint(min(asint(v393), 0));
        uint v395 = asuint(max(asint(v393), 0));
        uint v396 = asuint(min(asint(v395), asint(v384)));
        uint v397 = asuint(max(asint(v394), asint(v396)));
        uint v398 = (v346 + v18);
        uint v399 = asuint(min(asint(v398), 0));
        uint v400 = asuint(max(asint(v398), 0));
        uint v401 = asuint(min(asint(v400), asint(v383)));
        uint v402 = asuint(max(asint(v399), asint(v401)));
        float4 v403 = t9.Load(int3(asint(v397), asint(v388), 0));
        float v404 = v403.x;
        float4 v405 = t9.Load(int3(asint(v392), asint(v402), 0));
        float v406 = v405.x;
        float v407 = abs(v404);
        float v408 = (v351 - v407);
        float v409 = abs(v406);
        float v410 = (v351 - v409);
        float v411 = rcp(v408);
        float v412 = rcp(v410);
        float v413 = (v132 * v411);
        float v414 = (v132 * v412);
        v416 = v413;
        v417 = v414;
    }
    float v418 = -(v379);
    float v419 = mad(v365, v416, v418);
    float v420 = -(v378);
    float v421 = mad(v364, v416, v420);
    float v422 = -(v380);
    float v423 = mad(v366, v416, v422);
    float v424 = mad(v375, v417, v420);
    float v425 = mad(v376, v417, v418);
    float v426 = mad(v377, v417, v422);
    float v427 = (v424 * v419);
    float v428 = (v425 * v423);
    float v429 = -(v427);
    float v430 = mad(v425, v421, v429);
    float v431 = (v426 * v421);
    float v432 = -(v428);
    float v433 = mad(v426, v419, v432);
    float v434 = (v430 * v430);
    float v435 = -(v431);
    float v436 = mad(v424, v423, v435);
    float v437 = mad(v433, v433, v434);
    float v438 = mad(v436, v436, v437);
    float v439 = rsqrt(v438);
    float v440 = (v350 ? -1.0f : 1.0f);
    float v441 = (v439 * v440);
    float v442 = (v441 * v430);
    float v443 = (v441 * v433);
    float v444 = (v441 * v436);
    float v445 = (v442 * v442);
    float v446 = mad(v443, v443, v445);
    float v447 = mad(v444, v444, v446);
    v448 = rsqrt(v447);
    uint v449 = (7u & v156);
    v450 = (4u == v449);
    float v451 = (v443 * v448);
    bool v452 = (v443 == 0.0f);
    v453 = (v452 ? 0.0f : v451);
    float v454 = (v442 * v448);
    bool v455 = (v442 == 0.0f);
    v456 = (v455 ? 0.0f : v454);
    float v457 = (v444 * v448);
    bool v458 = (v444 == 0.0f);
    v459 = (v458 ? 0.0f : v457);
    v460 = (0u == v381);
    if (v460)
    {
        v463 = asuint(v165);
        v464 = asuint(v448);
        uint v465 = (9216u & v325);
        v466 = (0u == v465);
        if (v466)
        {
            uint v470 = (5u & v325);
            bool v471 = (5u == v470);
            v472 = (v471 ? 0u : v470);
            v473 = (v471 ? v325 : v464);
            if (v471)
            {
                v583 = v472;
                v584 = v463;
                v585 = v473;
            }
            else
            {
                uint v475 = (32769u & v325);
                bool v476 = (32769u == v475);
                v477 = (v476 ? 0u : v475);
                v478 = (v476 ? v325 : v473);
                if (v476)
                {
                    v583 = v477;
                    v584 = v463;
                    v585 = v478;
                }
                else
                {
                    uint v480 = (3u & v325);
                    bool v481 = (3u == v480);
                    v482 = (v481 ? 0u : v480);
                    v483 = (v481 ? v325 : v478);
                    if (v481)
                    {
                        v583 = v482;
                        v584 = v463;
                        v585 = v483;
                    }
                    else
                    {
                        uint v485 = (4097u & v325);
                        bool v486 = (4097u == v485);
                        v487 = (v486 ? 0u : v485);
                        v488 = (v486 ? v325 : v483);
                        if (v486)
                        {
                            v583 = v487;
                            v584 = v463;
                            v585 = v488;
                        }
                        else
                        {
                            uint v490 = (12u & v325);
                            bool v491 = (12u == v490);
                            uint v492 = (16u | v325);
                            v493 = (0.0f < v166);
                            uint v494 = (v493 ? v492 : v325);
                            v495 = (v491 ? v494 : v488);
                            if (v491)
                            {
                                v575 = v463;
                                v576 = v332;
                                v577 = v495;
                            }
                            else
                            {
                                uint v497 = (10u & v325);
                                bool v498 = (10u == v497);
                                uint v499 = (16u | v325);
                                uint v500 = (v493 ? v499 : v325);
                                v501 = (v498 ? v500 : v495);
                                if (v498)
                                {
                                    v575 = v463;
                                    v576 = v332;
                                    v577 = v501;
                                }
                                else
                                {
                                    v503 = (32832u & v325);
                                    bool v504 = (32832u != v503);
                                    if (v504)
                                    {
                                        v507 = (4096u & v325);
                                        v508 = (0u == v507);
                                        if (v508)
                                        {
                                            v511 = (16u & v325);
                                            v512 = (0u == v511);
                                            if (v512)
                                            {
                                                v515 = (16896u & v325);
                                                bool v516 = (0u == v515);
                                                if (v516)
                                                {
                                                    uint v519 = (1u & v325);
                                                    bool v520 = (0u == v519);
                                                    bool v521 = (0u != v325);
                                                    uint v522 = (16u | v325);
                                                    uint v523 = (v520 ? v522 : v515);
                                                    bool v524 = (v521 & v520);
                                                    bool v525 = (v493 & v524);
                                                    bool v526 = (v520 & v525);
                                                    uint v527 = (v526 ? v523 : v325);
                                                    uint v528 = (v526 ? v332 : 0u);
                                                    v530 = v528;
                                                    v531 = v523;
                                                    v532 = v527;
                                                }
                                                else
                                                {
                                                    v530 = 0u;
                                                    v531 = v515;
                                                    v532 = v325;
                                                }
                                                v534 = v530;
                                                v535 = v531;
                                                v536 = v532;
                                            }
                                            else
                                            {
                                                v534 = v511;
                                                v535 = v503;
                                                v536 = v325;
                                            }
                                            if (v512)
                                            {
                                                v548 = v534;
                                                v549 = v536;
                                            }
                                            else
                                            {
                                                bool v538 = (27u == v181);
                                                float v539 = (asfloat(0x437F0000u) * v166);
                                                uint v540 = (uint)(v539);
                                                uint v541 = Ubfe(4u, 4u, v540);
                                                float v542 = (float)(v541);
                                                float v543 = (asfloat(0x3D888889u) * v542);
                                                float v544 = (v538 ? v543 : v166);
                                                uint v545 = asuint(v544);
                                                v548 = v545;
                                                v549 = v325;
                                            }
                                            v551 = v548;
                                            v552 = v535;
                                            v553 = v549;
                                        }
                                        else
                                        {
                                            v551 = v507;
                                            v552 = v503;
                                            v553 = v325;
                                        }
                                        if (v508)
                                        {
                                            v569 = v551;
                                            v570 = v552;
                                            v571 = v553;
                                        }
                                        else
                                        {
                                            uint v555 = (131072u & v325);
                                            uint v556 = (16u & v325);
                                            bool v557 = (0u == v555);
                                            bool v558 = (0u == v556);
                                            bool v559 = (v558 | v557);
                                            float v560 = (asfloat(0x437F0000u) * v166);
                                            uint v561 = (uint)(v560);
                                            uint v562 = Ubfe(4u, 4u, v561);
                                            float v563 = (float)(v562);
                                            float v564 = (asfloat(0x3D888889u) * v563);
                                            float v565 = (v559 ? 0.0f : v564);
                                            uint v566 = asuint(v565);
                                            v569 = v566;
                                            v570 = v556;
                                            v571 = v325;
                                        }
                                    }
                                    else
                                    {
                                        v569 = 0u;
                                        v570 = v503;
                                        v571 = v325;
                                    }
                                    v575 = v570;
                                    v576 = v569;
                                    v577 = v571;
                                }
                            }
                            v583 = v576;
                            v584 = v575;
                            v585 = v577;
                        }
                    }
                }
            }
            v587 = v583;
            v588 = v584;
            v589 = v583;
            v590 = v585;
        }
        else
        {
            uint v468 = asuint(v164);
            v587 = v468;
            v588 = v463;
            v589 = v332;
            v590 = v464;
        }
        if (v466)
        {
            v1023 = v232;
            v1024 = v224;
            v1025 = v227;
            v1026 = v223;
            v1027 = v333;
            v1028 = v334;
            v1029 = v374;
            v1030 = v589;
            v1031 = v590;
            v1032 = 0u;
        }
        else
        {
            float v592 = (float)(v82);
            float v593 = (float)(v18);
            v598 = asuint(v173);
            float v599 = mad(v90, v593, v592);
            uint v600 = (uint)(v599);
            uint v601 = (v600 >> (5u & 31u));
            uint v602 = (v600 & 31u);
            uint v603 = (1u << (v602 & 31u));
            float4 v604 = t10[v601];
            float v605 = v604.x;
            float4 v606 = t15.Load(int3(asint(v82), asint(v18), 0));
            uint v607 = asuint(v605);
            float v608 = v606.x;
            float v609 = v606.y;
            v610 = v606.z;
            float v611 = v606.w;
            v612 = (v603 & v607);
            float v613 = (asfloat(0x437F0000u) * v609);
            float v614 = (asfloat(0x437F0000u) * v608);
            float v615 = (asfloat(0x437F0000u) * v610);
            uint v616 = (8192u & v325);
            uint v617 = (uint)(v613);
            uint v618 = (uint)(v614);
            uint v619 = (v617 << (8u & 31u));
            uint v620 = (v619 | v618);
            uint v621 = (uint)(v615);
            uint v622 = (v621 << (16u & 31u));
            uint v623 = (v622 | v620);
            uint v624 = (4095u & v620);
            uint v625 = Ubfe(12u, 12u, v623);
            float v626 = (float)(v624);
            float v627 = (float)(v625);
            float v628 = mad(asfloat(0x3A000801u), v626, -1.0f);
            float v629 = mad(asfloat(0x3A000801u), v627, -1.0f);
            float v630 = abs(v628);
            float v631 = (1.0f - v630);
            bool v632 = (0.0f <= v629);
            float v633 = abs(v629);
            float v634 = (v631 - v633);
            float v635 = -(v634);
            float v636 = saturate(v635);
            uint v637 = asuint(v636);
            uint v638 = (v637 ^ 2147483648u);
            uint v639 = (v632 ? v638 : v637);
            bool v640 = (0.0f <= v628);
            float v641 = asfloat(v639);
            float v642 = (v641 + v629);
            uint v643 = (v640 ? v638 : v637);
            float v644 = asfloat(v643);
            v645 = (v644 + v628);
            float v646 = (v642 * v642);
            float v647 = mad(v645, v645, v646);
            float v648 = mad(v634, v634, v647);
            v649 = rsqrt(v648);
            v650 = (1.0f - v611);
            v651 = asuint(v650);
            float v652 = (v649 * v634);
            bool v653 = (v634 == 0.0f);
            v654 = (v653 ? 0.0f : v652);
            float v655 = (v642 * v649);
            bool v656 = (v642 == 0.0f);
            v657 = (v656 ? 0.0f : v655);
            float v658 = (v645 * v649);
            bool v659 = (v645 == 0.0f);
            v660 = (v659 ? 0.0f : v658);
            v661 = (0u == v616);
            if (v661)
            {
                v667 = Ubfe(1u, 10u, v325);
                bool v668 = (1u == v667);
                if (v668)
                {
                    float v673 = (asfloat(0x437F0000u) * v173);
                    float v674 = (asfloat(0x437F0000u) * v174);
                    uint v675 = (uint)(v673);
                    v676 = (uint)(v674);
                    uint v677 = (v676 << (8u & 31u));
                    uint v678 = (v677 & 1792u);
                    v679 = (v678 | v675);
                    v680 = (2047u != v679);
                    if (v680)
                    {
                        uint v685 = (v679 << (5u & 31u));
                        uint v686 = (v27 >> (16u & 31u));
                        uint v687 = (v686 & 12u);
                        uint v688 = (v685 + v687);
                        uint v689 = min(v688, 2147483584u);
                        float4 v690 = float4(t6.Load<float3>(v689), 0.0f);
                        float v691 = v690.x;
                        float v692 = v690.y;
                        float v693 = v690.z;
                        uint v694 = (v685 + 12u);
                        uint v695 = (v694 + v687);
                        uint v696 = min(v695, 2147483584u);
                        float4 v697 = float4(t6.Load<float3>(v696), 0.0f);
                        v698 = v697.x;
                        v699 = v697.y;
                        v700 = v697.z;
                        float v701 = (v692 * v699);
                        float v702 = mad(v691, v698, v701);
                        float v703 = mad(v693, v700, v702);
                        float v704 = -(v703);
                        float v705 = mad(v699, v704, v692);
                        float v706 = mad(v698, v704, v691);
                        float v707 = mad(v700, v704, v693);
                        float v708 = (v705 * v705);
                        float v709 = mad(v706, v706, v708);
                        float v710 = mad(v707, v707, v709);
                        float v711 = max(v710, asfloat(0x00800000u));
                        float v712 = rsqrt(v711);
                        v713 = (v706 * v712);
                        v714 = asuint(v713);
                        v715 = (v705 * v712);
                        v716 = (v707 * v712);
                        float v717 = (v700 * v691);
                        float v718 = (v699 * v693);
                        float v719 = -(v717);
                        v720 = mad(v698, v693, v719);
                        float v721 = -(v718);
                        float v722 = mad(v700, v692, v721);
                        float v723 = (v698 * v692);
                        float v724 = (v720 * v720);
                        float v725 = -(v723);
                        float v726 = mad(v699, v691, v725);
                        float v727 = mad(v722, v722, v724);
                        float v728 = mad(v726, v726, v727);
                        float v729 = max(v728, asfloat(0x00800000u));
                        float v730 = rsqrt(v729);
                        v731 = (v722 * v730);
                        v732 = (v720 * v730);
                        v733 = (v726 * v730);
                        bool v734 = (1.0f > v175);
                        if (v734)
                        {
                            uint4 v740 = cb131[3u];
                            uint v741 = v740.z;
                            uint v742 = v740.w;
                            float v743 = (1.0f - v175);
                            float v744 = asfloat(v742);
                            float v745 = asfloat(v587);
                            float v746 = (v744 * v745);
                            float v747 = asfloat(v588);
                            float v748 = (v744 * v747);
                            float4 v751 = t11.SampleLevel(s0, float2(v746, v748), 0.0f);
                            float v752 = v751.x;
                            float v753 = v751.y;
                            float v754 = mad(v753, 2.0f, -1.0f);
                            float v755 = mad(v752, 2.0f, -1.0f);
                            float v756 = asfloat(v741);
                            float v757 = (v756 * v754);
                            float v758 = (v756 * v755);
                            float v759 = (v757 * v732);
                            float v760 = (v757 * v731);
                            float v761 = (v757 * v733);
                            float v762 = mad(v758, v715, v759);
                            float v763 = mad(v758, v713, v760);
                            float v764 = mad(v758, v716, v761);
                            float v765 = mad(v762, v743, v224);
                            uint v766 = asuint(v765);
                            float v767 = mad(v763, v743, v223);
                            float v768 = mad(v764, v743, v227);
                            float v769 = (v765 * v765);
                            float v770 = mad(v767, v767, v769);
                            float v771 = mad(v768, v768, v770);
                            float v772 = max(v771, asfloat(0x00800000u));
                            float v773 = rsqrt(v772);
                            float v774 = (v767 * v773);
                            float v775 = (v765 * v773);
                            float v776 = (v768 * v773);
                            v778 = v716;
                            v779 = v714;
                            v780 = v715;
                            v781 = v776;
                            v782 = v698;
                            v783 = v699;
                            v784 = v700;
                            v785 = v733;
                            v786 = v732;
                            v787 = v731;
                            v788 = v775;
                            v789 = v774;
                            v790 = v766;
                        }
                        else
                        {
                            uint v736 = asuint(v720);
                            v778 = v716;
                            v779 = v714;
                            v780 = v715;
                            v781 = v227;
                            v782 = v698;
                            v783 = v699;
                            v784 = v700;
                            v785 = v733;
                            v786 = v732;
                            v787 = v731;
                            v788 = v224;
                            v789 = v223;
                            v790 = v736;
                        }
                    }
                    else
                    {
                        v778 = 0.0f;
                        v779 = 1065353216u;
                        v780 = 0.0f;
                        v781 = v227;
                        v782 = 0.0f;
                        v783 = 0.0f;
                        v784 = 1.0f;
                        v785 = 0.0f;
                        v786 = 1.0f;
                        v787 = 0.0f;
                        v788 = v224;
                        v789 = v223;
                        v790 = 0u;
                    }
                    uint v791 = (8u & v676);
                    bool v792 = (0u == v791);
                    float v793 = (v660 - v789);
                    float v794 = (v657 - v788);
                    float v795 = (v654 - v781);
                    v796 = (v792 ? v175 : 0.0f);
                    bool v797 = (asfloat(0x3CA0A0A1u) < v796);
                    float v798 = mad(v793, v650, v789);
                    float v799 = mad(v794, v650, v788);
                    float v800 = mad(v795, v650, v781);
                    float v801 = (v799 * v799);
                    float v802 = mad(v798, v798, v801);
                    float v803 = mad(v800, v800, v802);
                    float v804 = max(v803, asfloat(0x00800000u));
                    float v805 = rsqrt(v804);
                    v806 = (v805 * v798);
                    v807 = (v805 * v799);
                    v808 = (v805 * v800);
                    bool v809 = (v680 & v797);
                    bool v810 = (v809 != true);
                    if (v810)
                    {
                        uint v893 = (1u | v325);
                        v895 = v679;
                        v896 = v779;
                        v897 = v780;
                        v898 = v893;
                        v899 = v223;
                        v900 = v224;
                        v901 = v227;
                    }
                    else
                    {
                        float v812 = asfloat(v588);
                        float v813 = mad(v812, 2.0f, -1.0f);
                        float v814 = asfloat(v587);
                        float v815 = mad(v814, 2.0f, -1.0f);
                        uint4 v816 = cb131[5u];
                        uint v817 = v816.x;
                        uint v818 = v816.y;
                        uint v819 = v816.z;
                        float v820 = (v813 * v813);
                        float v821 = (v780 * v815);
                        float v822 = asfloat(v779);
                        float v823 = (v822 * v815);
                        float v824 = (v778 * v815);
                        float v825 = mad(v815, v815, v820);
                        float v826 = mad(v786, v813, v821);
                        float v827 = mad(v787, v813, v823);
                        float v828 = mad(v785, v813, v824);
                        float v829 = sqrt(v825);
                        float v830 = (v826 * v826);
                        float v831 = mad(v827, v827, v830);
                        float v832 = asfloat(v817);
                        float v833 = (v832 * v829);
                        float v834 = saturate(v833);
                        float v835 = mad(v828, v828, v831);
                        float v836 = log2(v834);
                        float v837 = rsqrt(v835);
                        float v838 = asfloat(v819);
                        float v839 = (v838 * v836);
                        bool v840 = (v838 == 0.0f);
                        float v841 = (v840 ? 0.0f : v839);
                        float v842 = -(v826);
                        float v843 = -(v783);
                        float v844 = mad(v842, v837, v843);
                        float v845 = exp2(v841);
                        float v846 = -(v827);
                        float v847 = -(v782);
                        float v848 = mad(v846, v837, v847);
                        float v849 = -(v828);
                        float v850 = -(v784);
                        float v851 = mad(v849, v837, v850);
                        float v852 = asfloat(v818);
                        float v853 = (v852 * v844);
                        float v854 = mad(v852, v844, v783);
                        float v855 = (v852 * v848);
                        float v856 = mad(v852, v848, v782);
                        float v857 = mad(v852, v851, v784);
                        float v858 = -(v845);
                        float v859 = mad(v858, v853, v854);
                        float v860 = (v852 * v851);
                        float v861 = mad(v858, v855, v856);
                        float v862 = (v859 * v859);
                        float v863 = mad(v858, v860, v857);
                        float v864 = mad(v861, v861, v862);
                        float v865 = mad(v863, v863, v864);
                        float v866 = rsqrt(v865);
                        float v867 = -(v224);
                        float v868 = mad(v859, v866, v867);
                        float v869 = -(v223);
                        float v870 = mad(v861, v866, v869);
                        float v871 = -(v227);
                        float v872 = mad(v863, v866, v871);
                        float v873 = mad(v868, v796, v224);
                        float v874 = mad(v870, v796, v223);
                        float v875 = (v873 * v873);
                        float v876 = mad(v872, v796, v227);
                        uint v877 = asuint(v876);
                        float v878 = mad(v874, v874, v875);
                        float v879 = mad(v876, v876, v878);
                        float v880 = rsqrt(v879);
                        uint v881 = asuint(v880);
                        float v882 = (v873 * v880);
                        bool v883 = (v873 == 0.0f);
                        float v884 = (v883 ? 0.0f : v882);
                        float v885 = (v874 * v880);
                        bool v886 = (v874 == 0.0f);
                        float v887 = (v886 ? 0.0f : v885);
                        float v888 = (v876 * v880);
                        bool v889 = (v876 == 0.0f);
                        float v890 = (v889 ? 0.0f : v888);
                        uint v891 = (2053u | v325);
                        v895 = v877;
                        v896 = v881;
                        v897 = v874;
                        v898 = v891;
                        v899 = v887;
                        v900 = v884;
                        v901 = v890;
                    }
                    float v902 = (asfloat(0x437F0000u) * v168);
                    uint v903 = (uint)(v902);
                    float v904 = (1.0f - v166);
                    uint v905 = Ubfe(1u, 6u, v903);
                    v907 = 0.0f;
                    v908 = v895;
                    v909 = v896;
                    v910 = v904;
                    v911 = v897;
                    v912 = v808;
                    v913 = v806;
                    v914 = v807;
                    v915 = v905;
                    v916 = v898;
                    v917 = v651;
                    v918 = v899;
                    v919 = v900;
                    v920 = v901;
                    v921 = v790;
                }
                else
                {
                    v907 = v232;
                    v908 = v598;
                    v909 = v667;
                    v910 = v374;
                    v911 = v168;
                    v912 = v654;
                    v913 = v660;
                    v914 = v657;
                    v915 = 0u;
                    v916 = v325;
                    v917 = 0u;
                    v918 = v223;
                    v919 = v224;
                    v920 = v227;
                    v921 = 0u;
                }
                v923 = v907;
                v924 = v908;
                v925 = v909;
                v926 = v910;
                v927 = v911;
                v928 = v912;
                v929 = 0u;
                v930 = v913;
                v931 = v914;
                v932 = v915;
                v933 = v916;
                v934 = v917;
                v935 = v918;
                v936 = v919;
                v937 = v920;
                v938 = v921;
            }
            else
            {
                uint v663 = asuint(v610);
                uint v664 = asuint(v645);
                uint v665 = asuint(v649);
                v923 = v232;
                v924 = v598;
                v925 = v334;
                v926 = v374;
                v927 = v168;
                v928 = v654;
                v929 = v651;
                v930 = v660;
                v931 = v657;
                v932 = v664;
                v933 = v665;
                v934 = v663;
                v935 = 0.0f;
                v936 = 0.0f;
                v937 = 0.0f;
                v938 = 0u;
            }
            if (v661)
            {
                v978 = v923;
                v979 = v926;
                v980 = v928;
                v981 = v929;
                v982 = v930;
                v983 = v931;
                v984 = v932;
                v985 = v933;
                v986 = v934;
                v987 = v935;
                v988 = v936;
                v989 = v937;
            }
            else
            {
                float v940 = asfloat(v924);
                float v941 = (asfloat(0x437F0000u) * v940);
                v942 = (0u != v612);
                uint v943 = (uint)(v941);
                uint v944 = (v943 & 128u);
                uint v945 = (v944 | v612);
                bool v946 = (0u != v945);
                float v947 = (asfloat(0x437F0000u) * v927);
                uint v948 = (uint)(v947);
                uint v949 = Ubfe(1u, 6u, v948);
                v950 = (v946 ? v949 : 0u);
                if (v942)
                {
                    uint v953 = (v942 ? v929 : 0u);
                    float v954 = (v931 - v224);
                    float v955 = (v930 - v223);
                    float v956 = (v928 - v227);
                    float v957 = asfloat(v953);
                    float v958 = mad(v957, v954, v224);
                    float v959 = mad(v957, v955, v223);
                    float v960 = mad(v957, v956, v227);
                    float v961 = (v958 * v958);
                    float v962 = mad(v959, v959, v961);
                    float v963 = mad(v960, v960, v962);
                    float v964 = max(v963, asfloat(0x00800000u));
                    float v965 = rsqrt(v964);
                    float v966 = (v965 * v959);
                    float v967 = (v965 * v958);
                    float v968 = (v965 * v960);
                    v970 = v968;
                    v971 = v966;
                    v972 = v967;
                    v973 = v929;
                }
                else
                {
                    v970 = v928;
                    v971 = v930;
                    v972 = v931;
                    v973 = 0u;
                }
                uint v974 = (16u | v325);
                float v975 = (1.0f - v166);
                v978 = 0.0f;
                v979 = v975;
                v980 = v970;
                v981 = v925;
                v982 = v971;
                v983 = v972;
                v984 = v950;
                v985 = v974;
                v986 = v973;
                v987 = v223;
                v988 = v224;
                v989 = v227;
            }
            v990 = (1024u & v985);
            uint v991 = (v990 | v612);
            bool v992 = (0u != v991);
            if (v992)
            {
                float v995 = (1.0f - v166);
                bool v996 = (0u != v990);
                v997 = (v996 ? v995 : v979);
                bool v998 = (0u != v984);
                if (v998)
                {
                    float v1001 = (v983 - v988);
                    float v1002 = (v982 - v987);
                    float v1003 = (v980 - v989);
                    float v1004 = asfloat(v986);
                    float v1005 = mad(v1004, v1001, v988);
                    float v1006 = mad(v1004, v1002, v987);
                    float v1007 = mad(v1004, v1003, v989);
                    float v1008 = (v1005 * v1005);
                    float v1009 = mad(v1006, v1006, v1008);
                    float v1010 = mad(v1007, v1007, v1009);
                    float v1011 = max(v1010, asfloat(0x00800000u));
                    float v1012 = rsqrt(v1011);
                    float v1013 = (v1012 * v1006);
                    float v1014 = (v1012 * v1005);
                    float v1015 = (v1012 * v1007);
                    v1017 = v997;
                    v1018 = v1013;
                    v1019 = v1014;
                    v1020 = v1015;
                }
                else
                {
                    v1017 = v997;
                    v1018 = v987;
                    v1019 = v988;
                    v1020 = v989;
                }
            }
            else
            {
                v1017 = v979;
                v1018 = v987;
                v1019 = v988;
                v1020 = v989;
            }
            v1023 = v978;
            v1024 = v1019;
            v1025 = v1020;
            v1026 = v1018;
            v1027 = v990;
            v1028 = v925;
            v1029 = v1017;
            v1030 = v981;
            v1031 = v985;
            v1032 = v938;
        }
        v1034 = v1023;
        v1035 = v1024;
        v1036 = v1025;
        v1037 = v1026;
        v1038 = 0.0f;
        v1039 = 1.0f;
        v1040 = 0.0f;
        v1041 = v1031;
        v1042 = v1027;
        v1043 = v1028;
        v1044 = v1029;
        v1045 = v1030;
        v1046 = v1032;
    }
    else
    {
        v1034 = v232;
        v1035 = v224;
        v1036 = v227;
        v1037 = v223;
        v1038 = v164;
        v1039 = v165;
        v1040 = v166;
        v1041 = v325;
        v1042 = v333;
        v1043 = v334;
        v1044 = v374;
        v1045 = v332;
        v1046 = 0u;
    }
    if (v460)
    {
        v1078 = v1038;
        v1079 = v1039;
        v1080 = v1040;
    }
    else
    {
        float v1048 = asfloat(v1042);
        float v1049 = mad(v1048, 2.0f, -1.0f);
        float v1050 = asfloat(v1043);
        float v1051 = mad(v1050, 2.0f, -1.0f);
        float v1052 = abs(v1049);
        float v1053 = (1.0f - v1052);
        bool v1054 = (0.0f <= v1051);
        float v1055 = abs(v1051);
        float v1056 = (v1053 - v1055);
        float v1057 = -(v1056);
        float v1058 = saturate(v1057);
        uint v1059 = asuint(v1058);
        uint v1060 = (v1059 ^ 2147483648u);
        uint v1061 = (v1054 ? v1060 : v1059);
        bool v1062 = (0.0f <= v1049);
        float v1063 = asfloat(v1061);
        float v1064 = (v1063 + v1051);
        uint v1065 = (v1062 ? v1060 : v1059);
        float v1066 = asfloat(v1065);
        float v1067 = (v1066 + v1049);
        float v1068 = (v1064 * v1064);
        float v1069 = mad(v1067, v1067, v1068);
        float v1070 = mad(v1056, v1056, v1069);
        float v1071 = max(v1070, asfloat(0x00800000u));
        float v1072 = rsqrt(v1071);
        float v1073 = (v1067 * v1072);
        float v1074 = (v1064 * v1072);
        float v1075 = (v1072 * v1056);
        v1078 = v1074;
        v1079 = v1075;
        v1080 = v1073;
    }
    v1081 = QuadReadAcrossX(v373);
    v1082 = QuadReadAcrossY(v373);
    v1083 = QuadReadAcrossDiagonal(v373);
    v1084 = (v74 & 65535u);
    v1085 = (v74 >> (16u & 31u));
    bool v1086 = (v1084 > v1085);
    if (v1086)
    {
        return;
    }
    uint v1088 = (7u & v156);
    uint v1092 = (v13 << (1u & 31u));
    uint v1093 = (v14 << (3u & 31u));
    uint v1103 = (128u & v1041);
    bool v1104 = (1.0f > v1044);
    float v1105 = asfloat(v1045);
    float v1106 = (v1044 * v1105);
    float v1107 = saturate(v1106);
    uint v1108 = asuint(v1107);
    uint v1109 = Ubfe(1u, 10u, v1041);
    bool v1110 = (0u == v1103);
    uint v1111 = (522239u & v1041);
    bool v1112 = (5u == v1088);
    bool v1113 = (1u == v1109);
    uint v1114 = (160u & v1041);
    uint v1115 = Ubfe(1u, 4u, v1041);
    float v1116 = asfloat(v1081);
    v1117 = rcp(v1116);
    uint v1118 = (3u & v156);
    bool v1119 = (v1113 & v1104);
    uint v1120 = (v1119 ? v1111 : v1041);
    bool v1121 = (1u == v1115);
    bool v1122 = (0u == v1114);
    float v1123 = asfloat(v1082);
    v1124 = rcp(v1123);
    v1125 = (0u == v1118);
    uint v1126 = (3104u & v1120);
    uint v1127 = (v1120 >> (10u & 31u));
    uint v1128 = (v1120 >> (7u & 31u));
    uint v1129 = (v1120 >> (4u & 31u));
    bool v1130 = (512u == v1120);
    bool v1131 = (v1112 | v1110);
    v1132 = (v1131 ? v1035 : v1078);
    v1133 = (v1131 ? v1036 : v1079);
    float v1134 = asfloat(v1083);
    v1135 = rcp(v1134);
    uint v1136 = (v1121 ? v1108 : 0u);
    v1137 = (2u == v1088);
    v1138 = (5u != v1088);
    v1139 = (0u == v1126);
    v1140 = rcp(v372);
    uint v1141 = (v1122 ? v1136 : v1045);
    uint v1142 = (v1129 | v1128);
    uint v1143 = (v1142 | v1127);
    uint4 v1144 = cb128[5u];
    v1145 = v1144.x;
    v1146 = v1144.y;
    v1147 = v1144.z;
    uint4 v1148 = cb128[6u];
    v1149 = v1148.x;
    uint4 v1150 = cb128[7u];
    v1151 = v1150.z;
    v1152 = v1150.w;
    float v1153 = asfloat(v1141);
    v1154 = (0.0f < v1153);
    v1155 = (v1131 ? v1037 : v1080);
    uint v1156 = (3u & v156);
    v1157 = (1u == v1156);
    uint v1158 = Ubfe(1u, 10u, v1120);
    v1159 = Ubfe(1u, 7u, v1120);
    uint4 v1160 = cb128[33u];
    v1161 = v1160.z;
    v1162 = v1160.w;
    uint v1163 = (v1130 ? 1u : 0u);
    v1164 = (v326 & 8u);
    v1165 = (1u == v1158);
    v1166 = (asfloat(0x42960000u) < v372);
    uint v1167 = (6u & v156);
    uint v1168 = (v1143 & 1u);
    uint v1169 = (v1168 | v1163);
    uint v1170 = Ubfe(1u, 4u, v1120);
    uint v1171 = (0u - v1092);
    float v1172 = (asfloat(0xC1200000u) + v372);
    v1173 = (0u != v1169);
    v1174 = (v1093 == v1171);
    v1175 = (2u == v1167);
    v1176 = (1u == v1170);
    float v1177 = (asfloat(0x3D4CCCCDu) * v1172);
    v1178 = saturate(v1177);
    v1179 = (asfloat(0xBA83126Fu) > v1034);
    if (v371)
    {
        v1192 = 0.0f;
    }
    else
    {
        uint v1183 = (1u + v82);
        uint v1184 = (v79 << (1u & 31u));
        uint v1185 = (v1183 - v1184);
        float4 v1186 = t16.Load(int3(asint(v1185), asint(v18), 0));
        float v1187 = v1186.x;
        float v1188 = (v351 - v1187);
        float v1189 = rcp(v1188);
        float v1190 = (v132 * v1189);
        v1192 = v1190;
    }
    float v1193 = -(v1192);
    float v1194 = mad(v1193, v1117, 1.0f);
    uint v1195 = asuint(v1194);
    float v1196 = mad(v1193, v1124, 1.0f);
    uint v1197 = asuint(v1196);
    float v1198 = mad(v1193, v1135, 1.0f);
    uint v1199 = asuint(v1198);
    float v1200 = mad(v1193, v1140, 1.0f);
    uint v1201 = (2147483647u & v1195);
    uint v1202 = (2147483647u & v1197);
    uint v1203 = (2147483647u & v1199);
    float v1204 = abs(v1200);
    bool v1205 = (asfloat(0x3CCCCCCDu) < v1204);
    float v1206 = asfloat(v1201);
    float v1207 = asfloat(v1202);
    float v1208 = asfloat(v1203);
    float v1209 = min(v1206, v1207);
    float v1210 = min(v1209, v1208);
    float v1211 = abs(v1196);
    v1212 = (v1210 == v1211);
    bool v1213 = (v1204 > v1210);
    float v1214 = abs(v1198);
    v1215 = (v1210 == v1214);
    v1216 = (1u == v1159);
    v1217 = (v1164 == 0u);
    v1218 = (v1213 & v1205);
    bool v1219 = (v1137 | v1125);
    uint v1220 = (v326 & 1u);
    float v1221 = (v1219 ? 1.0f : asfloat(0x3E800000u));
    float v1222 = (v372 * v1221);
    v1223 = (v1220 == 1u);
    uint v1224 = (v7 << (16u & 31u));
    uint v1225 = (v7 << (11u & 31u));
    v1226 = (v1224 | v6);
    v1227 = (v1225 | v6);
    v1228 = (v1222 * v1155);
    v1229 = (v1222 * v1132);
    v1230 = (v1222 * v1133);
    v1231 = (v1220 == 0u);
    bool v1232 = (v1149 < 256u);
    v1233 = (v1232 ? v1149 : 256u);
    v1235 = 0u;
    v1236 = v1084;
    v1237 = v1199;
    v1238 = v1046;
    [loop]
    for (;;)
    {
        v1239 = (v1236 + 1u);
        uint4 v1240 = t8.Load(int4(asint(v71), asint(v70), asint(v1239), 0));
        uint v1241 = v1240.x;
        v1242 = WaveReadLaneFirst(v1241);
        bool v1243 = (v1242 == 0u);
        if (v1243)
        {
            v8859 = v1237;
            v8860 = v1238;
        }
        else
        {
            v1246 = 0u;
            v1247 = v1242;
            v1248 = v1237;
            v1249 = v1238;
            [loop]
            for (;;)
            {
                uint v1250 = (v1236 << (5u & 31u));
                v1251 = firstbitlow(v1247);
                v1252 = (v1251 + v1250);
                uint v1253 = (v1252 << (9u & 31u));
                uint v1254 = (v1253 | 84u);
                uint v1255 = (v27 >> (26u & 31u));
                uint v1256 = (v1255 & 12u);
                uint v1257 = (2147483584u - v1256);
                uint v1258 = min(v1254, v1257);
                uint v1259 = (v1258 + v1256);
                float4 v1260 = float4(t1.Load<float>(v1259), 0.0f, 0.0f, 0.0f);
                float v1261 = v1260.x;
                v1262 = asuint(v1261);
                v1263 = (v1262 & 511u);
                bool v1264 = (v1263 != 511u);
                if (v1264)
                {
                    uint v1267 = (v1252 << (9u & 31u));
                    uint v1268 = (v1267 + 44u);
                    uint v1269 = (v1267 + 56u);
                    uint v1270 = (v27 >> (26u & 31u));
                    uint v1271 = (v1270 & 12u);
                    uint v1272 = (v1267 + v1271);
                    uint v1273 = min(v1272, 2147483584u);
                    float4 v1274 = float4(t1.Load<float3>(v1273), 0.0f);
                    float v1275 = v1274.x;
                    float v1276 = v1274.y;
                    float v1277 = v1274.z;
                    uint v1278 = (v1267 + 16u);
                    uint v1279 = (v1278 + v1271);
                    uint v1280 = min(v1279, 2147483584u);
                    float4 v1281 = float4(t1.Load<float3>(v1280), 0.0f);
                    float v1282 = v1281.y;
                    uint v1283 = asuint(v1282);
                    float v1284 = v1281.z;
                    uint v1285 = asuint(v1284);
                    uint v1286 = (v1268 + v1271);
                    uint v1287 = min(v1286, 2147483584u);
                    float4 v1288 = float4(t1.Load<float>(v1287), 0.0f, 0.0f, 0.0f);
                    float v1289 = v1288.x;
                    v1290 = asuint(v1289);
                    uint v1291 = (v1269 + v1271);
                    uint v1292 = min(v1291, 2147483584u);
                    float4 v1293 = float4(t1.Load<float2>(v1292), 0.0f, 0.0f);
                    v1294 = v1293.x;
                    float v1295 = v1293.y;
                    v1296 = asuint(v1295);
                    uint v1297 = (v1283 >> (16u & 31u));
                    float v1298 = f16tof32(v1297);
                    float v1299 = (v1298 * v1298);
                    v1300 = (v1276 - v380);
                    v1301 = (v1275 - v378);
                    v1302 = (v1277 - v379);
                    v1303 = (v1290 >> (16u & 31u));
                    float v1304 = f16tof32(v1283);
                    float v1305 = mad(v1304, v1304, v1299);
                    float v1306 = (v1300 * v1300);
                    uint v1307 = (v1303 & 0xFFFFu);
                    uint v1308 = v1307;
                    float v1309 = f16tof32(v1308);
                    uint v1310 = asuint(v1309);
                    float v1311 = f16tof32(v1285);
                    float v1312 = mad(v1311, v1311, v1305);
                    v1313 = mad(v1301, v1301, v1306);
                    float v1314 = max(v1312, asfloat(0x00800000u));
                    float v1315 = rsqrt(v1314);
                    v1316 = WaveReadLaneFirst(v1310);
                    bool v1317 = (v1296 < 16777216u);
                    v1318 = (v1315 * v1298);
                    v1319 = (v1315 * v1304);
                    v1320 = (v1315 * v1311);
                    float v1321 = (v1300 * v1318);
                    float v1322 = mad(v1301, v1319, v1321);
                    float v1323 = -(v1302);
                    float v1324 = -(v1322);
                    v1325 = mad(v1323, v1320, v1324);
                    if (v1317)
                    {
                        v1365 = 1.0f;
                    }
                    else
                    {
                        v1328 = 0u;
                        v1329 = 0u;
                        v1330 = 1.0f;
                        [loop]
                        for (;;)
                        {
                            uint v1331 = (v1252 << (9u & 31u));
                            float v1332 = (0.0f - v1302);
                            float v1333 = (0.0f - v1300);
                            float v1334 = (0.0f - v1301);
                            uint v1335 = (v1296 >> (24u & 31u));
                            uint v1336 = (v1329 << (5u & 31u));
                            uint v1337 = (v1336 | 16u);
                            uint v1338 = (v1329 + 1u);
                            uint v1339 = (v1337 + 144u);
                            uint v1340 = (v1331 + v1339);
                            bool v1341 = (v1338 >= v1335);
                            uint v1342 = (v27 >> (26u & 31u));
                            uint v1343 = (v1342 & 12u);
                            uint v1344 = (2147483584u - v1343);
                            uint v1345 = min(v1340, v1344);
                            uint v1346 = (v1345 + v1343);
                            float4 v1347 = t1.Load<float4>(v1346);
                            float v1348 = v1347.x;
                            float v1349 = v1347.y;
                            float v1350 = v1347.z;
                            float v1351 = v1347.w;
                            float v1352 = (v1349 * v1333);
                            float v1353 = mad(v1348, v1334, v1352);
                            float v1354 = mad(v1350, v1332, v1353);
                            float v1355 = (v1354 + v1351);
                            float v1356 = saturate(v1355);
                            float v1357 = (v1356 * v1356);
                            v1358 = (v1357 * v1330);
                            uint v1359 = (v1328 + 1u);
                            bool v1360 = (v1359 >= 4096u);
                            bool v1361 = (v1341 | v1360);
                            if (v1361)
                            {
                                break;
                            }
                            else
                            {
                                v1328 = v1359;
                                v1329 = v1338;
                                v1330 = v1358;
                                continue;
                            }
                        }
                        v1365 = v1358;
                    }
                    uint v1366 = (v1252 << (9u & 31u));
                    bool v1367 = (v1296 > 16777215u);
                    uint v1368 = (v1366 + 24u);
                    float v1369 = (1.0f - v1365);
                    uint v1370 = (v27 >> (26u & 31u));
                    uint v1371 = (v1370 & 12u);
                    uint v1372 = (v1368 + v1371);
                    uint v1373 = min(v1372, 2147483584u);
                    float4 v1374 = float4(t1.Load<float>(v1373), 0.0f, 0.0f, 0.0f);
                    float v1375 = v1374.x;
                    v1376 = asuint(v1375);
                    uint v1377 = Ubfe(1u, 27u, v1376);
                    bool v1378 = (v1377 == 1u);
                    uint v1379 = (v1366 + 136u);
                    v1380 = (v1378 ? v1369 : v1365);
                    uint v1381 = (v1379 + v1371);
                    uint v1382 = min(v1381, 2147483584u);
                    float4 v1383 = float4(t1.Load<float2>(v1382), 0.0f, 0.0f);
                    v1384 = v1383.x;
                    float v1385 = v1383.y;
                    uint v1386 = asuint(v1385);
                    bool v1387 = (1.0f <= v1380);
                    uint v1388 = Ubfe(1u, 2u, v1386);
                    bool v1389 = (v1388 == 0u);
                    bool v1390 = (v1367 != true);
                    bool v1391 = (v1387 | v1390);
                    bool v1392 = (v1389 | v1391);
                    if (v1392)
                    {
                        v1471 = 1.0f;
                        v1472 = v1249;
                    }
                    else
                    {
                        v1395 = 0u;
                        v1396 = 0u;
                        v1397 = 1.0f;
                        v1398 = v1249;
                        [loop]
                        for (;;)
                        {
                            uint v1399 = (v1252 << (9u & 31u));
                            uint v1400 = (v1396 << (5u & 31u));
                            uint v1401 = (v1400 + 144u);
                            uint v1402 = (v1399 + v1401);
                            uint v1403 = (v27 >> (26u & 31u));
                            uint v1404 = (v1403 & 12u);
                            uint v1405 = (2147483584u - v1404);
                            uint v1406 = min(v1402, v1405);
                            uint v1407 = (v1406 + v1404);
                            float4 v1408 = t1.Load<float4>(v1407);
                            v1409 = v1408.x;
                            v1410 = v1408.y;
                            v1411 = v1408.z;
                            float v1412 = v1408.w;
                            uint v1413 = (v1399 + v1404);
                            uint v1414 = min(v1413, 2147483584u);
                            float4 v1415 = float4(t1.Load<float3>(v1414), 0.0f);
                            float v1416 = v1415.x;
                            float v1417 = v1415.y;
                            float v1418 = v1415.z;
                            float v1419 = -(v1417);
                            float v1420 = (v1419 * v1410);
                            float v1421 = -(v1416);
                            float v1422 = mad(v1421, v1409, v1420);
                            float v1423 = -(v1418);
                            float v1424 = mad(v1423, v1411, v1422);
                            float v1425 = (v1412 + v1424);
                            bool v1426 = (0.0f <= v1425);
                            bool v1427 = (v1217 != true);
                            bool v1428 = (v1426 & v1427);
                            if (v1428)
                            {
                                v1460 = v1397;
                                v1461 = v1398;
                            }
                            else
                            {
                                float v1430 = (v1410 * v1410);
                                float v1431 = asfloat(v1152);
                                float v1432 = asfloat(v1151);
                                float v1433 = (v1431 - v1432);
                                float v1434 = mad(v1409, v1409, v1430);
                                float v1435 = rcp(v1433);
                                float v1436 = mad(v1411, v1411, v1434);
                                float v1437 = max(v1436, asfloat(0x00800000u));
                                float v1438 = rsqrt(v1437);
                                float v1439 = (v1410 * v1438);
                                float v1440 = (v1409 * v1438);
                                float v1441 = (v1411 * v1438);
                                float v1442 = (v1439 * v1132);
                                float v1443 = -(v1440);
                                float v1444 = -(v1442);
                                float v1445 = mad(v1443, v1155, v1444);
                                float v1446 = -(v1441);
                                float v1447 = mad(v1446, v1133, v1445);
                                float v1448 = (v1447 - v1432);
                                float v1449 = (v1448 * v1435);
                                bool v1450 = (v1448 == 0.0f);
                                float v1451 = (v1450 ? 0.0f : v1449);
                                float v1452 = saturate(v1451);
                                float v1453 = (v1452 * v1452);
                                uint v1454 = asuint(v1453);
                                float v1455 = mad(asfloat(0xC0000000u), v1452, asfloat(0x40400000u));
                                float v1456 = (v1453 * v1397);
                                float v1457 = (v1456 * v1455);
                                v1460 = v1457;
                                v1461 = v1454;
                            }
                            uint v1462 = (v1296 >> (24u & 31u));
                            uint v1463 = (v1396 + 1u);
                            bool v1464 = (v1463 >= v1462);
                            uint v1465 = (v1395 + 1u);
                            bool v1466 = (v1465 >= 4096u);
                            bool v1467 = (v1464 | v1466);
                            if (v1467)
                            {
                                break;
                            }
                            else
                            {
                                v1395 = v1465;
                                v1396 = v1463;
                                v1397 = v1460;
                                v1398 = v1461;
                                continue;
                            }
                        }
                        v1471 = v1460;
                        v1472 = v1461;
                    }
                    v1473 = mad(v1302, v1302, v1313);
                    uint v1474 = (v1290 & 0xFFFFu);
                    float v1475 = max(v1473, asfloat(0x00800000u));
                    uint v1476 = (v1296 & 0xFFFFu);
                    uint v1477 = v1474;
                    float v1478 = rsqrt(v1475);
                    uint v1479 = v1476;
                    v1480 = (v1376 >> (30u & 31u));
                    v1481 = f16tof32(v1477);
                    v1482 = f16tof32(v1479);
                    v1483 = (v1478 * v1302);
                    v1484 = (v1478 * v1300);
                    v1485 = (v1478 * v1301);
                    uint v1486 = asuint(v1384);
                    uint v1487 = (v1486 >> (16u & 31u));
                    float v1488 = f16tof32(v1487);
                    float v1489 = (v1488 * v1488);
                    bool v1490 = (v1480 != 1u);
                    v1491 = (v1489 > v1473);
                    if (v1490)
                    {
                        bool _go_1682 = false;
                        bool v1587 = (v1480 != 0u);
                        if (v1587)
                        {
                            bool v1605 = (v1480 != 2u);
                            if (v1605)
                            {
                                uint v1662 = (v1252 << (9u & 31u));
                                float v1663 = f16tof32(v1290);
                                float v1664 = (v1663 * v1663);
                                uint v1665 = (v1662 + 12u);
                                float v1666 = asfloat(v1316);
                                float v1667 = mad(v1666, v1666, v1664);
                                uint v1668 = (v27 >> (26u & 31u));
                                uint v1669 = (v1668 & 12u);
                                uint v1670 = (v1665 + v1669);
                                uint v1671 = min(v1670, 2147483584u);
                                float4 v1672 = float4(t1.Load<float>(v1671), 0.0f, 0.0f, 0.0f);
                                float v1673 = v1672.x;
                                uint v1674 = asuint(v1673);
                                float v1675 = f16tof32(v1674);
                                float v1676 = (v1675 * v1473);
                                float v1677 = -(v1676);
                                float v1678 = mad(v1677, v1676, 1.0f);
                                float v1679 = saturate(v1678);
                                float v1680 = (v1679 * v1679);
                                float v1681 = sqrt(v1667);
                                v1683 = v1681;
                                v1684 = v1680;
                                _go_1682 = true;
                            }
                            else
                            {
                                uint v1607 = (v1252 << (9u & 31u));
                                float v1608 = f16tof32(v1303);
                                float v1609 = (v1608 * v1318);
                                float v1610 = asfloat(v1316);
                                float v1611 = (v1608 * v1319);
                                float v1612 = (v1608 * v1320);
                                float v1613 = mad(v1610, 0.5f, v1481);
                                float v1614 = (v1609 * v1609);
                                float v1615 = mad(v1611, v1611, v1614);
                                float v1616 = mad(v1612, v1612, v1615);
                                uint v1617 = (v27 >> (26u & 31u));
                                uint v1618 = (v1617 & 12u);
                                uint v1619 = (v1607 + v1618);
                                uint v1620 = min(v1619, 2147483584u);
                                float4 v1621 = t1.Load<float4>(v1620);
                                float v1622 = v1621.x;
                                float v1623 = v1621.y;
                                float v1624 = v1621.z;
                                float v1625 = v1621.w;
                                uint v1626 = asuint(v1625);
                                float v1627 = rcp(v1616);
                                float v1628 = mad(v1610, -0.5f, -0.0f);
                                float v1629 = mad(v1318, v1628, v1623);
                                float v1630 = mad(v1319, v1628, v1622);
                                float v1631 = mad(v1320, v1628, v1624);
                                float v1632 = (v380 - v1629);
                                float v1633 = (v378 - v1630);
                                float v1634 = (v379 - v1631);
                                float v1635 = (v1629 - v380);
                                float v1636 = (v1630 - v378);
                                float v1637 = (v1632 * v1609);
                                float v1638 = mad(v1633, v1611, v1637);
                                float v1639 = mad(v1634, v1612, v1638);
                                float v1640 = (v1639 * v1627);
                                bool v1641 = (v1639 == 0.0f);
                                float v1642 = (v1641 ? 0.0f : v1640);
                                float v1643 = saturate(v1642);
                                float v1644 = mad(v1643, v1609, v1635);
                                float v1645 = mad(v1643, v1611, v1636);
                                float v1646 = (v1644 * v1644);
                                float v1647 = mad(v1645, v1645, v1646);
                                float v1648 = (v1631 - v379);
                                float v1649 = mad(v1643, v1612, v1648);
                                float v1650 = mad(v1649, v1649, v1647);
                                float v1651 = f16tof32(v1626);
                                float v1652 = (v1650 * v1651);
                                float v1653 = mad(v1482, v1650, v1294);
                                float v1654 = saturate(v1653);
                                float v1655 = -(v1652);
                                float v1656 = mad(v1655, v1652, 1.0f);
                                float v1657 = saturate(v1656);
                                float v1658 = (v1657 * v1657);
                                float v1659 = (v1658 * v1380);
                                float v1660 = (v1659 * v1654);
                                v1690 = v1660;
                                v1691 = v1613;
                            }
                        }
                        else
                        {
                            uint v1589 = (v1252 << (9u & 31u));
                            uint v1590 = (v1589 + 12u);
                            uint v1591 = (v27 >> (26u & 31u));
                            uint v1592 = (v1591 & 12u);
                            uint v1593 = (v1590 + v1592);
                            uint v1594 = min(v1593, 2147483584u);
                            float4 v1595 = float4(t1.Load<float>(v1594), 0.0f, 0.0f, 0.0f);
                            float v1596 = v1595.x;
                            uint v1597 = asuint(v1596);
                            float v1598 = f16tof32(v1597);
                            float v1599 = (v1598 * v1473);
                            float v1600 = -(v1599);
                            float v1601 = mad(v1600, v1599, 1.0f);
                            float v1602 = saturate(v1601);
                            float v1603 = (v1602 * v1602);
                            v1683 = v1481;
                            v1684 = v1603;
                            _go_1682 = true;
                        }
                        if (_go_1682)
                        {
                            float v1685 = mad(v1473, v1482, v1294);
                            float v1686 = saturate(v1685);
                            float v1687 = (v1684 * v1380);
                            float v1688 = (v1687 * v1686);
                            v1690 = v1688;
                            v1691 = v1683;
                        }
                    }
                    else
                    {
                        uint v1493 = (v1252 << (9u & 31u));
                        float v1494 = (0.0f - v1302);
                        float v1495 = (0.0f - v1300);
                        float v1496 = (0.0f - v1301);
                        uint v1497 = (v1493 + 68u);
                        uint v1498 = (v1493 + 92u);
                        float v1499 = mad(v1473, v1482, v1294);
                        float v1500 = saturate(v1499);
                        float v1501 = -(v1318);
                        float v1502 = mad(v1501, v1325, v1495);
                        float v1503 = (v1318 * v1484);
                        float v1504 = -(v1319);
                        float v1505 = mad(v1504, v1325, v1496);
                        float v1506 = -(v1320);
                        float v1507 = mad(v1506, v1325, v1494);
                        float v1508 = (v1502 * v1502);
                        float v1509 = -(v1485);
                        float v1510 = -(v1503);
                        float v1511 = mad(v1319, v1509, v1510);
                        float v1512 = mad(v1505, v1505, v1508);
                        float v1513 = mad(v1506, v1483, v1511);
                        float v1514 = saturate(v1513);
                        uint v1515 = (v27 >> (26u & 31u));
                        uint v1516 = (v1515 & 12u);
                        uint v1517 = (v1498 + v1516);
                        uint v1518 = min(v1517, 2147483584u);
                        float4 v1519 = float4(t1.Load<float>(v1518), 0.0f, 0.0f, 0.0f);
                        float v1520 = v1519.x;
                        uint v1521 = asuint(v1520);
                        uint v1522 = (v1493 + v1516);
                        uint v1523 = min(v1522, 2147483584u);
                        float4 v1524 = t1.Load<float4>(v1523);
                        float v1525 = v1524.w;
                        uint v1526 = asuint(v1525);
                        uint v1527 = (v1493 + 16u);
                        uint v1528 = (v1527 + v1516);
                        uint v1529 = min(v1528, 2147483584u);
                        float4 v1530 = t1.Load<float4>(v1529);
                        float v1531 = v1530.w;
                        uint v1532 = asuint(v1531);
                        uint v1533 = (v1497 + v1516);
                        uint v1534 = min(v1533, 2147483584u);
                        float4 v1535 = float4(t1.Load<float>(v1534), 0.0f, 0.0f, 0.0f);
                        float v1536 = v1535.x;
                        uint v1537 = asuint(v1536);
                        float v1538 = mad(v1507, v1507, v1512);
                        float v1539 = sqrt(v1538);
                        uint v1540 = (v1521 >> (16u & 31u));
                        float v1541 = f16tof32(v1540);
                        float v1542 = -(v1541);
                        float v1543 = (v1325 + v1542);
                        float v1544 = f16tof32(v1526);
                        float v1545 = (v1544 * v1473);
                        float v1546 = f16tof32(v1537);
                        uint v1547 = (v1537 >> (16u & 31u));
                        float v1548 = f16tof32(v1547);
                        float v1549 = -(v1548);
                        float v1550 = (v1546 + v1549);
                        float v1551 = f16tof32(v1532);
                        uint v1552 = (v1532 >> (16u & 31u));
                        float v1553 = f16tof32(v1552);
                        float v1554 = mad(v1514, v1551, v1553);
                        float v1555 = saturate(v1554);
                        float v1556 = max(0.0f, v1543);
                        float v1557 = -(v1545);
                        float v1558 = mad(v1557, v1545, 1.0f);
                        float v1559 = saturate(v1558);
                        float v1560 = (v1555 * v1555);
                        float v1561 = -(v1555);
                        float v1562 = mad(v1561, v1555, asfloat(0x40400000u));
                        float v1563 = f16tof32(v1521);
                        float v1564 = (v1556 * v1563);
                        float v1565 = saturate(v1564);
                        float v1566 = (v1559 * v1559);
                        float v1567 = mad(v1555, v1561, v1555);
                        float v1568 = (v1560 * v1560);
                        float v1569 = mad(v1561, v1555, v1562);
                        float v1570 = (v1565 * v1565);
                        float v1571 = (v1566 * v1380);
                        float v1572 = mad(v1565, asfloat(0xC0000000u), asfloat(0x40400000u));
                        float v1573 = mad(v1568, v1569, v1567);
                        float v1574 = (v1570 * v1550);
                        float v1575 = (v1571 * v1500);
                        float v1576 = mad(v1574, v1572, v1548);
                        float v1577 = (v1575 * v1555);
                        float v1578 = (v1576 * v1539);
                        float v1579 = saturate(v1578);
                        float v1580 = (v1577 * v1573);
                        float v1581 = (v1579 * v1579);
                        float v1582 = mad(v1579, asfloat(0xC0000000u), asfloat(0x40400000u));
                        float v1583 = -(v1581);
                        float v1584 = mad(v1583, v1582, 1.0f);
                        float v1585 = (v1580 * v1584);
                        v1690 = v1585;
                        v1691 = v1481;
                    }
                    float v1692 = (v1132 * v1300);
                    float v1693 = (v1690 * v1471);
                    float v1694 = mad(v1155, v1301, v1692);
                    v1695 = (0.0f < v1693);
                    float v1696 = mad(v1133, v1302, v1694);
                    float v1697 = -(v1691);
                    v1698 = (v1696 > v1697);
                    v1699 = (v1695 & v1173);
                    bool v1700 = (v1699 != true);
                    bool v1701 = (v1695 != true);
                    bool v1702 = (v1698 ? v1701 : v1700);
                    if (v1702)
                    {
                        v8104 = 0.0f;
                        v8105 = 0.0f;
                        v8106 = 0.0f;
                        v8107 = 0u;
                        v8108 = v1472;
                    }
                    else
                    {
                        uint v1704 = (v1252 << (9u & 31u));
                        bool v1705 = (v1480 == 1u);
                        uint v1706 = (v1704 + 16u);
                        uint v1707 = (v27 >> (26u & 31u));
                        uint v1708 = (v1707 & 12u);
                        uint v1709 = (v1706 + v1708);
                        uint v1710 = min(v1709, 2147483584u);
                        float4 v1711 = float4(t1.Load<float>(v1710), 0.0f, 0.0f, 0.0f);
                        float v1712 = v1711.x;
                        uint v1713 = asuint(v1712);
                        v1714 = Ubfe(9u, 9u, v1713);
                        v1715 = (511u == v1714);
                        bool v1716 = (v1705 ? false : v1173);
                        bool v1717 = (v1705 != true);
                        bool v1718 = (v1698 ? v1717 : v1716);
                        v1719 = (v1698 | v1173);
                        bool v1720 = (v1715 ? v1719 : v1718);
                        if (v1720)
                        {
                            v1735 = 0.0f;
                        }
                        else
                        {
                            float v1722 = sqrt(v1473);
                            uint v1723 = (v1714 * 136u);
                            uint v1724 = (v1723 + 128u);
                            uint v1725 = (v27 >> (28u & 31u));
                            uint v1726 = (v1725 & 12u);
                            uint v1727 = (v1724 + v1726);
                            float4 v1728 = float4(t0.Load<float2>(v1727), 0.0f, 0.0f);
                            float v1729 = v1728.x;
                            float v1730 = v1728.y;
                            float v1731 = mad(v1722, v1729, v1730);
                            float v1732 = saturate(v1731);
                            v1735 = v1732;
                        }
                        bool v1736 = (1.0f > v1735);
                        bool v1737 = (v1736 & v1719);
                        bool v1738 = (v1737 != true);
                        if (v1738)
                        {
                            v8104 = v1735;
                            v8105 = 1.0f;
                            v8106 = 1.0f;
                            v8107 = 0u;
                            v8108 = v1472;
                        }
                        else
                        {
                            v1740 = (65535u == v236);
                            if (v1715)
                            {
                                v7459 = 0u;
                                v7460 = 1.0f;
                                v7461 = 0u;
                                v7462 = v1472;
                                v7463 = 1.0f;
                            }
                            else
                            {
                                uint4 v1742 = cb128[9u];
                                uint v1743 = v1742.x;
                                bool v1744 = (v1743 == v1714);
                                if (v1744)
                                {
                                    uint4 v1755 = cb128[9u];
                                    uint v1756 = v1755.y;
                                    uint v1757 = v1755.z;
                                    v1759 = 1u;
                                    v1760 = v1757;
                                    v1761 = v1756;
                                }
                                else
                                {
                                    uint4 v1746 = cb128[10u];
                                    uint v1747 = v1746.x;
                                    uint v1748 = v1746.y;
                                    uint v1749 = v1746.z;
                                    bool v1750 = (v1714 == v1747);
                                    uint v1751 = (v1750 ? 1u : 0u);
                                    uint v1752 = (v1750 ? v1749 : 0u);
                                    uint v1753 = (v1750 ? v1748 : 0u);
                                    v1759 = v1751;
                                    v1760 = v1752;
                                    v1761 = v1753;
                                }
                                uint v1762 = (uint)(v116);
                                bool v1763 = (v1759 != 0u);
                                v1764 = (63u & v1762);
                                float v1765 = (0.5f * v117);
                                uint v1766 = (uint)(v1765);
                                v1767 = (63u & v1766);
                                uint4 v1768 = cb130[26u];
                                v1769 = v1768.y;
                                if (v1763)
                                {
                                    v1772 = (v1761 * 136u);
                                    uint v1773 = (v1772 + 40u);
                                    uint v1774 = (v27 >> (28u & 31u));
                                    uint v1775 = (v1774 & 12u);
                                    uint v1776 = (2147483584u - v1775);
                                    uint v1777 = min(v1773, v1776);
                                    uint v1778 = (v1777 + v1775);
                                    float4 v1779 = float4(t0.Load<float2>(v1778), 0.0f, 0.0f);
                                    v1780 = v1779.x;
                                    v1781 = v1779.y;
                                    uint v1782 = (v1772 + 48u);
                                    uint v1783 = min(v1782, v1776);
                                    uint v1784 = (v1783 + v1775);
                                    float4 v1785 = float4(t0.Load<float>(v1784), 0.0f, 0.0f, 0.0f);
                                    v1786 = v1785.x;
                                    uint v1787 = (v1772 + 52u);
                                    uint v1788 = min(v1787, v1776);
                                    uint v1789 = (v1788 + v1775);
                                    float4 v1790 = float4(t0.Load<float3>(v1789), 0.0f);
                                    v1791 = v1790.x;
                                    v1792 = v1790.y;
                                    v1793 = v1790.z;
                                    uint v1794 = (v27 >> (2u & 31u));
                                    uint v1795 = (v1794 & 12u);
                                    uint v1796 = (220u + v1795);
                                    float4 v1797 = float4(t130.Load<float3>(v1796), 0.0f);
                                    v1798 = v1797.x;
                                    v1799 = v1797.y;
                                    v1800 = v1797.z;
                                    float v1801 = (v1792 + v380);
                                    float v1802 = (v1791 + v378);
                                    float v1803 = (v1793 + v379);
                                    v1804 = (v1801 + v1799);
                                    v1805 = (v1802 + v1798);
                                    v1806 = (v1803 + v1800);
                                    float v1807 = (v1804 * v1781);
                                    float v1808 = mad(v1805, v1780, v1807);
                                    v1809 = mad(v1806, v1786, v1808);
                                    bool v1810 = !(-0.0f <= v1809);
                                    bool v1811 = (v1810 != true);
                                    if (v1811)
                                    {
                                        v1877 = 1.0f;
                                    }
                                    else
                                    {
                                        float v1813 = -(v1809);
                                        float v1814 = rcp(v1813);
                                        uint v1815 = (v1772 + 16u);
                                        uint v1816 = (v1772 + 32u);
                                        uint v1817 = (v1772 + 116u);
                                        uint v1818 = (v27 >> (28u & 31u));
                                        uint v1819 = (v1818 & 12u);
                                        uint v1820 = (2147483584u - v1819);
                                        uint v1821 = min(v1815, v1820);
                                        uint v1822 = (v1821 + v1819);
                                        float4 v1823 = float4(t0.Load<float2>(v1822), 0.0f, 0.0f);
                                        float v1824 = v1823.x;
                                        float v1825 = v1823.y;
                                        uint v1826 = (v1772 + 24u);
                                        uint v1827 = min(v1826, v1820);
                                        uint v1828 = (v1827 + v1819);
                                        float4 v1829 = float4(t0.Load<float2>(v1828), 0.0f, 0.0f);
                                        float v1830 = v1829.x;
                                        float v1831 = v1829.y;
                                        uint v1832 = min(v1816, v1820);
                                        uint v1833 = (v1832 + v1819);
                                        float4 v1834 = float4(t0.Load<float2>(v1833), 0.0f, 0.0f);
                                        float v1835 = v1834.x;
                                        float v1836 = v1834.y;
                                        uint v1837 = min(v1817, v1820);
                                        uint v1838 = (v1837 + v1819);
                                        float4 v1839 = float4(t0.Load<float>(v1838), 0.0f, 0.0f, 0.0f);
                                        float v1840 = v1839.x;
                                        uint v1841 = (v1772 + 120u);
                                        uint v1842 = min(v1841, v1820);
                                        uint v1843 = (v1842 + v1819);
                                        float4 v1844 = float4(t0.Load<float2>(v1843), 0.0f, 0.0f);
                                        float v1845 = v1844.x;
                                        float v1846 = v1844.y;
                                        float v1847 = (v1825 * v1804);
                                        float v1848 = (v1835 * v1804);
                                        float v1849 = mad(v1824, v1805, v1847);
                                        float v1850 = mad(v1831, v1805, v1848);
                                        float v1851 = mad(v1845, v372, v1846);
                                        float v1852 = saturate(v1851);
                                        float v1853 = mad(v1830, v1806, v1849);
                                        float v1854 = mad(v1836, v1806, v1850);
                                        float v1855 = (asfloat(0xBF6CCCCDu) + v1840);
                                        float v1856 = abs(v1853);
                                        float v1857 = abs(v1814);
                                        float v1858 = (v1856 * v1857);
                                        bool v1859 = (v1856 == 0.0f);
                                        float v1860 = (v1859 ? 0.0f : v1858);
                                        float v1861 = abs(v1854);
                                        float v1862 = (v1861 * v1857);
                                        bool v1863 = (v1861 == 0.0f);
                                        float v1864 = (v1863 ? 0.0f : v1862);
                                        float v1865 = -(v1852);
                                        float v1866 = mad(v1865, v1855, asfloat(0x3D999998u));
                                        float v1867 = mad(v1865, v1855, asfloat(0xBF6CCCCDu));
                                        float v1868 = max(v1860, v1864);
                                        float v1869 = rcp(v1866);
                                        float v1870 = (v1867 + v1868);
                                        float v1871 = (v1870 * v1869);
                                        bool v1872 = (v1870 == 0.0f);
                                        float v1873 = (v1872 ? 0.0f : v1871);
                                        float v1874 = saturate(v1873);
                                        v1877 = v1874;
                                    }
                                    bool _go_4603 = false;
                                    v1878 = asuint(v1800);
                                    float v1879 = (-1.0f + v1877);
                                    float v1880 = asfloat(v1760);
                                    v1881 = mad(v1879, v1880, 1.0f);
                                    v1882 = (v1880 * v1879);
                                    bool v1883 = (1.0f > v1881);
                                    bool v1884 = (v1883 & v1695);
                                    uint v1885 = WaveActiveCountBits(v1884);
                                    bool v1886 = (v1885 != 0u);
                                    if (v1886)
                                    {
                                        bool v1889 = (asfloat(0x3C23D70Au) > v1881);
                                        bool v1890 = (v1889 ? false : v1695);
                                        uint v1891 = WaveActiveCountBits(v1890);
                                        bool v1892 = (v1891 != 0u);
                                        if (v1892)
                                        {
                                            uint v1895 = (v27 >> (28u & 31u));
                                            uint v1896 = (v1895 & 12u);
                                            uint v1897 = (2147483584u - v1896);
                                            uint v1898 = min(v1772, v1897);
                                            uint v1899 = (v1898 + v1896);
                                            float4 v1900 = float4(t0.Load<float>(v1899), 0.0f, 0.0f, 0.0f);
                                            v1901 = v1900.x;
                                            if (v1740)
                                            {
                                                v1927 = 0.0f;
                                            }
                                            else
                                            {
                                                uint v1903 = (v236 * 48u);
                                                uint v1904 = (v1903 + 12u);
                                                uint v1905 = (v27 >> (20u & 31u));
                                                uint v1906 = (v1905 & 12u);
                                                uint v1907 = (2147483584u - v1906);
                                                uint v1908 = min(v1904, v1907);
                                                uint v1909 = (v1908 + v1906);
                                                float4 v1910 = float4(t4.Load<float>(v1909), 0.0f, 0.0f, 0.0f);
                                                float v1911 = v1910.x;
                                                uint v1912 = asuint(v1911);
                                                uint v1913 = (v1912 >> (16u & 31u));
                                                uint v1914 = (v1913 << (5u & 31u));
                                                uint v1915 = (v1914 + 24u);
                                                uint v1916 = (v27 >> (22u & 31u));
                                                uint v1917 = (v1916 & 12u);
                                                uint v1918 = (v1915 + v1917);
                                                float4 v1919 = float4(t3.Load<float>(v1918), 0.0f, 0.0f, 0.0f);
                                                float v1920 = v1919.x;
                                                uint v1921 = asuint(v1920);
                                                uint v1922 = (v1921 >> (24u & 31u));
                                                float v1923 = (float)(v1922);
                                                float v1924 = (asfloat(0x3B808081u) * v1923);
                                                v1927 = v1924;
                                            }
                                            uint v1928 = (v1252 << (9u & 31u));
                                            float v1929 = (v1132 * v1484);
                                            float v1930 = mad(v1155, v1485, v1929);
                                            v1931 = mad(v1133, v1483, v1930);
                                            bool v1932 = (v450 & v183);
                                            bool v1933 = (v1166 ? v450 : v1932);
                                            uint v1934 = (v1928 + 20u);
                                            v1935 = saturate(v1931);
                                            float v1936 = (v1933 ? asfloat(0x3E1EB852u) : 0.0f);
                                            float v1937 = (v1927 + v1936);
                                            bool v1938 = (0.0f < v1935);
                                            v1939 = mad(v1937, v1155, v378);
                                            v1940 = mad(v1937, v1132, v380);
                                            v1941 = mad(v1937, v1133, v379);
                                            float4 v1942 = t7.Load(int4(asint(v1767), asint(v1764), 0, 0));
                                            float v1943 = v1942.x;
                                            float4 v1944 = t7.Load(int4(asint(v1767), asint(v1764), 1, 0));
                                            float v1945 = v1944.x;
                                            uint v1946 = (v27 >> (26u & 31u));
                                            uint v1947 = (v1946 & 12u);
                                            uint v1948 = (v1934 + v1947);
                                            uint v1949 = min(v1948, 2147483584u);
                                            float4 v1950 = float4(t1.Load<float2>(v1949), 0.0f, 0.0f);
                                            float v1951 = v1950.x;
                                            uint v1952 = asuint(v1951);
                                            float v1953 = v1950.y;
                                            v1954 = asuint(v1953);
                                            uint v1955 = (v27 & 12u);
                                            uint v1956 = (1520u + v1955);
                                            float4 v1957 = float4(t129.Load<float>(v1956), 0.0f, 0.0f, 0.0f);
                                            float v1958 = v1957.x;
                                            uint v1959 = asuint(v1958);
                                            uint v1960 = (v1952 >> (16u & 31u));
                                            float v1961 = f16tof32(v1960);
                                            float v1962 = (v1961 * v1961);
                                            uint v1963 = (v1959 & 63u);
                                            float v1964 = (float)(v1963);
                                            float v1965 = f16tof32(v1952);
                                            float v1966 = mad(v1965, v1965, v1962);
                                            uint v1967 = (v1772 + 96u);
                                            uint v1968 = (v27 >> (28u & 31u));
                                            uint v1969 = (v1968 & 12u);
                                            uint v1970 = (2147483584u - v1969);
                                            uint v1971 = min(v1967, v1970);
                                            uint v1972 = (v1971 + v1969);
                                            float4 v1973 = float4(t0.Load<float>(v1972), 0.0f, 0.0f, 0.0f);
                                            v1974 = v1973.x;
                                            float v1975 = f16tof32(v1954);
                                            float v1976 = mad(v1975, v1975, v1966);
                                            float v1977 = max(v1976, asfloat(0x00800000u));
                                            float v1978 = rsqrt(v1977);
                                            v1979 = (v1978 * v1965);
                                            v1980 = (v1978 * v1961);
                                            v1981 = (v1978 * v1975);
                                            float v1982 = mad(asfloat(0x3F1E377Au), v1964, v1943);
                                            float v1983 = mad(asfloat(0x3F1E377Au), v1964, v1945);
                                            float v1984 = frac(v1982);
                                            bool v1985 = (v1984 >= 1.0f);
                                            float v1986 = (v1985 ? asfloat(0x3F7FFFFFu) : v1984);
                                            float v1987 = frac(v1983);
                                            bool v1988 = (v1987 >= 1.0f);
                                            v1989 = (v1988 ? asfloat(0x3F7FFFFFu) : v1987);
                                            float v1990 = trunc(v1986);
                                            float v1991 = (v1986 - v1990);
                                            float v1992 = round(v1991);
                                            v1993 = (v1991 - v1992);
                                            bool v1994 = (v1179 & v1173);
                                            bool v1995 = (v1994 != true);
                                            bool v1996 = (v1179 != true);
                                            bool v1997 = (v1698 ? v1996 : v1995);
                                            bool v1998 = (v1938 ? v1997 : true);
                                            if (v1998)
                                            {
                                                v2031 = 0.0f;
                                            }
                                            else
                                            {
                                                float v2000 = (v1940 * v1940);
                                                float v2001 = mad(v1939, v1939, v2000);
                                                float v2002 = mad(v1941, v1941, v2001);
                                                float v2003 = max(v2002, asfloat(0x00800000u));
                                                float v2004 = rsqrt(v2003);
                                                uint v2005 = (v27 & 12u);
                                                uint v2006 = (308u + v2005);
                                                float4 v2007 = float4(t129.Load<float>(v2006), 0.0f, 0.0f, 0.0f);
                                                float v2008 = v2007.x;
                                                float v2009 = (v1940 * v2004);
                                                float v2010 = (v1939 * v2004);
                                                float v2011 = (v1941 * v2004);
                                                float v2012 = (v1132 * v2009);
                                                float v2013 = -(v2010);
                                                float v2014 = -(v2012);
                                                float v2015 = mad(v1155, v2013, v2014);
                                                float v2016 = -(v1133);
                                                float v2017 = mad(v2016, v2011, v2015);
                                                float v2018 = max(asfloat(0x3D000000u), v1935);
                                                float v2019 = (v2008 * 0.5f);
                                                float v2020 = (v2008 * -0.5f);
                                                float v2021 = (v2017 * v1034);
                                                float v2022 = rcp(v2018);
                                                float v2023 = min(v2021, v2020);
                                                float v2024 = max(v2021, v2020);
                                                float v2025 = min(v2024, v2019);
                                                float v2026 = max(v2023, v2025);
                                                float v2027 = abs(v2026);
                                                float v2028 = (v2027 * v2022);
                                                v2031 = v2028;
                                            }
                                            bool _go_4564 = false;
                                            bool _go_4582 = false;
                                            bool _go_4588 = false;
                                            bool _go_4594 = false;
                                            v2032 = asuint(v1901);
                                            uint v2033 = Ubfe(1u, 5u, v2032);
                                            uint v2034 = asuint(v1931);
                                            float v2035 = (v1993 * asfloat(0x40C90FDBu));
                                            v2036 = (v2033 != 0u);
                                            v2037 = (0.0f >= v1931);
                                            uint v2038 = (2147483647u & v2034);
                                            v2039 = sin(v2035);
                                            v2040 = cos(v2035);
                                            uint v2041 = (v1216 ? 1065353216u : v2038);
                                            uint v2042 = (v1772 + 112u);
                                            float v2043 = (asfloat(0x3D99999Au) + v2031);
                                            v2044 = asfloat(v2041);
                                            float v2045 = saturate(v2044);
                                            uint v2046 = (v27 >> (28u & 31u));
                                            uint v2047 = (v2046 & 12u);
                                            uint v2048 = (2147483584u - v2047);
                                            uint v2049 = min(v2042, v2048);
                                            uint v2050 = (v2049 + v2047);
                                            float4 v2051 = float4(t0.Load<float>(v2050), 0.0f, 0.0f, 0.0f);
                                            float v2052 = v2051.x;
                                            uint v2053 = asuint(v2052);
                                            uint v2054 = (v2032 & 3u);
                                            bool v2055 = (v1157 != true);
                                            bool v2056 = (v1173 & v2055);
                                            bool v2057 = (v1175 ? false : v2056);
                                            bool v2058 = (v1175 | v1157);
                                            bool v2059 = (v2058 != true);
                                            bool v2060 = (v1698 ? v2059 : v2057);
                                            bool v2061 = (v1176 & v2060);
                                            bool v2062 = (v1695 & v2061);
                                            bool v2063 = (v2037 & v2062);
                                            float v2064 = (v2063 ? v2043 : v2031);
                                            v2065 = (-1.0f + v2045);
                                            v2066 = (v1216 ? 0.0f : v2064);
                                            v2067 = (v2053 & 2147483647u);
                                            bool v2068 = (asint(v1761) > -1);
                                            uint v2069 = (v2068 ? v2054 : 0u);
                                            bool v2070 = (v2069 == 3u);
                                            if (v2070)
                                            {
                                                uint v4152 = (v1772 + 32u);
                                                uint v4153 = (v1772 + 16u);
                                                float v4154 = (v1792 + v1940);
                                                float v4155 = (v1791 + v1939);
                                                float v4156 = (v1793 + v1941);
                                                float v4157 = (v4154 + v1799);
                                                float v4158 = (v4155 + v1798);
                                                float v4159 = (v4156 + v1800);
                                                uint v4160 = (v1772 + 100u);
                                                uint v4161 = Ubfe(8u, 16u, v2032);
                                                float v4162 = (v4157 * v4157);
                                                float v4163 = (v4157 * v1781);
                                                uint v4164 = (v4161 << (7u & 31u));
                                                float v4165 = mad(v4158, v4158, v4162);
                                                float v4166 = mad(v4158, v1780, v4163);
                                                uint v4167 = (v27 >> (28u & 31u));
                                                uint v4168 = (v4167 & 12u);
                                                uint v4169 = (2147483584u - v4168);
                                                uint v4170 = min(v4153, v4169);
                                                uint v4171 = (v4170 + v4168);
                                                float4 v4172 = float4(t0.Load<float2>(v4171), 0.0f, 0.0f);
                                                float v4173 = v4172.x;
                                                float v4174 = v4172.y;
                                                uint v4175 = (v1772 + 24u);
                                                uint v4176 = min(v4175, v4169);
                                                uint v4177 = (v4176 + v4168);
                                                float4 v4178 = float4(t0.Load<float2>(v4177), 0.0f, 0.0f);
                                                float v4179 = v4178.x;
                                                float v4180 = v4178.y;
                                                uint v4181 = min(v4152, v4169);
                                                uint v4182 = (v4181 + v4168);
                                                float4 v4183 = float4(t0.Load<float2>(v4182), 0.0f, 0.0f);
                                                float v4184 = v4183.x;
                                                float v4185 = v4183.y;
                                                uint v4186 = (v1772 + 92u);
                                                float v4187 = mad(v4159, v4159, v4165);
                                                float v4188 = mad(v4159, v1786, v4166);
                                                uint v4189 = min(v4186, v4169);
                                                uint v4190 = (v4189 + v4168);
                                                float4 v4191 = float4(t0.Load<float>(v4190), 0.0f, 0.0f, 0.0f);
                                                float v4192 = v4191.x;
                                                uint v4193 = min(v4160, v4169);
                                                uint v4194 = (v4193 + v4168);
                                                float4 v4195 = float4(t0.Load<float>(v4194), 0.0f, 0.0f, 0.0f);
                                                v4196 = v4195.x;
                                                uint v4197 = (v1772 + 4u);
                                                float v4198 = sqrt(v4187);
                                                float v4199 = rcp(v4188);
                                                float v4200 = (v4174 * v4157);
                                                float v4201 = (v4184 * v4157);
                                                uint v4202 = min(v4197, v4169);
                                                uint v4203 = (v4202 + v4168);
                                                float4 v4204 = float4(t0.Load<float>(v4203), 0.0f, 0.0f, 0.0f);
                                                float v4205 = v4204.x;
                                                v4206 = asuint(v4205);
                                                float v4207 = (float)(v4164);
                                                float v4208 = mad(v4173, v4158, v4200);
                                                float v4209 = mad(v4180, v4158, v4201);
                                                v4210 = rcp(v4207);
                                                float v4211 = mad(v4179, v4159, v4208);
                                                float v4212 = mad(v4185, v4159, v4209);
                                                uint v4213 = Ubfe(8u, 8u, v2032);
                                                float v4214 = (v4198 - v2066);
                                                uint v4215 = (v4213 << (7u & 31u));
                                                float v4216 = (v4211 * v4199);
                                                bool v4217 = (v4211 == 0.0f);
                                                v4218 = (v4217 ? 0.0f : v4216);
                                                float v4219 = (v4212 * v4199);
                                                bool v4220 = (v4212 == 0.0f);
                                                float v4221 = (v4220 ? 0.0f : v4219);
                                                v4222 = (float)(v4215);
                                                v4223 = mad(v4218, -0.5f, 0.5f);
                                                v4224 = mad(v4221, 0.5f, 0.5f);
                                                float v4225 = (v4222 * v4210);
                                                bool v4226 = (v4222 == 0.0f);
                                                v4227 = (v4226 ? 0.0f : v4225);
                                                float v4228 = -(v4196);
                                                v4229 = mad(v4192, v4214, v4228);
                                                bool v4230 = (v2036 != true);
                                                if (v4230)
                                                {
                                                    float v4251 = (0.5f * v2040);
                                                    float v4252 = asfloat(v2067);
                                                    float v4253 = (v4252 * v4227);
                                                    float v4254 = (v4252 * v2039);
                                                    float v4255 = (0.5f * v2039);
                                                    float v4256 = (asfloat(0x3E800000u) * v2040);
                                                    float v4257 = (v4252 * v4251);
                                                    float v4258 = (v4253 * v2040);
                                                    float v4259 = (v4254 * v4254);
                                                    float v4260 = (v4255 * v4253);
                                                    float v4261 = (asfloat(0x3E800000u) * v2039);
                                                    float v4262 = (v4257 * v4257);
                                                    float v4263 = (v4252 * v4256);
                                                    float v4264 = mad(v4258, v4258, v4259);
                                                    float v4265 = (v4261 * v4253);
                                                    float v4266 = mad(v4260, v4260, v4262);
                                                    float v4267 = (v4263 * v4263);
                                                    float v4268 = sqrt(v4264);
                                                    float v4269 = -(v4251);
                                                    float v4270 = mad(v4252, v4269, v4223);
                                                    float v4271 = mad(v4255, v4253, v4224);
                                                    float v4272 = mad(v4252, v2039, v4223);
                                                    float v4273 = mad(v4265, v4265, v4267);
                                                    float v4274 = sqrt(v4266);
                                                    float v4275 = mad(v4253, v2040, v4224);
                                                    float v4276 = -(v4252);
                                                    float v4277 = mad(v2039, v4276, v4223);
                                                    float v4278 = -(v4253);
                                                    float v4279 = mad(v2040, v4278, v4224);
                                                    float v4280 = mad(v4252, v4251, v4223);
                                                    float v4281 = sqrt(v4273);
                                                    float v4282 = mad(v4268, v2065, v4229);
                                                    float v4283 = -(v4255);
                                                    float v4284 = mad(v4253, v4283, v4224);
                                                    float v4285 = mad(v4274, v2065, v4229);
                                                    uint v4286 = (v4206 & 134217727u);
                                                    Texture2D<float4> _ht_4288 = ResourceDescriptorHeap[v4286];
                                                    float4 v4291 = float4(_ht_4288.SampleCmpLevelZero(s1, float2(v4272, v4275), v4282), 0.0f, 0.0f, 0.0f);
                                                    float v4292 = v4291.x;
                                                    float4 v4293 = float4(_ht_4288.SampleCmpLevelZero(s1, float2(v4270, v4271), v4285), 0.0f, 0.0f, 0.0f);
                                                    float v4294 = v4293.x;
                                                    float v4295 = -(v4261);
                                                    float v4296 = mad(v4253, v4295, v4224);
                                                    float4 v4297 = float4(_ht_4288.SampleCmpLevelZero(s1, float2(v4277, v4279), v4282), 0.0f, 0.0f, 0.0f);
                                                    float v4298 = v4297.x;
                                                    float4 v4299 = float4(_ht_4288.SampleCmpLevelZero(s1, float2(v4280, v4284), v4285), 0.0f, 0.0f, 0.0f);
                                                    float v4300 = v4299.x;
                                                    float v4301 = mad(v4252, v4256, v4223);
                                                    float v4302 = mad(v4281, v2065, v4229);
                                                    float v4303 = -(v4256);
                                                    float v4304 = mad(v4252, v4303, v4223);
                                                    float v4305 = mad(v4261, v4253, v4224);
                                                    uint v4306 = (v1772 + 76u);
                                                    float4 v4307 = float4(_ht_4288.SampleCmpLevelZero(s1, float2(v4301, v4296), v4302), 0.0f, 0.0f, 0.0f);
                                                    float v4308 = v4307.x;
                                                    float4 v4309 = float4(_ht_4288.SampleCmpLevelZero(s1, float2(v4304, v4305), v4302), 0.0f, 0.0f, 0.0f);
                                                    float v4310 = v4309.x;
                                                    uint v4311 = (v27 >> (28u & 31u));
                                                    uint v4312 = (v4311 & 12u);
                                                    uint v4313 = (2147483584u - v4312);
                                                    uint v4314 = min(v4306, v4313);
                                                    uint v4315 = (v4314 + v4312);
                                                    float4 v4316 = float4(t0.Load<float>(v4315), 0.0f, 0.0f, 0.0f);
                                                    v4317 = v4316.x;
                                                    bool v4318 = (v4317 < v4252);
                                                    bool v4319 = (v4317 <= 0.0f);
                                                    v4320 = (v4294 + v4292);
                                                    float v4321 = (v4300 + v4298);
                                                    v4322 = (v4320 + v4308);
                                                    v4323 = (v4321 + v4310);
                                                    v4324 = (asfloat(0x3EAAAAABu) * v4322);
                                                    bool v4325 = (v4318 | v2037);
                                                    bool v4326 = (v4319 | v4325);
                                                    if (v4326)
                                                    {
                                                        uint v4592 = asuint(v4320);
                                                        float v4593 = (asfloat(0x3EAAAAABu) * v4323);
                                                        v4595 = v4324;
                                                        v4596 = v4593;
                                                        v4597 = v4592;
                                                        _go_4594 = true;
                                                    }
                                                    else
                                                    {
                                                        float v4328 = rcp(v4222);
                                                        v4329 = asuint(v4328);
                                                        float v4330 = (v4222 * v2039);
                                                        float v4331 = (v4222 * v2040);
                                                        float v4332 = (v4317 * v4330);
                                                        float v4333 = (v4328 * v4331);
                                                        bool v4334 = (v4331 == 0.0f);
                                                        float v4335 = (v4334 ? 0.0f : v4333);
                                                        float v4336 = (v4317 * v4331);
                                                        float v4337 = (v4328 * v4330);
                                                        bool v4338 = (v4330 == 0.0f);
                                                        float v4339 = (v4338 ? 0.0f : v4337);
                                                        float v4340 = (v4332 * v4210);
                                                        bool v4341 = (v4332 == 0.0f);
                                                        float v4342 = (v4341 ? 0.0f : v4340);
                                                        float v4343 = (v4317 * v4335);
                                                        float v4344 = (v4336 * v4210);
                                                        bool v4345 = (v4336 == 0.0f);
                                                        float v4346 = (v4345 ? 0.0f : v4344);
                                                        float v4347 = (v4317 * v4339);
                                                        float v4348 = mad(asfloat(0x3D100000u), v4342, v4224);
                                                        float v4349 = mad(asfloat(0xBDC80000u), v4342, v4224);
                                                        float v4350 = (v2040 - v2039);
                                                        float v4351 = mad(asfloat(0x3D100000u), v4343, v4223);
                                                        float v4352 = mad(asfloat(0xBDC80000u), v4343, v4223);
                                                        float v4353 = (v2040 + v2039);
                                                        float v4354 = mad(asfloat(0xBE440000u), v4347, v4223);
                                                        float v4355 = mad(asfloat(0x3E440000u), v4346, v4224);
                                                        float v4356 = (v4222 * v4350);
                                                        float v4357 = (asfloat(0x3EAB1811u) * v4353);
                                                        float v4358 = (v2039 - v2040);
                                                        uint v4359 = (v4206 & 134217727u);
                                                        Texture2D<float4> _ht_4361 = ResourceDescriptorHeap[v4359];
                                                        float4 v4364 = _ht_4361.SampleLevel(s2, float2(v4351, v4348), 0.0f);
                                                        float v4365 = v4364.x;
                                                        float v4366 = (v4357 * v4222);
                                                        float4 v4367 = _ht_4361.SampleLevel(s2, float2(v4352, v4349), 0.0f);
                                                        float v4368 = v4367.x;
                                                        float4 v4369 = _ht_4361.SampleLevel(s2, float2(v4354, v4355), 0.0f);
                                                        float v4370 = v4369.x;
                                                        float v4371 = (v4328 * v4356);
                                                        bool v4372 = (v4356 == 0.0f);
                                                        float v4373 = (v4372 ? 0.0f : v4371);
                                                        float v4374 = (v4317 * v4366);
                                                        float v4375 = (v4222 * v4358);
                                                        float v4376 = mad(asfloat(0x3EA20000u), v4347, v4223);
                                                        float v4377 = mad(asfloat(0xBEA20000u), v4346, v4224);
                                                        float v4378 = (v4317 * v4373);
                                                        float v4379 = (asfloat(0x3EEEF74Cu) * v4353);
                                                        float v4380 = mad(v4374, v4210, v4224);
                                                        float4 v4381 = _ht_4361.SampleLevel(s2, float2(v4376, v4377), 0.0f);
                                                        float v4382 = v4381.x;
                                                        float v4383 = (v4328 * v4375);
                                                        bool v4384 = (v4375 == 0.0f);
                                                        float v4385 = (v4384 ? 0.0f : v4383);
                                                        float v4386 = mad(asfloat(0x3EAB1811u), v4378, v4223);
                                                        float v4387 = (v4379 * v4222);
                                                        float v4388 = (asfloat(0x3F1F1333u) * v4353);
                                                        float v4389 = (v4317 * v4385);
                                                        float4 v4390 = _ht_4361.SampleLevel(s2, float2(v4386, v4380), 0.0f);
                                                        float v4391 = v4390.x;
                                                        float v4392 = (v4317 * v4387);
                                                        float v4393 = (v4317 * v4356);
                                                        float v4394 = (v4388 * v4222);
                                                        float v4395 = (asfloat(0x3F4C52B0u) * v4353);
                                                        float v4396 = (v4317 * v4375);
                                                        float v4397 = mad(asfloat(0x3EEEF74Cu), v4389, v4223);
                                                        float v4398 = -(v4392);
                                                        float v4399 = mad(v4210, v4398, v4224);
                                                        float v4400 = (v4394 * v4328);
                                                        bool v4401 = (v4394 == 0.0f);
                                                        float v4402 = (v4401 ? 0.0f : v4400);
                                                        float v4403 = (v4395 * v4222);
                                                        float v4404 = (v4210 * v4393);
                                                        bool v4405 = (v4393 == 0.0f);
                                                        float v4406 = (v4405 ? 0.0f : v4404);
                                                        float v4407 = (v4210 * v4396);
                                                        bool v4408 = (v4396 == 0.0f);
                                                        float v4409 = (v4408 ? 0.0f : v4407);
                                                        float4 v4410 = _ht_4361.SampleLevel(s2, float2(v4397, v4399), 0.0f);
                                                        float v4411 = v4410.x;
                                                        float v4412 = -(v4402);
                                                        float v4413 = mad(v4317, v4412, v4223);
                                                        float v4414 = (v4403 * v4328);
                                                        bool v4415 = (v4403 == 0.0f);
                                                        float v4416 = (v4415 ? 0.0f : v4414);
                                                        float v4417 = mad(asfloat(0x3F1F1333u), v4406, v4224);
                                                        float v4418 = mad(asfloat(0x3F4C52B0u), v4409, v4224);
                                                        float v4419 = mad(v4317, v4416, v4223);
                                                        float4 v4420 = _ht_4361.SampleLevel(s2, float2(v4413, v4417), 0.0f);
                                                        float v4421 = v4420.x;
                                                        float4 v4422 = _ht_4361.SampleLevel(s2, float2(v4419, v4418), 0.0f);
                                                        float v4423 = v4422.x;
                                                        float v4424 = asfloat(v1769);
                                                        float v4425 = abs(v4424);
                                                        float v4426 = mad(v4425, v2044, v4196);
                                                        float v4427 = min(asfloat(0x3CA3D70Au), v4426);
                                                        float v4428 = (v4427 * v1989);
                                                        float v4429 = mad(v4317, v4196, v4428);
                                                        float v4430 = mad(asfloat(0xBD100000u), v4429, v4229);
                                                        float v4431 = mad(asfloat(0xBDC80000u), v4429, v4229);
                                                        float v4432 = mad(asfloat(0xBE440000u), v4429, v4229);
                                                        float v4433 = mad(asfloat(0xBEA20000u), v4429, v4229);
                                                        float v4434 = mad(asfloat(0xBF290000u), v4429, v4229);
                                                        float v4435 = mad(asfloat(0xBF610000u), v4429, v4229);
                                                        bool v4436 = (v4430 > v4365);
                                                        bool v4437 = (v4431 > v4368);
                                                        bool v4438 = (v4432 > v4370);
                                                        v4439 = (v4436 & v1695);
                                                        float v4440 = mad(asfloat(0xBEF20000u), v4429, v4229);
                                                        v4441 = (v4437 & v1695);
                                                        float v4442 = (v4441 ? asfloat(0x3F670000u) : 0.0f);
                                                        float v4443 = (v4439 ? asfloat(0x3F770000u) : 0.0f);
                                                        float v4444 = (v4442 + v4443);
                                                        float v4445 = (v4443 * v4365);
                                                        bool v4446 = (v4433 > v4382);
                                                        v4447 = (v4438 & v1695);
                                                        float v4448 = mad(v4442, v4368, v4445);
                                                        uint v4449 = (v4441 ? 0u : 2u);
                                                        float v4450 = (v4447 ? asfloat(0x3F4F0000u) : 0.0f);
                                                        float v4451 = (v4444 + v4450);
                                                        bool v4452 = (v4440 > v4391);
                                                        v4453 = (v4446 & v1695);
                                                        float v4454 = mad(v4450, v4370, v4448);
                                                        float v4455 = (v4453 ? asfloat(0x3F2F0000u) : 0.0f);
                                                        float v4456 = (v4451 + v4455);
                                                        float v4457 = mad(v4455, v4382, v4454);
                                                        float v4458 = mad(asfloat(0xBF908000u), v4429, v4229);
                                                        bool v4459 = (v4434 > v4411);
                                                        v4460 = (v4452 & v1695);
                                                        float v4461 = (v4460 ? asfloat(0x3F070000u) : 0.0f);
                                                        float v4462 = (v4456 + v4461);
                                                        float v4463 = mad(v4461, v4391, v4457);
                                                        bool v4464 = (v4435 > v4421);
                                                        bool v4465 = (v4459 & v1695);
                                                        uint v4466 = (v4439 ? 1u : 0u);
                                                        uint v4467 = (v4453 ? 0u : 8u);
                                                        bool v4468 = (v4458 > v4423);
                                                        bool v4469 = (v4464 & v1695);
                                                        float v4470 = (v4465 ? asfloat(0x3EAE0000u) : 0.0f);
                                                        float v4471 = (v4462 + v4470);
                                                        float v4472 = mad(v4470, v4411, v4463);
                                                        uint v4473 = (v4449 | v4466);
                                                        uint v4474 = (v4447 ? 0u : 4u);
                                                        float v4475 = (v4469 ? asfloat(0x3DF80000u) : 0.0f);
                                                        float v4476 = (v4471 + v4475);
                                                        bool v4477 = (v4468 & v1695);
                                                        float v4478 = mad(v4475, v4421, v4472);
                                                        uint v4479 = (v4473 | v4474);
                                                        uint v4480 = (v4479 | v4467);
                                                        uint v4481 = (v4460 ? 0u : 16u);
                                                        uint v4482 = (v4465 ? 0u : 32u);
                                                        float v4483 = (v4477 ? asfloat(0xBE040000u) : 0.0f);
                                                        float v4484 = (v4476 + v4483);
                                                        float v4485 = mad(v4483, v4423, v4478);
                                                        uint v4486 = (v4469 ? 0u : 64u);
                                                        uint v4487 = (v4477 ? 0u : 128u);
                                                        uint v4488 = (v4480 | v4481);
                                                        v4489 = (v4488 | v4482);
                                                        float v4490 = max(asfloat(0x3727C5ACu), v4484);
                                                        bool v4491 = (0.0f < v4484);
                                                        bool v4492 = (0.0f > v4484);
                                                        bool v4493 = (v4491 | v4492);
                                                        float v4494 = (v4328 + v4328);
                                                        v4495 = (v4489 | v4486);
                                                        float v4496 = rcp(v4490);
                                                        float v4497 = (v4485 * v4496);
                                                        float v4498 = -(v4485);
                                                        float v4499 = mad(v4498, v4496, v4229);
                                                        v4500 = (v4495 | v4487);
                                                        float v4501 = max(asfloat(0x38D1B717u), v4497);
                                                        float v4502 = (v4317 * v4499);
                                                        bool v4503 = (1u == v4500);
                                                        float v4504 = rcp(v4501);
                                                        bool v4505 = (v4493 & v1695);
                                                        bool v4506 = (v4503 ? false : v1695);
                                                        uint v4507 = WaveActiveCountBits(v4506);
                                                        bool v4508 = (v4507 != 0u);
                                                        float v4509 = (v4505 ? v4502 : 0.0f);
                                                        v4510 = (v4509 * v4504);
                                                        bool v4511 = (v4508 != true);
                                                        bool v4512 = (v4510 <= v4494);
                                                        bool v4513 = (v4512 | v4511);
                                                        if (v4513)
                                                        {
                                                            v4583 = v4324;
                                                            v4584 = 0.0f;
                                                            v4585 = v4329;
                                                            v4586 = true;
                                                            _go_4582 = true;
                                                        }
                                                        else
                                                        {
                                                            float v4515 = rcp(v4317);
                                                            uint v4516 = (v4500 >> (7u & 31u));
                                                            uint v4517 = Ubfe(1u, 6u, v4495);
                                                            float v4518 = (v4510 * v4515);
                                                            bool v4519 = (v4510 == 0.0f);
                                                            float v4520 = (v4519 ? 0.0f : v4518);
                                                            float v4521 = saturate(v4520);
                                                            float v4522 = max(asfloat(0x3D000000u), v4521);
                                                            float v4523 = (v4522 * v4522);
                                                            float v4524 = min(asfloat(0x3AA20000u), v4523);
                                                            float v4525 = min(asfloat(0x3C1C4000u), v4523);
                                                            float v4526 = min(asfloat(0x3D161000u), v4523);
                                                            float v4527 = min(asfloat(0x3DCD0800u), v4523);
                                                            float v4528 = (asfloat(0xBA800000u) + v4524);
                                                            float v4529 = saturate(v4528);
                                                            float v4530 = (asfloat(0xBAA20000u) + v4525);
                                                            float v4531 = saturate(v4530);
                                                            float v4532 = (asfloat(0xBC1C4000u) + v4526);
                                                            float v4533 = saturate(v4532);
                                                            float v4534 = (asfloat(0xBD161000u) + v4527);
                                                            float v4535 = saturate(v4534);
                                                            float v4536 = (v4439 ? 0.0f : v4529);
                                                            float v4537 = mad(asfloat(0x39AAAAABu), v4322, v4536);
                                                            float v4538 = min(asfloat(0x3E64C400u), v4523);
                                                            float v4539 = (v4441 ? 0.0f : v4531);
                                                            float v4540 = (v4537 + v4539);
                                                            float v4541 = min(asfloat(0x3EDF2200u), v4523);
                                                            float v4542 = (asfloat(0xBDCD0800u) + v4538);
                                                            float v4543 = saturate(v4542);
                                                            uint v4544 = Ubfe(1u, 5u, v4489);
                                                            float v4545 = (v4447 ? 0.0f : v4533);
                                                            float v4546 = (v4540 + v4545);
                                                            float v4547 = min(asfloat(0x3F45C100u), v4523);
                                                            float v4548 = (asfloat(0xBE64C400u) + v4541);
                                                            float v4549 = saturate(v4548);
                                                            bool v4550 = (1u == v4544);
                                                            float v4551 = (v4453 ? 0.0f : v4535);
                                                            float v4552 = (v4546 + v4551);
                                                            float v4553 = (asfloat(0xBEDF2200u) + v4547);
                                                            float v4554 = saturate(v4553);
                                                            bool v4555 = (v4550 & v1695);
                                                            bool v4556 = (1u == v4517);
                                                            float v4557 = (v4460 ? 0.0f : v4543);
                                                            float v4558 = (v4552 + v4557);
                                                            float v4559 = min(asfloat(0x3FA32080u), v4523);
                                                            bool v4560 = (v4556 & v1695);
                                                            float v4561 = (v4560 ? v4554 : 0.0f);
                                                            float v4562 = (v4555 ? v4549 : 0.0f);
                                                            float v4563 = (v4558 + v4562);
                                                            v4565 = v4324;
                                                            v4566 = v4516;
                                                            v4567 = v4523;
                                                            v4568 = v4563;
                                                            v4569 = v4561;
                                                            v4570 = v4559;
                                                            v4571 = v4329;
                                                            _go_4564 = true;
                                                        }
                                                    }
                                                }
                                                else
                                                {
                                                    uint v4232 = asuint(v4218);
                                                    float v4233 = (v1974 * v2040);
                                                    float v4234 = (v1974 * v2039);
                                                    float v4235 = mad(v1974, v2039, v4223);
                                                    float v4236 = -(v1974);
                                                    float v4237 = mad(v4236, v2040, v4223);
                                                    float v4238 = mad(v4227, v4233, v4224);
                                                    float v4239 = -(v4227);
                                                    float v4240 = mad(v4239, v4234, v4224);
                                                    uint v4241 = (v4206 & 134217727u);
                                                    Texture2D<float4> _ht_4243 = ResourceDescriptorHeap[v4241];
                                                    float4 v4246 = float4(_ht_4243.SampleCmpLevelZero(s1, float2(v4235, v4238), v4229), 0.0f, 0.0f, 0.0f);
                                                    float v4247 = v4246.x;
                                                    float4 v4248 = float4(_ht_4243.SampleCmpLevelZero(s1, float2(v4237, v4240), v4229), 0.0f, 0.0f, 0.0f);
                                                    float v4249 = v4248.x;
                                                    v4599 = v4247;
                                                    v4600 = v4249;
                                                    v4601 = v4232;
                                                }
                                            }
                                            else
                                            {
                                                uint v2072 = (v1772 + 16u);
                                                uint v2073 = (v1772 + 32u);
                                                float v2074 = (v1792 + v1940);
                                                float v2075 = (v1791 + v1939);
                                                float v2076 = (v1793 + v1941);
                                                float v2077 = (v2074 + v1799);
                                                float v2078 = (v2075 + v1798);
                                                float v2079 = (v2076 + v1800);
                                                float v2080 = (v2077 * v1781);
                                                float v2081 = mad(v2078, v1780, v2080);
                                                uint v2082 = (v27 >> (28u & 31u));
                                                uint v2083 = (v2082 & 12u);
                                                uint v2084 = (2147483584u - v2083);
                                                uint v2085 = min(v2072, v2084);
                                                uint v2086 = (v2085 + v2083);
                                                float4 v2087 = float4(t0.Load<float2>(v2086), 0.0f, 0.0f);
                                                float v2088 = v2087.x;
                                                float v2089 = v2087.y;
                                                uint v2090 = (v1772 + 24u);
                                                uint v2091 = min(v2090, v2084);
                                                uint v2092 = (v2091 + v2083);
                                                float4 v2093 = float4(t0.Load<float2>(v2092), 0.0f, 0.0f);
                                                float v2094 = v2093.x;
                                                float v2095 = v2093.y;
                                                uint v2096 = min(v2073, v2084);
                                                uint v2097 = (v2096 + v2083);
                                                float4 v2098 = float4(t0.Load<float2>(v2097), 0.0f, 0.0f);
                                                float v2099 = v2098.x;
                                                float v2100 = v2098.y;
                                                float v2101 = mad(v2079, v1786, v2081);
                                                uint v2102 = (v1772 + 92u);
                                                float v2103 = (v2089 * v2077);
                                                float v2104 = (v2099 * v2077);
                                                uint v2105 = (v1772 + 100u);
                                                float v2106 = mad(v2088, v2078, v2103);
                                                float v2107 = mad(v2095, v2078, v2104);
                                                uint v2108 = min(v2102, v2084);
                                                uint v2109 = (v2108 + v2083);
                                                float4 v2110 = float4(t0.Load<float>(v2109), 0.0f, 0.0f, 0.0f);
                                                float v2111 = v2110.x;
                                                uint v2112 = min(v2105, v2084);
                                                uint v2113 = (v2112 + v2083);
                                                float4 v2114 = float4(t0.Load<float>(v2113), 0.0f, 0.0f, 0.0f);
                                                v2115 = v2114.x;
                                                uint v2116 = (v1772 + 4u);
                                                float v2117 = mad(v2094, v2079, v2106);
                                                v2118 = mad(v2100, v2079, v2107);
                                                uint v2119 = min(v2116, v2084);
                                                uint v2120 = (v2119 + v2083);
                                                float4 v2121 = float4(t0.Load<float>(v2120), 0.0f, 0.0f, 0.0f);
                                                float v2122 = v2121.x;
                                                v2123 = asuint(v2122);
                                                uint v2124 = Ubfe(1u, 6u, v2032);
                                                v2125 = (v2124 != 0u);
                                                float v2126 = (v2117 * v2117);
                                                float v2127 = mad(v2118, v2118, v2126);
                                                float v2128 = mad(v2101, v2101, v2127);
                                                float v2129 = sqrt(v2128);
                                                float v2130 = max(v2128, asfloat(0x00800000u));
                                                float v2131 = rsqrt(v2130);
                                                float v2132 = (v2129 - v2066);
                                                float v2133 = -(v2117);
                                                v2134 = (v2133 * v2131);
                                                float v2135 = -(v2118);
                                                v2136 = (v2135 * v2131);
                                                float v2137 = -(v2101);
                                                v2138 = (v2137 * v2131);
                                                float v2139 = -(v2115);
                                                v2140 = mad(v2111, v2132, v2139);
                                                bool v2141 = (v2036 != true);
                                                if (v2141)
                                                {
                                                    v2336 = (v1954 >> (30u & 31u));
                                                    uint v2337 = (v2336 & 2u);
                                                    v2338 = (v2337 == 0u);
                                                    bool v2339 = (v2336 != 1u);
                                                    bool v2340 = (v2339 & v2338);
                                                    if (v2340)
                                                    {
                                                        float v2373 = abs(v2138);
                                                        float v2374 = abs(v2134);
                                                        bool v2375 = (v2373 < v2374);
                                                        float v2376 = abs(v2136);
                                                        bool v2377 = (v2373 < v2376);
                                                        v2378 = (v2377 | v2375);
                                                        bool v2379 = (v2378 != true);
                                                        if (v2379)
                                                        {
                                                            uint v2417 = asuint(v2118);
                                                            v2419 = v2417;
                                                            v2420 = v1791;
                                                        }
                                                        else
                                                        {
                                                            uint v2381 = asuint(v2134);
                                                            uint v2382 = asuint(v2136);
                                                            uint v2383 = asuint(v2138);
                                                            uint v2384 = (2147483647u & v2381);
                                                            uint v2385 = (2147483647u & v2382);
                                                            uint v2386 = (2147483647u & v2383);
                                                            float v2387 = asfloat(v2385);
                                                            float v2388 = asfloat(v2384);
                                                            bool v2389 = (v2387 < v2388);
                                                            float v2390 = asfloat(v2386);
                                                            bool v2391 = (v2387 < v2390);
                                                            bool v2392 = (v2391 | v2389);
                                                            uint v2393 = (2147483648u & v2381);
                                                            uint v2394 = (1065353216u | v2393);
                                                            bool v2395 = (0.0f < v2134);
                                                            bool v2396 = (0.0f > v2134);
                                                            bool v2397 = (v2395 | v2396);
                                                            bool v2398 = (v2389 & v1695);
                                                            bool v2399 = (v2391 ? v1695 : v2398);
                                                            bool v2400 = (v2397 & v2399);
                                                            uint v2401 = (v2400 ? v2394 : 0u);
                                                            float v2402 = asfloat(v2401);
                                                            float v2403 = (0.0f - v2402);
                                                            uint v2404 = asuint(v2403);
                                                            uint v2405 = (2147483648u & v2382);
                                                            uint v2406 = (1065353216u | v2405);
                                                            bool v2407 = (0.0f < v2136);
                                                            bool v2408 = (0.0f > v2136);
                                                            bool v2409 = (v2407 | v2408);
                                                            uint v2410 = (v2392 ? v2404 : 0u);
                                                            bool v2411 = (v2409 & v1695);
                                                            uint v2412 = (v2411 ? v2406 : 0u);
                                                            float v2413 = asfloat(v2412);
                                                            float v2414 = (0.0f - v2413);
                                                            float v2415 = (v2392 ? 0.0f : v2414);
                                                            v2419 = v2410;
                                                            v2420 = v2415;
                                                        }
                                                        uint v2421 = asuint(v2138);
                                                        uint v2422 = (2147483648u & v2421);
                                                        uint v2423 = (1065353216u | v2422);
                                                        bool v2424 = (0.0f < v2138);
                                                        bool v2425 = (0.0f > v2138);
                                                        bool v2426 = (v2424 | v2425);
                                                        uint v2427 = (v2378 ? v2419 : 0u);
                                                        bool v2428 = (v2426 & v1695);
                                                        uint v2429 = (v2428 ? v2423 : 0u);
                                                        float v2430 = asfloat(v2429);
                                                        float v2431 = (0.0f - v2430);
                                                        float v2432 = (v2378 ? v2420 : v2431);
                                                        v2434 = v2427;
                                                        v2435 = v2432;
                                                        v2436 = 0.0f;
                                                    }
                                                    else
                                                    {
                                                        uint v2342 = (v1772 + 64u);
                                                        uint v2343 = (v27 >> (28u & 31u));
                                                        uint v2344 = (v2343 & 12u);
                                                        uint v2345 = (2147483584u - v2344);
                                                        uint v2346 = min(v2342, v2345);
                                                        uint v2347 = (v2346 + v2344);
                                                        float4 v2348 = float4(t0.Load<float2>(v2347), 0.0f, 0.0f);
                                                        float v2349 = v2348.x;
                                                        float v2350 = v2348.y;
                                                        uint v2351 = (v1772 + 72u);
                                                        uint v2352 = min(v2351, v2345);
                                                        uint v2353 = (v2352 + v2344);
                                                        float4 v2354 = float4(t0.Load<float>(v2353), 0.0f, 0.0f, 0.0f);
                                                        float v2355 = v2354.x;
                                                        float v2356 = (v2350 * v2136);
                                                        float v2357 = mad(v2349, v2134, v2356);
                                                        float v2358 = mad(v2355, v2138, v2357);
                                                        float v2359 = -(v2358);
                                                        float v2360 = mad(v2359, v2136, v2350);
                                                        float v2361 = mad(v2359, v2134, v2349);
                                                        float v2362 = mad(v2359, v2138, v2355);
                                                        float v2363 = (v2360 * v2360);
                                                        float v2364 = mad(v2361, v2361, v2363);
                                                        float v2365 = mad(v2362, v2362, v2364);
                                                        float v2366 = max(v2365, asfloat(0x00800000u));
                                                        float v2367 = rsqrt(v2366);
                                                        float v2368 = (v2361 * v2367);
                                                        float v2369 = (v2360 * v2367);
                                                        float v2370 = (v2362 * v2367);
                                                        uint v2371 = asuint(v2370);
                                                        v2434 = v2371;
                                                        v2435 = v2368;
                                                        v2436 = v2369;
                                                    }
                                                    v2437 = asfloat(v2434);
                                                    float v2438 = (v2437 * v2134);
                                                    float v2439 = (v2436 * v2138);
                                                    bool v2440 = (v2125 & v1695);
                                                    v2441 = (v2440 ? 1u : 0u);
                                                    float v2442 = -(v2438);
                                                    v2443 = mad(v2435, v2138, v2442);
                                                    float v2444 = (v2435 * v2136);
                                                    float v2445 = -(v2439);
                                                    v2446 = mad(v2437, v2136, v2445);
                                                    float v2447 = (v2443 * v2443);
                                                    float v2448 = -(v2444);
                                                    v2449 = mad(v2436, v2134, v2448);
                                                    float v2450 = asfloat(v2067);
                                                    float v2451 = (v2450 + v2450);
                                                    float v2452 = mad(v2446, v2446, v2447);
                                                    float v2453 = (v2039 * v2451);
                                                    float v2454 = (v2040 * v2451);
                                                    uint v2455 = (v1772 + 76u);
                                                    float v2456 = mad(v2449, v2449, v2452);
                                                    float v2457 = (v2453 * v2436);
                                                    float v2458 = (v2454 * v2443);
                                                    float v2459 = (v2454 * v2446);
                                                    v2460 = rsqrt(v2456);
                                                    float v2461 = (v2453 * v2435);
                                                    float v2462 = (v2454 * v2449);
                                                    float v2463 = (v2453 * v2437);
                                                    float v2464 = (v2458 * v2460);
                                                    bool v2465 = (v2458 == 0.0f);
                                                    float v2466 = (v2465 ? 0.0f : v2464);
                                                    float v2467 = (v2459 * v2460);
                                                    bool v2468 = (v2459 == 0.0f);
                                                    float v2469 = (v2468 ? 0.0f : v2467);
                                                    float v2470 = mad(v2459, v2460, v2461);
                                                    float v2471 = mad(v2458, v2460, v2457);
                                                    float v2472 = mad(v2462, v2460, v2463);
                                                    float v2473 = -(v2466);
                                                    float v2474 = mad(v2453, v2436, v2473);
                                                    float v2475 = (v2462 * v2460);
                                                    bool v2476 = (v2462 == 0.0f);
                                                    float v2477 = (v2476 ? 0.0f : v2475);
                                                    float v2478 = -(v2469);
                                                    float v2479 = mad(v2453, v2435, v2478);
                                                    float v2480 = (v2471 + v2136);
                                                    float v2481 = (v2471 * v2471);
                                                    float v2482 = (v2470 + v2134);
                                                    float v2483 = (v2472 + v2138);
                                                    float v2484 = -(v2477);
                                                    float v2485 = mad(v2453, v2437, v2484);
                                                    float v2486 = (0.5f * v2474);
                                                    float v2487 = mad(v2470, v2470, v2481);
                                                    float v2488 = mad(0.5f, v2479, v2134);
                                                    float v2489 = abs(v2482);
                                                    float v2490 = abs(v2480);
                                                    float v2491 = abs(v2483);
                                                    bool v2492 = (v2491 >= v2489);
                                                    bool v2493 = (v2491 >= v2490);
                                                    bool v2494 = (v2492 & v2493);
                                                    bool v2495 = (v2490 >= v2489);
                                                    bool v2496 = (v2483 < 0.0f);
                                                    bool v2497 = (v2480 < 0.0f);
                                                    bool v2498 = (v2482 < 0.0f);
                                                    float v2499 = (v2496 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2500 = (v2497 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2501 = (v2498 ? 1.0f : 0.0f);
                                                    float v2502 = (v2495 ? v2500 : v2501);
                                                    float v2503 = (v2494 ? v2499 : v2502);
                                                    float v2504 = (v2495 ? v2480 : v2482);
                                                    float v2505 = (v2494 ? v2483 : v2504);
                                                    float v2506 = (v2505 * 2.0f);
                                                    float v2507 = -(v2480);
                                                    float v2508 = -(v2483);
                                                    float v2509 = (v2497 ? v2508 : v2483);
                                                    float v2510 = (v2495 ? v2509 : v2507);
                                                    float v2511 = (v2494 ? v2507 : v2510);
                                                    float v2512 = -(v2482);
                                                    float v2513 = (v2496 ? v2512 : v2482);
                                                    float v2514 = (v2498 ? v2483 : v2508);
                                                    float v2515 = (v2495 ? v2482 : v2514);
                                                    float v2516 = (v2494 ? v2513 : v2515);
                                                    float v2517 = (v2486 * v2486);
                                                    float v2518 = (0.5f * v2479);
                                                    float v2519 = mad(0.5f, v2474, v2136);
                                                    float v2520 = mad(0.5f, v2485, v2138);
                                                    float v2521 = (0.5f * v2485);
                                                    float v2522 = mad(v2472, v2472, v2487);
                                                    float v2523 = mad(v2518, v2518, v2517);
                                                    float v2524 = -(v2457);
                                                    float v2525 = mad(v2458, v2460, v2524);
                                                    float v2526 = abs(v2488);
                                                    float v2527 = abs(v2519);
                                                    float v2528 = abs(v2520);
                                                    bool v2529 = (v2528 >= v2526);
                                                    bool v2530 = (v2528 >= v2527);
                                                    bool v2531 = (v2529 & v2530);
                                                    bool v2532 = (v2527 >= v2526);
                                                    float v2533 = (v2532 ? v2519 : v2488);
                                                    float v2534 = (v2531 ? v2520 : v2533);
                                                    float v2535 = (v2534 * 2.0f);
                                                    float v2536 = abs(v2506);
                                                    float v2537 = rcp(v2536);
                                                    float v2538 = -(v2458);
                                                    float v2539 = mad(v2538, v2460, v2524);
                                                    float v2540 = mad(v2521, v2521, v2523);
                                                    bool v2541 = (v2520 < 0.0f);
                                                    bool v2542 = (v2519 < 0.0f);
                                                    bool v2543 = (v2488 < 0.0f);
                                                    float v2544 = (v2541 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2545 = (v2542 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2546 = (v2543 ? 1.0f : 0.0f);
                                                    float v2547 = (v2532 ? v2545 : v2546);
                                                    float v2548 = (v2531 ? v2544 : v2547);
                                                    float v2549 = (asfloat(0x3E800000u) * v2525);
                                                    float v2550 = abs(v2535);
                                                    float v2551 = rcp(v2550);
                                                    uint v2552 = (uint)(v2503);
                                                    float v2553 = -(v2461);
                                                    float v2554 = mad(v2459, v2460, v2553);
                                                    uint v2555 = (uint)(v2548);
                                                    float v2556 = -(v2519);
                                                    float v2557 = -(v2520);
                                                    float v2558 = (v2542 ? v2557 : v2520);
                                                    float v2559 = (v2532 ? v2558 : v2556);
                                                    float v2560 = (v2531 ? v2556 : v2559);
                                                    float v2561 = sqrt(v2522);
                                                    float v2562 = -(v2488);
                                                    float v2563 = (v2541 ? v2562 : v2488);
                                                    float v2564 = (v2543 ? v2520 : v2557);
                                                    float v2565 = (v2532 ? v2488 : v2564);
                                                    float v2566 = (v2531 ? v2563 : v2565);
                                                    float v2567 = -(v2459);
                                                    float v2568 = mad(v2567, v2460, v2553);
                                                    float v2569 = (v2539 * v2539);
                                                    uint v2570 = (v2552 >> (v2441 & 31u));
                                                    float v2571 = sqrt(v2540);
                                                    uint v2572 = (v2555 >> (v2441 & 31u));
                                                    float v2573 = -(v2463);
                                                    float v2574 = mad(v2462, v2460, v2573);
                                                    float v2575 = mad(v2537, v2516, 0.5f);
                                                    float v2576 = mad(v2537, v2511, 0.5f);
                                                    float v2577 = mad(v2551, v2566, 0.5f);
                                                    float v2578 = mad(v2568, v2568, v2569);
                                                    float v2579 = -(v2462);
                                                    float v2580 = mad(v2579, v2460, v2573);
                                                    float v2581 = (asfloat(0x3E800000u) * v2554);
                                                    float v2582 = (v2549 * v2549);
                                                    float v2583 = mad(v2551, v2560, 0.5f);
                                                    float v2584 = (float)(v2570);
                                                    float v2585 = mad(v2580, v2580, v2578);
                                                    float v2586 = mad(v2561, v2065, v2140);
                                                    float v2587 = mad(v2581, v2581, v2582);
                                                    float v2588 = (asfloat(0x3E800000u) * v2574);
                                                    float v2589 = mad(v2571, v2065, v2140);
                                                    float v2590 = (float)(v2572);
                                                    float v2591 = mad(asfloat(0x3E800000u), v2554, v2134);
                                                    float v2592 = mad(asfloat(0x3E800000u), v2525, v2136);
                                                    float v2593 = mad(asfloat(0x3E800000u), v2574, v2138);
                                                    float v2594 = (v2568 + v2134);
                                                    float v2595 = (v2539 + v2136);
                                                    float v2596 = (v2580 + v2138);
                                                    float v2597 = mad(v2588, v2588, v2587);
                                                    uint v2598 = (v2123 & 134217727u);
                                                    Texture2DArray<float4> _ht_2600 = ResourceDescriptorHeap[v2598];
                                                    float4 v2603 = float4(_ht_2600.SampleCmpLevelZero(s1, float3(v2575, v2576, v2584), v2586), 0.0f, 0.0f, 0.0f);
                                                    float v2604 = v2603.x;
                                                    float4 v2605 = float4(_ht_2600.SampleCmpLevelZero(s1, float3(v2577, v2583, v2590), v2589), 0.0f, 0.0f, 0.0f);
                                                    float v2606 = v2605.x;
                                                    float v2607 = (0.5f * v2525);
                                                    float v2608 = abs(v2594);
                                                    float v2609 = abs(v2595);
                                                    float v2610 = abs(v2596);
                                                    bool v2611 = (v2610 >= v2608);
                                                    bool v2612 = (v2610 >= v2609);
                                                    bool v2613 = (v2611 & v2612);
                                                    bool v2614 = (v2609 >= v2608);
                                                    float v2615 = (v2614 ? v2595 : v2594);
                                                    float v2616 = (v2613 ? v2596 : v2615);
                                                    float v2617 = (v2616 * 2.0f);
                                                    float v2618 = abs(v2591);
                                                    float v2619 = abs(v2592);
                                                    float v2620 = abs(v2593);
                                                    bool v2621 = (v2620 >= v2618);
                                                    bool v2622 = (v2620 >= v2619);
                                                    bool v2623 = (v2621 & v2622);
                                                    bool v2624 = (v2619 >= v2618);
                                                    float v2625 = (v2624 ? v2592 : v2591);
                                                    float v2626 = (v2623 ? v2593 : v2625);
                                                    float v2627 = (v2626 * 2.0f);
                                                    bool v2628 = (v2596 < 0.0f);
                                                    bool v2629 = (v2595 < 0.0f);
                                                    bool v2630 = (v2594 < 0.0f);
                                                    float v2631 = (v2628 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2632 = (v2629 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2633 = (v2630 ? 1.0f : 0.0f);
                                                    float v2634 = (v2614 ? v2632 : v2633);
                                                    float v2635 = (v2613 ? v2631 : v2634);
                                                    float v2636 = -(v2594);
                                                    float v2637 = -(v2596);
                                                    float v2638 = (v2628 ? v2636 : v2594);
                                                    float v2639 = (v2630 ? v2596 : v2637);
                                                    float v2640 = (v2614 ? v2594 : v2639);
                                                    float v2641 = (v2613 ? v2638 : v2640);
                                                    float v2642 = (v2607 * v2607);
                                                    float v2643 = abs(v2617);
                                                    float v2644 = rcp(v2643);
                                                    float v2645 = (0.5f * v2574);
                                                    uint v2646 = (uint)(v2635);
                                                    float v2647 = mad(0.5f, v2525, v2136);
                                                    float v2648 = mad(0.5f, v2574, v2138);
                                                    float v2649 = abs(v2627);
                                                    float v2650 = rcp(v2649);
                                                    float v2651 = (0.5f * v2554);
                                                    float v2652 = mad(0.5f, v2554, v2134);
                                                    float v2653 = -(v2595);
                                                    float v2654 = (v2629 ? v2637 : v2596);
                                                    float v2655 = (v2614 ? v2654 : v2653);
                                                    float v2656 = (v2613 ? v2653 : v2655);
                                                    uint v2657 = (v2646 >> (v2441 & 31u));
                                                    bool v2658 = (v2593 < 0.0f);
                                                    bool v2659 = (v2592 < 0.0f);
                                                    bool v2660 = (v2591 < 0.0f);
                                                    float v2661 = (v2658 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2662 = (v2659 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2663 = (v2660 ? 1.0f : 0.0f);
                                                    float v2664 = (v2624 ? v2662 : v2663);
                                                    float v2665 = (v2623 ? v2661 : v2664);
                                                    float v2666 = mad(v2651, v2651, v2642);
                                                    float v2667 = (asfloat(0x3E800000u) * v2474);
                                                    float v2668 = -(v2591);
                                                    float v2669 = -(v2593);
                                                    float v2670 = (v2658 ? v2668 : v2591);
                                                    float v2671 = (v2660 ? v2593 : v2669);
                                                    float v2672 = (v2624 ? v2591 : v2671);
                                                    float v2673 = (v2623 ? v2670 : v2672);
                                                    float v2674 = -(v2592);
                                                    float v2675 = (v2659 ? v2669 : v2593);
                                                    float v2676 = (v2624 ? v2675 : v2674);
                                                    float v2677 = (v2623 ? v2674 : v2676);
                                                    float v2678 = abs(v2652);
                                                    float v2679 = abs(v2647);
                                                    float v2680 = abs(v2648);
                                                    bool v2681 = (v2680 >= v2678);
                                                    bool v2682 = (v2680 >= v2679);
                                                    bool v2683 = (v2681 & v2682);
                                                    bool v2684 = (v2679 >= v2678);
                                                    bool v2685 = (v2648 < 0.0f);
                                                    bool v2686 = (v2647 < 0.0f);
                                                    bool v2687 = (v2652 < 0.0f);
                                                    float v2688 = (v2685 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2689 = (v2686 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2690 = (v2687 ? 1.0f : 0.0f);
                                                    float v2691 = (v2684 ? v2689 : v2690);
                                                    float v2692 = (v2683 ? v2688 : v2691);
                                                    float v2693 = mad(v2645, v2645, v2666);
                                                    float v2694 = mad(v2644, v2641, 0.5f);
                                                    float v2695 = (asfloat(0x3E800000u) * v2479);
                                                    float v2696 = (v2667 * v2667);
                                                    float v2697 = sqrt(v2585);
                                                    float v2698 = mad(v2644, v2656, 0.5f);
                                                    float v2699 = (v2684 ? v2647 : v2652);
                                                    float v2700 = (v2683 ? v2648 : v2699);
                                                    float v2701 = (v2700 * 2.0f);
                                                    float v2702 = mad(asfloat(0x3E800000u), v2474, v2136);
                                                    uint v2703 = (uint)(v2692);
                                                    float v2704 = mad(asfloat(0x3E800000u), v2479, v2134);
                                                    float v2705 = (asfloat(0x3E800000u) * v2485);
                                                    float v2706 = mad(v2695, v2695, v2696);
                                                    float v2707 = mad(asfloat(0x3E800000u), v2485, v2138);
                                                    uint v2708 = (v2703 >> (v2441 & 31u));
                                                    float v2709 = sqrt(v2693);
                                                    float v2710 = -(v2652);
                                                    float v2711 = -(v2648);
                                                    float v2712 = (v2685 ? v2710 : v2652);
                                                    float v2713 = (v2687 ? v2648 : v2711);
                                                    float v2714 = (v2684 ? v2652 : v2713);
                                                    float v2715 = (v2683 ? v2712 : v2714);
                                                    float v2716 = -(v2647);
                                                    float v2717 = (v2686 ? v2711 : v2648);
                                                    float v2718 = (v2684 ? v2717 : v2716);
                                                    float v2719 = (v2683 ? v2716 : v2718);
                                                    float v2720 = abs(v2704);
                                                    float v2721 = abs(v2702);
                                                    float v2722 = abs(v2707);
                                                    bool v2723 = (v2722 >= v2720);
                                                    bool v2724 = (v2722 >= v2721);
                                                    bool v2725 = (v2723 & v2724);
                                                    bool v2726 = (v2721 >= v2720);
                                                    float v2727 = (v2726 ? v2702 : v2704);
                                                    float v2728 = (v2725 ? v2707 : v2727);
                                                    float v2729 = (v2728 * 2.0f);
                                                    bool v2730 = (v2707 < 0.0f);
                                                    bool v2731 = (v2702 < 0.0f);
                                                    bool v2732 = (v2704 < 0.0f);
                                                    float v2733 = (v2730 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2734 = (v2731 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2735 = (v2732 ? 1.0f : 0.0f);
                                                    float v2736 = (v2726 ? v2734 : v2735);
                                                    float v2737 = (v2725 ? v2733 : v2736);
                                                    float v2738 = abs(v2701);
                                                    float v2739 = rcp(v2738);
                                                    float v2740 = mad(v2705, v2705, v2706);
                                                    uint v2741 = (uint)(v2665);
                                                    float v2742 = mad(v2697, v2065, v2140);
                                                    float v2743 = (float)(v2657);
                                                    float v2744 = sqrt(v2597);
                                                    uint v2745 = (uint)(v2737);
                                                    uint v2746 = (v2741 >> (v2441 & 31u));
                                                    float v2747 = mad(v2709, v2065, v2140);
                                                    float4 v2748 = float4(_ht_2600.SampleCmpLevelZero(s1, float3(v2694, v2698, v2743), v2742), 0.0f, 0.0f, 0.0f);
                                                    float v2749 = v2748.x;
                                                    float v2750 = sqrt(v2740);
                                                    uint v2751 = (v2745 >> (v2441 & 31u));
                                                    float v2752 = mad(v2739, v2715, 0.5f);
                                                    float v2753 = mad(v2739, v2719, 0.5f);
                                                    float v2754 = (float)(v2708);
                                                    float v2755 = abs(v2729);
                                                    float v2756 = rcp(v2755);
                                                    float v2757 = -(v2704);
                                                    float v2758 = -(v2707);
                                                    float v2759 = (v2730 ? v2757 : v2704);
                                                    float v2760 = (v2732 ? v2707 : v2758);
                                                    float v2761 = (v2726 ? v2704 : v2760);
                                                    float v2762 = (v2725 ? v2759 : v2761);
                                                    float v2763 = -(v2702);
                                                    float v2764 = (v2731 ? v2758 : v2707);
                                                    float v2765 = (v2726 ? v2764 : v2763);
                                                    float v2766 = (v2725 ? v2763 : v2765);
                                                    float v2767 = mad(v2744, v2065, v2140);
                                                    float4 v2768 = float4(_ht_2600.SampleCmpLevelZero(s1, float3(v2752, v2753, v2754), v2747), 0.0f, 0.0f, 0.0f);
                                                    float v2769 = v2768.x;
                                                    float v2770 = mad(v2650, v2673, 0.5f);
                                                    float v2771 = mad(v2750, v2065, v2140);
                                                    float v2772 = (float)(v2751);
                                                    float v2773 = mad(v2650, v2677, 0.5f);
                                                    float v2774 = (float)(v2746);
                                                    float v2775 = mad(v2756, v2762, 0.5f);
                                                    float v2776 = mad(v2756, v2766, 0.5f);
                                                    float4 v2777 = float4(_ht_2600.SampleCmpLevelZero(s1, float3(v2775, v2776, v2772), v2771), 0.0f, 0.0f, 0.0f);
                                                    float v2778 = v2777.x;
                                                    float4 v2779 = float4(_ht_2600.SampleCmpLevelZero(s1, float3(v2770, v2773, v2774), v2767), 0.0f, 0.0f, 0.0f);
                                                    float v2780 = v2779.x;
                                                    uint v2781 = (v27 >> (28u & 31u));
                                                    uint v2782 = (v2781 & 12u);
                                                    uint v2783 = (2147483584u - v2782);
                                                    uint v2784 = min(v2455, v2783);
                                                    uint v2785 = (v2784 + v2782);
                                                    float4 v2786 = float4(t0.Load<float>(v2785), 0.0f, 0.0f, 0.0f);
                                                    v2787 = v2786.x;
                                                    uint v2788 = (v1772 + 80u);
                                                    uint v2789 = min(v2788, v2783);
                                                    uint v2790 = (v2789 + v2782);
                                                    float4 v2791 = float4(t0.Load<float>(v2790), 0.0f, 0.0f, 0.0f);
                                                    v2792 = v2791.x;
                                                    v2793 = max(v2787, v2792);
                                                    bool v2794 = (v2450 > v2793);
                                                    bool v2795 = (0.0f >= v2793);
                                                    float v2796 = (v2769 + v2749);
                                                    float v2797 = (v2606 + v2604);
                                                    v2798 = (v2796 + v2778);
                                                    v2799 = (v2797 + v2780);
                                                    v2800 = (asfloat(0x3EAAAAABu) * v2799);
                                                    bool v2801 = (v2794 | v2037);
                                                    bool v2802 = (v2795 | v2801);
                                                    if (v2802)
                                                    {
                                                        float v4150 = (asfloat(0x3EAAAAABu) * v2798);
                                                        v4595 = v2800;
                                                        v4596 = v4150;
                                                        v4597 = v2434;
                                                        _go_4594 = true;
                                                    }
                                                    else
                                                    {
                                                        bool _go_4089 = false;
                                                        float v2804 = asfloat(v1769);
                                                        float v2805 = abs(v2804);
                                                        float v2806 = mad(v2805, v2044, v2115);
                                                        uint v2807 = Ubfe(1u, 4u, v2032);
                                                        float v2808 = min(asfloat(0x3CA3D70Au), v2806);
                                                        bool v2809 = (v2807 == 0u);
                                                        v2810 = (v2808 * v1989);
                                                        if (v2809)
                                                        {
                                                            v3490 = (v2336 == 2u);
                                                            bool v3491 = (v3490 != true);
                                                            if (v3491)
                                                            {
                                                                v3551 = 0.0f;
                                                                v3552 = 0.0f;
                                                                v3553 = 0.0f;
                                                            }
                                                            else
                                                            {
                                                                uint v3493 = (v1772 + 16u);
                                                                uint v3494 = (v1772 + 48u);
                                                                uint v3495 = (v27 >> (28u & 31u));
                                                                uint v3496 = (v3495 & 12u);
                                                                uint v3497 = (2147483584u - v3496);
                                                                uint v3498 = min(v3493, v3497);
                                                                uint v3499 = (v3498 + v3496);
                                                                float4 v3500 = float4(t0.Load<float2>(v3499), 0.0f, 0.0f);
                                                                float v3501 = v3500.x;
                                                                float v3502 = v3500.y;
                                                                uint v3503 = (v1772 + 24u);
                                                                uint v3504 = min(v3503, v3497);
                                                                uint v3505 = (v3504 + v3496);
                                                                float4 v3506 = float4(t0.Load<float2>(v3505), 0.0f, 0.0f);
                                                                float v3507 = v3506.x;
                                                                float v3508 = v3506.y;
                                                                uint v3509 = (v1772 + 32u);
                                                                uint v3510 = min(v3509, v3497);
                                                                uint v3511 = (v3510 + v3496);
                                                                float4 v3512 = float4(t0.Load<float2>(v3511), 0.0f, 0.0f);
                                                                float v3513 = v3512.x;
                                                                float v3514 = v3512.y;
                                                                uint v3515 = (v1772 + 40u);
                                                                uint v3516 = min(v3515, v3497);
                                                                uint v3517 = (v3516 + v3496);
                                                                float4 v3518 = float4(t0.Load<float2>(v3517), 0.0f, 0.0f);
                                                                float v3519 = v3518.x;
                                                                float v3520 = v3518.y;
                                                                uint v3521 = min(v3494, v3497);
                                                                uint v3522 = (v3521 + v3496);
                                                                float4 v3523 = float4(t0.Load<float>(v3522), 0.0f, 0.0f, 0.0f);
                                                                float v3524 = v3523.x;
                                                                float v3525 = (v3513 * v1980);
                                                                float v3526 = (v3502 * v1980);
                                                                float v3527 = (v3520 * v1980);
                                                                float v3528 = mad(v3508, v1979, v3525);
                                                                float v3529 = mad(v3501, v1979, v3526);
                                                                float v3530 = mad(v3519, v1979, v3527);
                                                                float v3531 = mad(v3514, v1981, v3528);
                                                                float v3532 = mad(v3507, v1981, v3529);
                                                                float v3533 = mad(v3524, v1981, v3530);
                                                                float v3534 = (v3531 * v2436);
                                                                float v3535 = mad(v3532, v2435, v3534);
                                                                float v3536 = mad(v3533, v2437, v3535);
                                                                float v3537 = -(v3536);
                                                                float v3538 = mad(v3537, v2436, v3531);
                                                                float v3539 = mad(v3537, v2435, v3532);
                                                                float v3540 = mad(v3537, v2437, v3533);
                                                                float v3541 = (v3538 * v3538);
                                                                float v3542 = mad(v3539, v3539, v3541);
                                                                float v3543 = mad(v3540, v3540, v3542);
                                                                float v3544 = max(v3543, asfloat(0x00800000u));
                                                                float v3545 = rsqrt(v3544);
                                                                float v3546 = (v3538 * v3545);
                                                                float v3547 = (v3539 * v3545);
                                                                float v3548 = (v3540 * v3545);
                                                                v3551 = v3546;
                                                                v3552 = v3547;
                                                                v3553 = v3548;
                                                            }
                                                            uint v3554 = Ubfe(8u, 8u, v2032);
                                                            uint v3555 = (v3554 << (7u & 31u));
                                                            float v3556 = (float)(v3555);
                                                            float v3557 = rcp(v3556);
                                                            float v3558 = (v3556 * v2039);
                                                            float v3559 = (v3556 * v2040);
                                                            float v3560 = (v2787 * v3559);
                                                            bool v3561 = (v2336 == 3u);
                                                            float v3562 = (v2338 ? v2787 : v2792);
                                                            float v3563 = (v3562 * v3558);
                                                            float v3564 = (v2460 * v2446);
                                                            bool v3565 = (v2446 == 0.0f);
                                                            float v3566 = (v3565 ? 0.0f : v3564);
                                                            float v3567 = (v3561 ? asfloat(0x3F7759DFu) : 1.0f);
                                                            float v3568 = (asfloat(0x3D100000u) * v3567);
                                                            float v3569 = (v3560 * v3557);
                                                            bool v3570 = (v3560 == 0.0f);
                                                            float v3571 = (v3570 ? 0.0f : v3569);
                                                            float v3572 = (v2460 * v2443);
                                                            bool v3573 = (v2443 == 0.0f);
                                                            float v3574 = (v3573 ? 0.0f : v3572);
                                                            float v3575 = (v2460 * v2449);
                                                            bool v3576 = (v2449 == 0.0f);
                                                            float v3577 = (v3576 ? 0.0f : v3575);
                                                            float v3578 = (v3563 * v3557);
                                                            bool v3579 = (v3563 == 0.0f);
                                                            float v3580 = (v3579 ? 0.0f : v3578);
                                                            bool v3581 = (v3490 & v1695);
                                                            float v3582 = (v3581 ? v3552 : v3566);
                                                            float v3583 = (v3568 * v3571);
                                                            float v3584 = (v3581 ? v3551 : v3574);
                                                            float v3585 = (v3581 ? v3553 : v3577);
                                                            float v3586 = (v3568 * v3580);
                                                            float v3587 = mad(v3583, v2435, v2134);
                                                            float v3588 = mad(v3583, v2436, v2136);
                                                            float v3589 = mad(v3583, v2437, v2138);
                                                            float v3590 = (v3561 ? asfloat(0xBF7759DFu) : -1.0f);
                                                            float v3591 = (asfloat(0x3DC80000u) * v3590);
                                                            float v3592 = mad(v3582, v3586, v3587);
                                                            float v3593 = mad(v3584, v3586, v3588);
                                                            float v3594 = mad(v3585, v3586, v3589);
                                                            float v3595 = (v3562 * v3559);
                                                            float v3596 = (v2787 * v3558);
                                                            float v3597 = (asfloat(0x3E440000u) * v3567);
                                                            float v3598 = abs(v3592);
                                                            float v3599 = abs(v3593);
                                                            float v3600 = abs(v3594);
                                                            bool v3601 = (v3600 >= v3598);
                                                            bool v3602 = (v3600 >= v3599);
                                                            bool v3603 = (v3601 & v3602);
                                                            bool v3604 = (v3599 >= v3598);
                                                            float v3605 = (v3604 ? v3593 : v3592);
                                                            float v3606 = (v3603 ? v3594 : v3605);
                                                            float v3607 = (v3606 * 2.0f);
                                                            bool v3608 = (v3594 < 0.0f);
                                                            bool v3609 = (v3593 < 0.0f);
                                                            bool v3610 = (v3592 < 0.0f);
                                                            float v3611 = (v3608 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3612 = (v3609 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3613 = (v3610 ? 1.0f : 0.0f);
                                                            float v3614 = (v3604 ? v3612 : v3613);
                                                            float v3615 = (v3603 ? v3611 : v3614);
                                                            float v3616 = -(v3592);
                                                            float v3617 = -(v3594);
                                                            float v3618 = (v3608 ? v3616 : v3592);
                                                            float v3619 = (v3610 ? v3594 : v3617);
                                                            float v3620 = (v3604 ? v3592 : v3619);
                                                            float v3621 = (v3603 ? v3618 : v3620);
                                                            float v3622 = -(v3593);
                                                            float v3623 = (v3609 ? v3617 : v3594);
                                                            float v3624 = (v3604 ? v3623 : v3622);
                                                            float v3625 = (v3603 ? v3622 : v3624);
                                                            float v3626 = (v3591 * v3571);
                                                            float v3627 = abs(v3607);
                                                            float v3628 = rcp(v3627);
                                                            uint v3629 = (uint)(v3615);
                                                            float v3630 = (v3596 * v3557);
                                                            bool v3631 = (v3596 == 0.0f);
                                                            float v3632 = (v3631 ? 0.0f : v3630);
                                                            uint v3633 = (v3629 >> (v2441 & 31u));
                                                            float v3634 = (v3595 * v3557);
                                                            bool v3635 = (v3595 == 0.0f);
                                                            float v3636 = (v3635 ? 0.0f : v3634);
                                                            float v3637 = (v2040 - v2039);
                                                            float v3638 = mad(v3628, v3621, 0.5f);
                                                            float v3639 = mad(v3628, v3625, 0.5f);
                                                            float v3640 = (float)(v3633);
                                                            float v3641 = (v3591 * v3580);
                                                            float v3642 = mad(v3626, v2435, v2134);
                                                            float v3643 = mad(v3626, v2436, v2136);
                                                            float v3644 = mad(v3626, v2437, v2138);
                                                            uint v3645 = (v2123 & 134217727u);
                                                            Texture2DArray<float4> _ht_3647 = ResourceDescriptorHeap[v3645];
                                                            float4 v3650 = _ht_3647.SampleLevel(s2, float3(v3638, v3639, v3640), 0.0f);
                                                            float v3651 = v3650.x;
                                                            float v3652 = (v3597 * v3636);
                                                            float v3653 = mad(v3582, v3641, v3642);
                                                            float v3654 = mad(v3584, v3641, v3643);
                                                            float v3655 = mad(v3585, v3641, v3644);
                                                            float v3656 = -(v3632);
                                                            float v3657 = (v3597 * v3656);
                                                            float v3658 = (v2040 + v2039);
                                                            float v3659 = (asfloat(0x3EF20000u) * v3637);
                                                            float v3660 = abs(v3653);
                                                            float v3661 = abs(v3654);
                                                            float v3662 = abs(v3655);
                                                            bool v3663 = (v3662 >= v3660);
                                                            bool v3664 = (v3662 >= v3661);
                                                            bool v3665 = (v3663 & v3664);
                                                            bool v3666 = (v3661 >= v3660);
                                                            float v3667 = (v3666 ? v3654 : v3653);
                                                            float v3668 = (v3665 ? v3655 : v3667);
                                                            float v3669 = (v3668 * 2.0f);
                                                            float v3670 = mad(v3657, v2435, v2134);
                                                            float v3671 = mad(v3657, v2436, v2136);
                                                            float v3672 = mad(v3657, v2437, v2138);
                                                            bool v3673 = (v3655 < 0.0f);
                                                            bool v3674 = (v3654 < 0.0f);
                                                            bool v3675 = (v3653 < 0.0f);
                                                            float v3676 = (v3673 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3677 = (v3674 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3678 = (v3675 ? 1.0f : 0.0f);
                                                            float v3679 = (v3666 ? v3677 : v3678);
                                                            float v3680 = (v3665 ? v3676 : v3679);
                                                            float v3681 = abs(v3669);
                                                            float v3682 = rcp(v3681);
                                                            float v3683 = mad(v3582, v3652, v3670);
                                                            float v3684 = mad(v3584, v3652, v3671);
                                                            float v3685 = mad(v3585, v3652, v3672);
                                                            uint v3686 = (uint)(v3680);
                                                            float v3687 = -(v3653);
                                                            float v3688 = -(v3655);
                                                            float v3689 = (v3673 ? v3687 : v3653);
                                                            float v3690 = (v3675 ? v3655 : v3688);
                                                            float v3691 = (v3666 ? v3653 : v3690);
                                                            float v3692 = (v3665 ? v3689 : v3691);
                                                            float v3693 = -(v3654);
                                                            float v3694 = (v3674 ? v3688 : v3655);
                                                            float v3695 = (v3666 ? v3694 : v3693);
                                                            float v3696 = (v3665 ? v3693 : v3695);
                                                            float v3697 = (asfloat(0x3EA20000u) * v3590);
                                                            float v3698 = abs(v3683);
                                                            float v3699 = abs(v3684);
                                                            float v3700 = abs(v3685);
                                                            bool v3701 = (v3700 >= v3698);
                                                            bool v3702 = (v3700 >= v3699);
                                                            bool v3703 = (v3701 & v3702);
                                                            bool v3704 = (v3699 >= v3698);
                                                            bool v3705 = (v3685 < 0.0f);
                                                            bool v3706 = (v3684 < 0.0f);
                                                            bool v3707 = (v3683 < 0.0f);
                                                            float v3708 = (v3705 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3709 = (v3706 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3710 = (v3707 ? 1.0f : 0.0f);
                                                            float v3711 = (v3704 ? v3709 : v3710);
                                                            float v3712 = (v3703 ? v3708 : v3711);
                                                            float v3713 = (v3704 ? v3684 : v3683);
                                                            float v3714 = (v3703 ? v3685 : v3713);
                                                            float v3715 = (v3714 * 2.0f);
                                                            float v3716 = mad(v3682, v3692, 0.5f);
                                                            float v3717 = mad(v3682, v3696, 0.5f);
                                                            float v3718 = (v3697 * v3656);
                                                            uint v3719 = (uint)(v3712);
                                                            float v3720 = (v3697 * v3636);
                                                            float v3721 = abs(v3715);
                                                            float v3722 = rcp(v3721);
                                                            float v3723 = mad(v3718, v2435, v2134);
                                                            float v3724 = mad(v3718, v2436, v2136);
                                                            float v3725 = mad(v3718, v2437, v2138);
                                                            uint v3726 = (v3686 >> (v2441 & 31u));
                                                            uint v3727 = (v3719 >> (v2441 & 31u));
                                                            float v3728 = -(v3683);
                                                            float v3729 = -(v3685);
                                                            float v3730 = (v3705 ? v3728 : v3683);
                                                            float v3731 = (v3707 ? v3685 : v3729);
                                                            float v3732 = (v3704 ? v3683 : v3731);
                                                            float v3733 = (v3703 ? v3730 : v3732);
                                                            float v3734 = -(v3684);
                                                            float v3735 = (v3706 ? v3729 : v3685);
                                                            float v3736 = (v3704 ? v3735 : v3734);
                                                            float v3737 = (v3703 ? v3734 : v3736);
                                                            float v3738 = mad(v3582, v3720, v3723);
                                                            float v3739 = mad(v3584, v3720, v3724);
                                                            float v3740 = mad(v3585, v3720, v3725);
                                                            bool v3741 = (v3561 & v1695);
                                                            float v3742 = mad(v3722, v3733, 0.5f);
                                                            float v3743 = (asfloat(0x3EF20000u) * v3658);
                                                            float v3744 = mad(v3722, v3737, 0.5f);
                                                            float v3745 = (float)(v3726);
                                                            float v3746 = (v3741 ? asfloat(0x3F55FF2Bu) : asfloat(0x3F34FDF4u));
                                                            float v3747 = (v3659 * v3746);
                                                            float v3748 = (float)(v3727);
                                                            float v3749 = (v3743 * v3746);
                                                            float v3750 = abs(v3738);
                                                            float v3751 = abs(v3739);
                                                            float v3752 = abs(v3740);
                                                            bool v3753 = (v3752 >= v3750);
                                                            bool v3754 = (v3752 >= v3751);
                                                            bool v3755 = (v3753 & v3754);
                                                            bool v3756 = (v3751 >= v3750);
                                                            bool v3757 = (v3740 < 0.0f);
                                                            bool v3758 = (v3739 < 0.0f);
                                                            bool v3759 = (v3738 < 0.0f);
                                                            float v3760 = (v3757 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3761 = (v3758 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3762 = (v3759 ? 1.0f : 0.0f);
                                                            float v3763 = (v3756 ? v3761 : v3762);
                                                            float v3764 = (v3755 ? v3760 : v3763);
                                                            float4 v3765 = _ht_3647.SampleLevel(s2, float3(v3716, v3717, v3745), 0.0f);
                                                            float v3766 = v3765.x;
                                                            float v3767 = (v2787 * v3747);
                                                            float4 v3768 = _ht_3647.SampleLevel(s2, float3(v3742, v3744, v3748), 0.0f);
                                                            float v3769 = v3768.x;
                                                            float v3770 = (v3562 * v3749);
                                                            float v3771 = (asfloat(0x3F290000u) * v3637);
                                                            float v3772 = (v3767 * v3556);
                                                            uint v3773 = (uint)(v3764);
                                                            float v3774 = (v3770 * v3556);
                                                            float v3775 = (asfloat(0x3F290000u) * v3658);
                                                            float v3776 = (v3772 * v3557);
                                                            bool v3777 = (v3772 == 0.0f);
                                                            float v3778 = (v3777 ? 0.0f : v3776);
                                                            uint v3779 = (v3773 >> (v2441 & 31u));
                                                            float v3780 = (v3741 ? asfloat(0xBF55FF2Bu) : asfloat(0xBF34FDF4u));
                                                            float v3781 = (v3771 * v3780);
                                                            float v3782 = (v3756 ? v3739 : v3738);
                                                            float v3783 = (v3755 ? v3740 : v3782);
                                                            float v3784 = (v3783 * 2.0f);
                                                            float v3785 = (v3775 * v3780);
                                                            float v3786 = (v3774 * v3557);
                                                            bool v3787 = (v3774 == 0.0f);
                                                            float v3788 = (v3787 ? 0.0f : v3786);
                                                            float v3789 = mad(v3778, v2435, v2134);
                                                            float v3790 = mad(v3778, v2436, v2136);
                                                            float v3791 = mad(v3778, v2437, v2138);
                                                            float v3792 = (v2787 * v3781);
                                                            float v3793 = (v3562 * v3785);
                                                            float v3794 = abs(v3784);
                                                            float v3795 = rcp(v3794);
                                                            float v3796 = mad(v3582, v3788, v3789);
                                                            float v3797 = mad(v3584, v3788, v3790);
                                                            float v3798 = mad(v3585, v3788, v3791);
                                                            float v3799 = (v3792 * v3556);
                                                            float v3800 = -(v3738);
                                                            float v3801 = -(v3740);
                                                            float v3802 = (v3757 ? v3800 : v3738);
                                                            float v3803 = (v3759 ? v3740 : v3801);
                                                            float v3804 = (v3756 ? v3738 : v3803);
                                                            float v3805 = (v3755 ? v3802 : v3804);
                                                            float v3806 = -(v3739);
                                                            float v3807 = (v3758 ? v3801 : v3740);
                                                            float v3808 = (v3756 ? v3807 : v3806);
                                                            float v3809 = (v3755 ? v3806 : v3808);
                                                            float v3810 = (v3793 * v3556);
                                                            float v3811 = abs(v3796);
                                                            float v3812 = abs(v3797);
                                                            float v3813 = abs(v3798);
                                                            bool v3814 = (v3813 >= v3811);
                                                            bool v3815 = (v3813 >= v3812);
                                                            bool v3816 = (v3814 & v3815);
                                                            bool v3817 = (v3812 >= v3811);
                                                            bool v3818 = (v3798 < 0.0f);
                                                            bool v3819 = (v3797 < 0.0f);
                                                            bool v3820 = (v3796 < 0.0f);
                                                            float v3821 = (v3818 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3822 = (v3819 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3823 = (v3820 ? 1.0f : 0.0f);
                                                            float v3824 = (v3817 ? v3822 : v3823);
                                                            float v3825 = (v3816 ? v3821 : v3824);
                                                            float v3826 = (v3817 ? v3797 : v3796);
                                                            float v3827 = (v3816 ? v3798 : v3826);
                                                            float v3828 = (v3827 * 2.0f);
                                                            float v3829 = (v3799 * v3557);
                                                            bool v3830 = (v3799 == 0.0f);
                                                            float v3831 = (v3830 ? 0.0f : v3829);
                                                            float v3832 = mad(v3795, v3805, 0.5f);
                                                            float v3833 = mad(v3795, v3809, 0.5f);
                                                            uint v3834 = (uint)(v3825);
                                                            float v3835 = abs(v3828);
                                                            float v3836 = rcp(v3835);
                                                            float v3837 = (v3810 * v3557);
                                                            bool v3838 = (v3810 == 0.0f);
                                                            float v3839 = (v3838 ? 0.0f : v3837);
                                                            float v3840 = mad(v3831, v2435, v2134);
                                                            float v3841 = mad(v3831, v2436, v2136);
                                                            float v3842 = mad(v3831, v2437, v2138);
                                                            float v3843 = -(v3797);
                                                            float v3844 = -(v3798);
                                                            float v3845 = (v3819 ? v3844 : v3798);
                                                            float v3846 = (v3817 ? v3845 : v3843);
                                                            float v3847 = (v3816 ? v3843 : v3846);
                                                            float v3848 = -(v3796);
                                                            float v3849 = (v3818 ? v3848 : v3796);
                                                            float v3850 = (v3820 ? v3798 : v3844);
                                                            float v3851 = (v3817 ? v3796 : v3850);
                                                            float v3852 = (v3816 ? v3849 : v3851);
                                                            float v3853 = mad(v3582, v3839, v3840);
                                                            float v3854 = mad(v3584, v3839, v3841);
                                                            float v3855 = mad(v3585, v3839, v3842);
                                                            float v3856 = (float)(v3779);
                                                            uint v3857 = (v3834 >> (v2441 & 31u));
                                                            float v3858 = (v3746 * v3632);
                                                            float v3859 = mad(v3836, v3852, 0.5f);
                                                            float v3860 = mad(v3836, v3847, 0.5f);
                                                            float v3861 = abs(v3853);
                                                            float v3862 = abs(v3854);
                                                            float v3863 = abs(v3855);
                                                            bool v3864 = (v3863 >= v3861);
                                                            bool v3865 = (v3863 >= v3862);
                                                            bool v3866 = (v3864 & v3865);
                                                            bool v3867 = (v3862 >= v3861);
                                                            bool v3868 = (v3855 < 0.0f);
                                                            bool v3869 = (v3854 < 0.0f);
                                                            bool v3870 = (v3853 < 0.0f);
                                                            float v3871 = (v3868 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3872 = (v3869 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3873 = (v3870 ? 1.0f : 0.0f);
                                                            float v3874 = (v3867 ? v3872 : v3873);
                                                            float v3875 = (v3866 ? v3871 : v3874);
                                                            float4 v3876 = _ht_3647.SampleLevel(s2, float3(v3832, v3833, v3856), 0.0f);
                                                            float v3877 = v3876.x;
                                                            float v3878 = (v3636 * v3746);
                                                            float v3879 = (float)(v3857);
                                                            float v3880 = (v3780 * v3632);
                                                            uint v3881 = (uint)(v3875);
                                                            float v3882 = -(v3858);
                                                            float v3883 = mad(v3571, v3780, v3882);
                                                            float v3884 = mad(v3580, v3780, v3878);
                                                            float4 v3885 = _ht_3647.SampleLevel(s2, float3(v3859, v3860, v3879), 0.0f);
                                                            float v3886 = v3885.x;
                                                            float v3887 = (v3636 * v3780);
                                                            uint v3888 = (v3881 >> (v2441 & 31u));
                                                            float v3889 = (asfloat(0x3F610000u) * v3883);
                                                            float v3890 = -(v3880);
                                                            float v3891 = mad(v3571, v3746, v3890);
                                                            float v3892 = (asfloat(0x3F610000u) * v3884);
                                                            float v3893 = mad(v3580, v3746, v3887);
                                                            float v3894 = (v3867 ? v3854 : v3853);
                                                            float v3895 = (v3866 ? v3855 : v3894);
                                                            float v3896 = (v3895 * 2.0f);
                                                            float v3897 = mad(v3889, v2435, v2134);
                                                            float v3898 = mad(v3889, v2436, v2136);
                                                            float v3899 = mad(v3889, v2437, v2138);
                                                            float v3900 = (asfloat(0x3F908000u) * v3891);
                                                            float v3901 = (asfloat(0x3F908000u) * v3893);
                                                            float v3902 = mad(v3582, v3892, v3897);
                                                            float v3903 = mad(v3584, v3892, v3898);
                                                            float v3904 = mad(v3585, v3892, v3899);
                                                            float v3905 = mad(v3900, v2437, v2138);
                                                            float v3906 = mad(v3900, v2435, v2134);
                                                            float v3907 = mad(v3900, v2436, v2136);
                                                            float v3908 = abs(v3896);
                                                            float v3909 = rcp(v3908);
                                                            float v3910 = abs(v3902);
                                                            float v3911 = abs(v3903);
                                                            float v3912 = abs(v3904);
                                                            bool v3913 = (v3912 >= v3910);
                                                            bool v3914 = (v3912 >= v3911);
                                                            bool v3915 = (v3913 & v3914);
                                                            bool v3916 = (v3911 >= v3910);
                                                            float v3917 = (v3916 ? v3903 : v3902);
                                                            float v3918 = (v3915 ? v3904 : v3917);
                                                            float v3919 = (v3918 * 2.0f);
                                                            bool v3920 = (v3904 < 0.0f);
                                                            bool v3921 = (v3903 < 0.0f);
                                                            bool v3922 = (v3902 < 0.0f);
                                                            float v3923 = (v3920 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3924 = (v3921 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3925 = (v3922 ? 1.0f : 0.0f);
                                                            float v3926 = (v3916 ? v3924 : v3925);
                                                            float v3927 = (v3915 ? v3923 : v3926);
                                                            float v3928 = mad(v3582, v3901, v3906);
                                                            float v3929 = mad(v3584, v3901, v3907);
                                                            float v3930 = mad(v3585, v3901, v3905);
                                                            float v3931 = abs(v3919);
                                                            float v3932 = rcp(v3931);
                                                            float v3933 = -(v3853);
                                                            float v3934 = -(v3855);
                                                            float v3935 = (v3868 ? v3933 : v3853);
                                                            float v3936 = (v3870 ? v3855 : v3934);
                                                            float v3937 = (v3867 ? v3853 : v3936);
                                                            float v3938 = (v3866 ? v3935 : v3937);
                                                            uint v3939 = (uint)(v3927);
                                                            float v3940 = -(v3902);
                                                            float v3941 = -(v3904);
                                                            float v3942 = (v3920 ? v3940 : v3902);
                                                            float v3943 = (v3922 ? v3904 : v3941);
                                                            float v3944 = (v3916 ? v3902 : v3943);
                                                            float v3945 = (v3915 ? v3942 : v3944);
                                                            float v3946 = abs(v3928);
                                                            float v3947 = abs(v3929);
                                                            float v3948 = abs(v3930);
                                                            bool v3949 = (v3948 >= v3946);
                                                            bool v3950 = (v3948 >= v3947);
                                                            bool v3951 = (v3949 & v3950);
                                                            bool v3952 = (v3947 >= v3946);
                                                            float v3953 = (v3952 ? v3929 : v3928);
                                                            float v3954 = (v3951 ? v3930 : v3953);
                                                            float v3955 = (v3954 * 2.0f);
                                                            float v3956 = -(v3854);
                                                            float v3957 = (v3869 ? v3934 : v3855);
                                                            float v3958 = (v3867 ? v3957 : v3956);
                                                            float v3959 = (v3866 ? v3956 : v3958);
                                                            float v3960 = -(v3903);
                                                            float v3961 = (v3921 ? v3941 : v3904);
                                                            float v3962 = (v3916 ? v3961 : v3960);
                                                            float v3963 = (v3915 ? v3960 : v3962);
                                                            bool v3964 = (v3930 < 0.0f);
                                                            bool v3965 = (v3929 < 0.0f);
                                                            bool v3966 = (v3928 < 0.0f);
                                                            float v3967 = (v3964 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v3968 = (v3965 ? asfloat(0x40400000u) : 2.0f);
                                                            float v3969 = (v3966 ? 1.0f : 0.0f);
                                                            float v3970 = (v3952 ? v3968 : v3969);
                                                            float v3971 = (v3951 ? v3967 : v3970);
                                                            uint v3972 = (v3939 >> (v2441 & 31u));
                                                            float v3973 = mad(v3909, v3938, 0.5f);
                                                            float v3974 = mad(v3909, v3959, 0.5f);
                                                            float v3975 = (float)(v3888);
                                                            float v3976 = mad(v3932, v3945, 0.5f);
                                                            float v3977 = mad(v3932, v3963, 0.5f);
                                                            float v3978 = abs(v3955);
                                                            float v3979 = rcp(v3978);
                                                            uint v3980 = (uint)(v3971);
                                                            float4 v3981 = _ht_3647.SampleLevel(s2, float3(v3973, v3974, v3975), 0.0f);
                                                            float v3982 = v3981.x;
                                                            float v3983 = -(v3928);
                                                            float v3984 = -(v3930);
                                                            float v3985 = (v3964 ? v3983 : v3928);
                                                            float v3986 = (v3966 ? v3930 : v3984);
                                                            float v3987 = (v3952 ? v3928 : v3986);
                                                            float v3988 = (v3951 ? v3985 : v3987);
                                                            float v3989 = -(v3929);
                                                            float v3990 = (v3965 ? v3984 : v3930);
                                                            float v3991 = (v3952 ? v3990 : v3989);
                                                            float v3992 = (v3951 ? v3989 : v3991);
                                                            float v3993 = (float)(v3972);
                                                            uint v3994 = (v3980 >> (v2441 & 31u));
                                                            float4 v3995 = _ht_3647.SampleLevel(s2, float3(v3976, v3977, v3993), 0.0f);
                                                            float v3996 = v3995.x;
                                                            float v3997 = mad(v3979, v3988, 0.5f);
                                                            float v3998 = mad(v3979, v3992, 0.5f);
                                                            float v3999 = (float)(v3994);
                                                            float4 v4000 = _ht_3647.SampleLevel(s2, float3(v3997, v3998, v3999), 0.0f);
                                                            float v4001 = v4000.x;
                                                            v4002 = max(v3562, v2787);
                                                            float v4003 = mad(v2115, v4002, v2810);
                                                            float v4004 = mad(asfloat(0xBD100000u), v4003, v2140);
                                                            float v4005 = mad(asfloat(0xBDC80000u), v4003, v2140);
                                                            float v4006 = mad(asfloat(0xBE440000u), v4003, v2140);
                                                            float v4007 = mad(asfloat(0xBEA20000u), v4003, v2140);
                                                            float v4008 = mad(asfloat(0xBF290000u), v4003, v2140);
                                                            float v4009 = mad(asfloat(0xBF610000u), v4003, v2140);
                                                            v4010 = (v4004 > v3651);
                                                            bool v4011 = (v4010 & v1695);
                                                            v4012 = (v4005 > v3766);
                                                            v4013 = (v4006 > v3769);
                                                            bool v4014 = (v4012 & v1695);
                                                            float v4015 = mad(asfloat(0xBEF20000u), v4003, v2140);
                                                            float v4016 = (v4014 ? asfloat(0x3F670000u) : 0.0f);
                                                            float v4017 = (v4011 ? asfloat(0x3F770000u) : 0.0f);
                                                            float v4018 = (v4016 + v4017);
                                                            float v4019 = (v4017 * v3651);
                                                            float v4020 = mad(v4016, v3766, v4019);
                                                            v4021 = (v4007 > v3877);
                                                            bool v4022 = (v4013 & v1695);
                                                            bool v4023 = (v4021 & v1695);
                                                            float v4024 = (v4022 ? asfloat(0x3F4F0000u) : 0.0f);
                                                            float v4025 = (v4018 + v4024);
                                                            v4026 = (v4015 > v3886);
                                                            float v4027 = mad(v4024, v3769, v4020);
                                                            uint v4028 = (v4011 ? 1u : 0u);
                                                            float v4029 = (v4023 ? asfloat(0x3F2F0000u) : 0.0f);
                                                            float v4030 = (v4025 + v4029);
                                                            float v4031 = mad(v4029, v3877, v4027);
                                                            float v4032 = mad(asfloat(0xBF908000u), v4003, v2140);
                                                            bool v4033 = (v4008 > v3982);
                                                            bool v4034 = (v4026 & v1695);
                                                            bool v4035 = (v4033 & v1695);
                                                            float v4036 = (v4034 ? asfloat(0x3F070000u) : 0.0f);
                                                            float v4037 = (v4030 + v4036);
                                                            float v4038 = mad(v4036, v3886, v4031);
                                                            bool v4039 = (v4009 > v3996);
                                                            uint v4040 = (v4023 ? 0u : 8u);
                                                            float v4041 = (v4035 ? asfloat(0x3EAE0000u) : 0.0f);
                                                            float v4042 = (v4037 + v4041);
                                                            float v4043 = mad(v4041, v3982, v4038);
                                                            bool v4044 = (v4039 & v1695);
                                                            uint v4045 = (v4034 ? 0u : 16u);
                                                            bool v4046 = (v4032 > v4001);
                                                            uint v4047 = (v4014 ? 0u : 2u);
                                                            float v4048 = (v4044 ? asfloat(0x3DF80000u) : 0.0f);
                                                            float v4049 = (v4042 + v4048);
                                                            float v4050 = mad(v4048, v3996, v4043);
                                                            bool v4051 = (v4046 & v1695);
                                                            uint v4052 = (v4047 | v4028);
                                                            uint v4053 = (v4022 ? 0u : 4u);
                                                            float v4054 = (v4051 ? asfloat(0xBE040000u) : 0.0f);
                                                            float v4055 = (v4049 + v4054);
                                                            float v4056 = mad(v4054, v4001, v4050);
                                                            uint v4057 = (v4052 | v4053);
                                                            uint v4058 = (v4057 | v4040);
                                                            uint v4059 = (v4035 ? 0u : 32u);
                                                            uint v4060 = (v4044 ? 0u : 64u);
                                                            float v4061 = max(asfloat(0x3727C5ACu), v4055);
                                                            bool v4062 = (0.0f < v4055);
                                                            bool v4063 = (0.0f > v4055);
                                                            bool v4064 = (v4062 | v4063);
                                                            uint v4065 = (v4058 | v4045);
                                                            v4066 = (v4065 | v4059);
                                                            float v4067 = rcp(v4061);
                                                            v4068 = (v4051 ? 0u : 128u);
                                                            v4069 = (v4066 | v4060);
                                                            float v4070 = (v4056 * v4067);
                                                            float v4071 = -(v4056);
                                                            float v4072 = mad(v4071, v4067, v2140);
                                                            v4073 = (v4069 | v4068);
                                                            float v4074 = (v3557 * 2.0f);
                                                            float v4075 = max(asfloat(0x38D1B717u), v4070);
                                                            float v4076 = (v4072 * v2793);
                                                            bool v4077 = (1u == v4073);
                                                            float v4078 = rcp(v4075);
                                                            bool v4079 = (v4064 & v1695);
                                                            bool v4080 = (v4077 ? false : v1695);
                                                            uint v4081 = WaveActiveCountBits(v4080);
                                                            bool v4082 = (v4081 != 0u);
                                                            float v4083 = (v4079 ? v4076 : 0.0f);
                                                            v4084 = (v4083 * v4078);
                                                            bool v4085 = (v4082 != true);
                                                            bool v4086 = (v4084 <= v4074);
                                                            bool v4087 = (v4086 | v4085);
                                                            if (v4087)
                                                            {
                                                                v4583 = v2800;
                                                                v4584 = 0.0f;
                                                                v4585 = v4068;
                                                                v4586 = true;
                                                                _go_4582 = true;
                                                            }
                                                            else
                                                            {
                                                                v4090 = v4073;
                                                                v4091 = v4084;
                                                                v4092 = v4002;
                                                                v4093 = v4069;
                                                                v4094 = v4066;
                                                                v4095 = v4068;
                                                                v4096 = v4010;
                                                                v4097 = v4012;
                                                                v4098 = v4013;
                                                                v4099 = v4021;
                                                                v4100 = v4026;
                                                                _go_4089 = true;
                                                            }
                                                        }
                                                        else
                                                        {
                                                            float v2812 = (v2436 * v2039);
                                                            float v2813 = (v2443 * v2040);
                                                            float v2814 = (v2435 * v2039);
                                                            float v2815 = (v2446 * v2040);
                                                            v2816 = (v2338 ? v2787 : v2792);
                                                            v2817 = max(v2816, v2787);
                                                            float v2818 = (v2449 * v2040);
                                                            float v2819 = mad(v2813, v2460, v2812);
                                                            float v2820 = (v2437 * v2039);
                                                            float v2821 = mad(v2815, v2460, v2814);
                                                            float v2822 = (v2039 * v2039);
                                                            float v2823 = (v2819 * v2817);
                                                            float v2824 = mad(v2818, v2460, v2820);
                                                            float v2825 = (v2821 * v2817);
                                                            float v2826 = mad(v2821, v2817, v2134);
                                                            float v2827 = mad(v2819, v2817, v2136);
                                                            float v2828 = (v2823 * v2823);
                                                            float v2829 = mad(v2824, v2817, v2138);
                                                            float v2830 = (v2824 * v2817);
                                                            float v2831 = mad(v2040, v2040, v2822);
                                                            float v2832 = mad(v2825, v2825, v2828);
                                                            float v2833 = abs(v2826);
                                                            float v2834 = abs(v2827);
                                                            float v2835 = abs(v2829);
                                                            bool v2836 = (v2835 >= v2833);
                                                            bool v2837 = (v2835 >= v2834);
                                                            bool v2838 = (v2836 & v2837);
                                                            bool v2839 = (v2834 >= v2833);
                                                            float v2840 = (v2839 ? v2827 : v2826);
                                                            float v2841 = (v2838 ? v2829 : v2840);
                                                            float v2842 = (v2841 * 2.0f);
                                                            float v2843 = sqrt(v2831);
                                                            bool v2844 = (v2829 < 0.0f);
                                                            bool v2845 = (v2827 < 0.0f);
                                                            bool v2846 = (v2826 < 0.0f);
                                                            float v2847 = (v2844 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                            float v2848 = (v2845 ? asfloat(0x40400000u) : 2.0f);
                                                            float v2849 = (v2846 ? 1.0f : 0.0f);
                                                            float v2850 = (v2839 ? v2848 : v2849);
                                                            float v2851 = (v2838 ? v2847 : v2850);
                                                            float v2852 = mad(v2830, v2830, v2832);
                                                            float v2853 = abs(v2842);
                                                            float v2854 = rcp(v2853);
                                                            uint v2855 = (uint)(v2851);
                                                            float v2856 = -(v2826);
                                                            float v2857 = -(v2829);
                                                            float v2858 = (v2844 ? v2856 : v2826);
                                                            float v2859 = (v2846 ? v2829 : v2857);
                                                            float v2860 = (v2839 ? v2826 : v2859);
                                                            float v2861 = (v2838 ? v2858 : v2860);
                                                            float v2862 = -(v2827);
                                                            float v2863 = (v2845 ? v2857 : v2829);
                                                            float v2864 = (v2839 ? v2863 : v2862);
                                                            float v2865 = (v2838 ? v2862 : v2864);
                                                            float v2866 = sqrt(v2852);
                                                            uint v2867 = (v2855 >> (v2441 & 31u));
                                                            float v2868 = -(v2843);
                                                            float v2869 = mad(v2810, v2868, v2140);
                                                            uint4 v2870 = WaveActiveBallot(v1695);
                                                            uint v2871 = v2870.x;
                                                            uint v2872 = firstbitlow(v2871);
                                                            float v2873 = mad(v2854, v2861, 0.5f);
                                                            float v2874 = mad(v2854, v2865, 0.5f);
                                                            float v2875 = (float)(v2867);
                                                            float v2876 = mad(v2866, v2065, v2869);
                                                            uint v2877 = (v2123 & 134217727u);
                                                            Texture2DArray<float4> _ht_2879 = ResourceDescriptorHeap[v2877];
                                                            float4 v2880 = float4(_ht_2879.SampleCmpLevelZero(s1, float3(v2873, v2874, v2875), v2876), 0.0f, 0.0f, 0.0f);
                                                            float v2881 = v2880.x;
                                                            uint v2882 = asuint(v2881);
                                                            uint v2883 = WaveReadLaneAt(v2882, v2872);
                                                            float v2884 = asfloat(v2883);
                                                            bool v2885 = (v2884 == v2881);
                                                            bool v2886 = (v2885 ? false : v1695);
                                                            uint v2887 = WaveActiveCountBits(v2886);
                                                            bool v2888 = (v2887 != 0u);
                                                            if (v2888)
                                                            {
                                                                v2891 = (v2336 == 2u);
                                                                bool v2892 = (v2891 != true);
                                                                if (v2892)
                                                                {
                                                                    v2952 = 0.0f;
                                                                    v2953 = 0.0f;
                                                                    v2954 = 0.0f;
                                                                }
                                                                else
                                                                {
                                                                    uint v2894 = (v1772 + 16u);
                                                                    uint v2895 = (v1772 + 48u);
                                                                    uint v2896 = (v27 >> (28u & 31u));
                                                                    uint v2897 = (v2896 & 12u);
                                                                    uint v2898 = (2147483584u - v2897);
                                                                    uint v2899 = min(v2894, v2898);
                                                                    uint v2900 = (v2899 + v2897);
                                                                    float4 v2901 = float4(t0.Load<float2>(v2900), 0.0f, 0.0f);
                                                                    float v2902 = v2901.x;
                                                                    float v2903 = v2901.y;
                                                                    uint v2904 = (v1772 + 24u);
                                                                    uint v2905 = min(v2904, v2898);
                                                                    uint v2906 = (v2905 + v2897);
                                                                    float4 v2907 = float4(t0.Load<float2>(v2906), 0.0f, 0.0f);
                                                                    float v2908 = v2907.x;
                                                                    float v2909 = v2907.y;
                                                                    uint v2910 = (v1772 + 32u);
                                                                    uint v2911 = min(v2910, v2898);
                                                                    uint v2912 = (v2911 + v2897);
                                                                    float4 v2913 = float4(t0.Load<float2>(v2912), 0.0f, 0.0f);
                                                                    float v2914 = v2913.x;
                                                                    float v2915 = v2913.y;
                                                                    uint v2916 = (v1772 + 40u);
                                                                    uint v2917 = min(v2916, v2898);
                                                                    uint v2918 = (v2917 + v2897);
                                                                    float4 v2919 = float4(t0.Load<float2>(v2918), 0.0f, 0.0f);
                                                                    float v2920 = v2919.x;
                                                                    float v2921 = v2919.y;
                                                                    uint v2922 = min(v2895, v2898);
                                                                    uint v2923 = (v2922 + v2897);
                                                                    float4 v2924 = float4(t0.Load<float>(v2923), 0.0f, 0.0f, 0.0f);
                                                                    float v2925 = v2924.x;
                                                                    float v2926 = (v2914 * v1980);
                                                                    float v2927 = (v2903 * v1980);
                                                                    float v2928 = (v2921 * v1980);
                                                                    float v2929 = mad(v2909, v1979, v2926);
                                                                    float v2930 = mad(v2902, v1979, v2927);
                                                                    float v2931 = mad(v2920, v1979, v2928);
                                                                    float v2932 = mad(v2915, v1981, v2929);
                                                                    float v2933 = mad(v2908, v1981, v2930);
                                                                    float v2934 = mad(v2925, v1981, v2931);
                                                                    float v2935 = (v2932 * v2436);
                                                                    float v2936 = mad(v2933, v2435, v2935);
                                                                    float v2937 = mad(v2934, v2437, v2936);
                                                                    float v2938 = -(v2937);
                                                                    float v2939 = mad(v2938, v2436, v2932);
                                                                    float v2940 = mad(v2938, v2435, v2933);
                                                                    float v2941 = mad(v2938, v2437, v2934);
                                                                    float v2942 = (v2939 * v2939);
                                                                    float v2943 = mad(v2940, v2940, v2942);
                                                                    float v2944 = mad(v2941, v2941, v2943);
                                                                    float v2945 = max(v2944, asfloat(0x00800000u));
                                                                    float v2946 = rsqrt(v2945);
                                                                    float v2947 = (v2939 * v2946);
                                                                    float v2948 = (v2940 * v2946);
                                                                    float v2949 = (v2941 * v2946);
                                                                    v2952 = v2947;
                                                                    v2953 = v2948;
                                                                    v2954 = v2949;
                                                                }
                                                                uint v2955 = Ubfe(8u, 8u, v2032);
                                                                uint v2956 = (v2955 << (7u & 31u));
                                                                float v2957 = (float)(v2956);
                                                                float v2958 = rcp(v2957);
                                                                float v2959 = (v2957 * v2039);
                                                                float v2960 = (v2957 * v2040);
                                                                float v2961 = (v2787 * v2960);
                                                                bool v2962 = (v2336 == 3u);
                                                                float v2963 = (v2816 * v2959);
                                                                float v2964 = (v2460 * v2446);
                                                                bool v2965 = (v2446 == 0.0f);
                                                                float v2966 = (v2965 ? 0.0f : v2964);
                                                                float v2967 = (v2962 ? asfloat(0x3F7759DFu) : 1.0f);
                                                                float v2968 = (asfloat(0x3D100000u) * v2967);
                                                                float v2969 = (v2961 * v2958);
                                                                bool v2970 = (v2961 == 0.0f);
                                                                float v2971 = (v2970 ? 0.0f : v2969);
                                                                float v2972 = (v2460 * v2443);
                                                                bool v2973 = (v2443 == 0.0f);
                                                                float v2974 = (v2973 ? 0.0f : v2972);
                                                                float v2975 = (v2460 * v2449);
                                                                bool v2976 = (v2449 == 0.0f);
                                                                float v2977 = (v2976 ? 0.0f : v2975);
                                                                float v2978 = (v2963 * v2958);
                                                                bool v2979 = (v2963 == 0.0f);
                                                                float v2980 = (v2979 ? 0.0f : v2978);
                                                                bool v2981 = (v2891 & v1695);
                                                                float v2982 = (v2981 ? v2953 : v2966);
                                                                float v2983 = (v2968 * v2971);
                                                                float v2984 = (v2981 ? v2952 : v2974);
                                                                float v2985 = (v2981 ? v2954 : v2977);
                                                                float v2986 = (v2968 * v2980);
                                                                float v2987 = mad(v2983, v2435, v2134);
                                                                float v2988 = mad(v2983, v2436, v2136);
                                                                float v2989 = mad(v2983, v2437, v2138);
                                                                float v2990 = (v2962 ? asfloat(0xBF7759DFu) : -1.0f);
                                                                float v2991 = (asfloat(0x3DC80000u) * v2990);
                                                                float v2992 = mad(v2982, v2986, v2987);
                                                                float v2993 = mad(v2984, v2986, v2988);
                                                                float v2994 = mad(v2985, v2986, v2989);
                                                                float v2995 = (v2816 * v2960);
                                                                float v2996 = (v2787 * v2959);
                                                                float v2997 = (asfloat(0x3E440000u) * v2967);
                                                                float v2998 = abs(v2992);
                                                                float v2999 = abs(v2993);
                                                                float v3000 = abs(v2994);
                                                                bool v3001 = (v3000 >= v2998);
                                                                bool v3002 = (v3000 >= v2999);
                                                                bool v3003 = (v3001 & v3002);
                                                                bool v3004 = (v2999 >= v2998);
                                                                float v3005 = (v3004 ? v2993 : v2992);
                                                                float v3006 = (v3003 ? v2994 : v3005);
                                                                float v3007 = (v3006 * 2.0f);
                                                                bool v3008 = (v2994 < 0.0f);
                                                                bool v3009 = (v2993 < 0.0f);
                                                                bool v3010 = (v2992 < 0.0f);
                                                                float v3011 = (v3008 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3012 = (v3009 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3013 = (v3010 ? 1.0f : 0.0f);
                                                                float v3014 = (v3004 ? v3012 : v3013);
                                                                float v3015 = (v3003 ? v3011 : v3014);
                                                                float v3016 = -(v2992);
                                                                float v3017 = -(v2994);
                                                                float v3018 = (v3008 ? v3016 : v2992);
                                                                float v3019 = (v3010 ? v2994 : v3017);
                                                                float v3020 = (v3004 ? v2992 : v3019);
                                                                float v3021 = (v3003 ? v3018 : v3020);
                                                                float v3022 = -(v2993);
                                                                float v3023 = (v3009 ? v3017 : v2994);
                                                                float v3024 = (v3004 ? v3023 : v3022);
                                                                float v3025 = (v3003 ? v3022 : v3024);
                                                                float v3026 = (v2991 * v2971);
                                                                float v3027 = abs(v3007);
                                                                float v3028 = rcp(v3027);
                                                                uint v3029 = (uint)(v3015);
                                                                float v3030 = (v2996 * v2958);
                                                                bool v3031 = (v2996 == 0.0f);
                                                                float v3032 = (v3031 ? 0.0f : v3030);
                                                                uint v3033 = (v3029 >> (v2441 & 31u));
                                                                float v3034 = (v2995 * v2958);
                                                                bool v3035 = (v2995 == 0.0f);
                                                                float v3036 = (v3035 ? 0.0f : v3034);
                                                                float v3037 = (v2040 - v2039);
                                                                float v3038 = mad(v3028, v3021, 0.5f);
                                                                float v3039 = mad(v3028, v3025, 0.5f);
                                                                float v3040 = (float)(v3033);
                                                                float v3041 = (v2991 * v2980);
                                                                float v3042 = mad(v3026, v2435, v2134);
                                                                float v3043 = mad(v3026, v2436, v2136);
                                                                float v3044 = mad(v3026, v2437, v2138);
                                                                uint v3045 = (v2123 & 134217727u);
                                                                Texture2DArray<float4> _ht_3047 = ResourceDescriptorHeap[v3045];
                                                                float4 v3050 = _ht_3047.SampleLevel(s2, float3(v3038, v3039, v3040), 0.0f);
                                                                float v3051 = v3050.x;
                                                                float v3052 = (v2997 * v3036);
                                                                float v3053 = mad(v2982, v3041, v3042);
                                                                float v3054 = mad(v2984, v3041, v3043);
                                                                float v3055 = mad(v2985, v3041, v3044);
                                                                float v3056 = -(v3032);
                                                                float v3057 = (v2997 * v3056);
                                                                float v3058 = (v2040 + v2039);
                                                                float v3059 = (asfloat(0x3EF20000u) * v3037);
                                                                float v3060 = abs(v3053);
                                                                float v3061 = abs(v3054);
                                                                float v3062 = abs(v3055);
                                                                bool v3063 = (v3062 >= v3060);
                                                                bool v3064 = (v3062 >= v3061);
                                                                bool v3065 = (v3063 & v3064);
                                                                bool v3066 = (v3061 >= v3060);
                                                                float v3067 = (v3066 ? v3054 : v3053);
                                                                float v3068 = (v3065 ? v3055 : v3067);
                                                                float v3069 = (v3068 * 2.0f);
                                                                float v3070 = mad(v3057, v2435, v2134);
                                                                float v3071 = mad(v3057, v2436, v2136);
                                                                float v3072 = mad(v3057, v2437, v2138);
                                                                bool v3073 = (v3055 < 0.0f);
                                                                bool v3074 = (v3054 < 0.0f);
                                                                bool v3075 = (v3053 < 0.0f);
                                                                float v3076 = (v3073 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3077 = (v3074 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3078 = (v3075 ? 1.0f : 0.0f);
                                                                float v3079 = (v3066 ? v3077 : v3078);
                                                                float v3080 = (v3065 ? v3076 : v3079);
                                                                float v3081 = abs(v3069);
                                                                float v3082 = rcp(v3081);
                                                                float v3083 = mad(v2982, v3052, v3070);
                                                                float v3084 = mad(v2984, v3052, v3071);
                                                                float v3085 = mad(v2985, v3052, v3072);
                                                                uint v3086 = (uint)(v3080);
                                                                float v3087 = -(v3053);
                                                                float v3088 = -(v3055);
                                                                float v3089 = (v3073 ? v3087 : v3053);
                                                                float v3090 = (v3075 ? v3055 : v3088);
                                                                float v3091 = (v3066 ? v3053 : v3090);
                                                                float v3092 = (v3065 ? v3089 : v3091);
                                                                float v3093 = -(v3054);
                                                                float v3094 = (v3074 ? v3088 : v3055);
                                                                float v3095 = (v3066 ? v3094 : v3093);
                                                                float v3096 = (v3065 ? v3093 : v3095);
                                                                float v3097 = (asfloat(0x3EA20000u) * v2990);
                                                                float v3098 = abs(v3083);
                                                                float v3099 = abs(v3084);
                                                                float v3100 = abs(v3085);
                                                                bool v3101 = (v3100 >= v3098);
                                                                bool v3102 = (v3100 >= v3099);
                                                                bool v3103 = (v3101 & v3102);
                                                                bool v3104 = (v3099 >= v3098);
                                                                bool v3105 = (v3085 < 0.0f);
                                                                bool v3106 = (v3084 < 0.0f);
                                                                bool v3107 = (v3083 < 0.0f);
                                                                float v3108 = (v3105 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3109 = (v3106 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3110 = (v3107 ? 1.0f : 0.0f);
                                                                float v3111 = (v3104 ? v3109 : v3110);
                                                                float v3112 = (v3103 ? v3108 : v3111);
                                                                float v3113 = (v3104 ? v3084 : v3083);
                                                                float v3114 = (v3103 ? v3085 : v3113);
                                                                float v3115 = (v3114 * 2.0f);
                                                                float v3116 = mad(v3082, v3092, 0.5f);
                                                                float v3117 = mad(v3082, v3096, 0.5f);
                                                                float v3118 = (v3097 * v3056);
                                                                uint v3119 = (uint)(v3112);
                                                                float v3120 = (v3097 * v3036);
                                                                float v3121 = abs(v3115);
                                                                float v3122 = rcp(v3121);
                                                                float v3123 = mad(v3118, v2435, v2134);
                                                                float v3124 = mad(v3118, v2436, v2136);
                                                                float v3125 = mad(v3118, v2437, v2138);
                                                                uint v3126 = (v3086 >> (v2441 & 31u));
                                                                uint v3127 = (v3119 >> (v2441 & 31u));
                                                                float v3128 = -(v3083);
                                                                float v3129 = -(v3085);
                                                                float v3130 = (v3105 ? v3128 : v3083);
                                                                float v3131 = (v3107 ? v3085 : v3129);
                                                                float v3132 = (v3104 ? v3083 : v3131);
                                                                float v3133 = (v3103 ? v3130 : v3132);
                                                                float v3134 = -(v3084);
                                                                float v3135 = (v3106 ? v3129 : v3085);
                                                                float v3136 = (v3104 ? v3135 : v3134);
                                                                float v3137 = (v3103 ? v3134 : v3136);
                                                                float v3138 = mad(v2982, v3120, v3123);
                                                                float v3139 = mad(v2984, v3120, v3124);
                                                                float v3140 = mad(v2985, v3120, v3125);
                                                                bool v3141 = (v2962 & v1695);
                                                                float v3142 = mad(v3122, v3133, 0.5f);
                                                                float v3143 = (asfloat(0x3EF20000u) * v3058);
                                                                float v3144 = mad(v3122, v3137, 0.5f);
                                                                float v3145 = (float)(v3126);
                                                                float v3146 = (v3141 ? asfloat(0x3F55FF2Bu) : asfloat(0x3F34FDF4u));
                                                                float v3147 = (v3059 * v3146);
                                                                float v3148 = (float)(v3127);
                                                                float v3149 = (v3143 * v3146);
                                                                float v3150 = abs(v3138);
                                                                float v3151 = abs(v3139);
                                                                float v3152 = abs(v3140);
                                                                bool v3153 = (v3152 >= v3150);
                                                                bool v3154 = (v3152 >= v3151);
                                                                bool v3155 = (v3153 & v3154);
                                                                bool v3156 = (v3151 >= v3150);
                                                                bool v3157 = (v3140 < 0.0f);
                                                                bool v3158 = (v3139 < 0.0f);
                                                                bool v3159 = (v3138 < 0.0f);
                                                                float v3160 = (v3157 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3161 = (v3158 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3162 = (v3159 ? 1.0f : 0.0f);
                                                                float v3163 = (v3156 ? v3161 : v3162);
                                                                float v3164 = (v3155 ? v3160 : v3163);
                                                                float4 v3165 = _ht_3047.SampleLevel(s2, float3(v3116, v3117, v3145), 0.0f);
                                                                float v3166 = v3165.x;
                                                                float v3167 = (v2787 * v3147);
                                                                float4 v3168 = _ht_3047.SampleLevel(s2, float3(v3142, v3144, v3148), 0.0f);
                                                                float v3169 = v3168.x;
                                                                float v3170 = (v2816 * v3149);
                                                                float v3171 = (asfloat(0x3F290000u) * v3037);
                                                                float v3172 = (v3167 * v2957);
                                                                uint v3173 = (uint)(v3164);
                                                                float v3174 = (v3170 * v2957);
                                                                float v3175 = (asfloat(0x3F290000u) * v3058);
                                                                float v3176 = (v3172 * v2958);
                                                                bool v3177 = (v3172 == 0.0f);
                                                                float v3178 = (v3177 ? 0.0f : v3176);
                                                                uint v3179 = (v3173 >> (v2441 & 31u));
                                                                float v3180 = (v3141 ? asfloat(0xBF55FF2Bu) : asfloat(0xBF34FDF4u));
                                                                float v3181 = (v3171 * v3180);
                                                                float v3182 = (v3156 ? v3139 : v3138);
                                                                float v3183 = (v3155 ? v3140 : v3182);
                                                                float v3184 = (v3183 * 2.0f);
                                                                float v3185 = (v3175 * v3180);
                                                                float v3186 = (v3174 * v2958);
                                                                bool v3187 = (v3174 == 0.0f);
                                                                float v3188 = (v3187 ? 0.0f : v3186);
                                                                float v3189 = mad(v3178, v2435, v2134);
                                                                float v3190 = mad(v3178, v2436, v2136);
                                                                float v3191 = mad(v3178, v2437, v2138);
                                                                float v3192 = (v2787 * v3181);
                                                                float v3193 = (v2816 * v3185);
                                                                float v3194 = abs(v3184);
                                                                float v3195 = rcp(v3194);
                                                                float v3196 = mad(v2982, v3188, v3189);
                                                                float v3197 = mad(v2984, v3188, v3190);
                                                                float v3198 = mad(v2985, v3188, v3191);
                                                                float v3199 = (v3192 * v2957);
                                                                float v3200 = -(v3138);
                                                                float v3201 = -(v3140);
                                                                float v3202 = (v3157 ? v3200 : v3138);
                                                                float v3203 = (v3159 ? v3140 : v3201);
                                                                float v3204 = (v3156 ? v3138 : v3203);
                                                                float v3205 = (v3155 ? v3202 : v3204);
                                                                float v3206 = -(v3139);
                                                                float v3207 = (v3158 ? v3201 : v3140);
                                                                float v3208 = (v3156 ? v3207 : v3206);
                                                                float v3209 = (v3155 ? v3206 : v3208);
                                                                float v3210 = (v3193 * v2957);
                                                                float v3211 = abs(v3196);
                                                                float v3212 = abs(v3197);
                                                                float v3213 = abs(v3198);
                                                                bool v3214 = (v3213 >= v3211);
                                                                bool v3215 = (v3213 >= v3212);
                                                                bool v3216 = (v3214 & v3215);
                                                                bool v3217 = (v3212 >= v3211);
                                                                bool v3218 = (v3198 < 0.0f);
                                                                bool v3219 = (v3197 < 0.0f);
                                                                bool v3220 = (v3196 < 0.0f);
                                                                float v3221 = (v3218 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3222 = (v3219 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3223 = (v3220 ? 1.0f : 0.0f);
                                                                float v3224 = (v3217 ? v3222 : v3223);
                                                                float v3225 = (v3216 ? v3221 : v3224);
                                                                float v3226 = (v3217 ? v3197 : v3196);
                                                                float v3227 = (v3216 ? v3198 : v3226);
                                                                float v3228 = (v3227 * 2.0f);
                                                                float v3229 = (v3199 * v2958);
                                                                bool v3230 = (v3199 == 0.0f);
                                                                float v3231 = (v3230 ? 0.0f : v3229);
                                                                float v3232 = mad(v3195, v3205, 0.5f);
                                                                float v3233 = mad(v3195, v3209, 0.5f);
                                                                uint v3234 = (uint)(v3225);
                                                                float v3235 = abs(v3228);
                                                                float v3236 = rcp(v3235);
                                                                float v3237 = (v3210 * v2958);
                                                                bool v3238 = (v3210 == 0.0f);
                                                                float v3239 = (v3238 ? 0.0f : v3237);
                                                                float v3240 = mad(v3231, v2435, v2134);
                                                                float v3241 = mad(v3231, v2436, v2136);
                                                                float v3242 = mad(v3231, v2437, v2138);
                                                                float v3243 = -(v3197);
                                                                float v3244 = -(v3198);
                                                                float v3245 = (v3219 ? v3244 : v3198);
                                                                float v3246 = (v3217 ? v3245 : v3243);
                                                                float v3247 = (v3216 ? v3243 : v3246);
                                                                float v3248 = -(v3196);
                                                                float v3249 = (v3218 ? v3248 : v3196);
                                                                float v3250 = (v3220 ? v3198 : v3244);
                                                                float v3251 = (v3217 ? v3196 : v3250);
                                                                float v3252 = (v3216 ? v3249 : v3251);
                                                                float v3253 = mad(v2982, v3239, v3240);
                                                                float v3254 = mad(v2984, v3239, v3241);
                                                                float v3255 = mad(v2985, v3239, v3242);
                                                                float v3256 = (float)(v3179);
                                                                uint v3257 = (v3234 >> (v2441 & 31u));
                                                                float v3258 = (v3146 * v3032);
                                                                float v3259 = mad(v3236, v3252, 0.5f);
                                                                float v3260 = mad(v3236, v3247, 0.5f);
                                                                float v3261 = abs(v3253);
                                                                float v3262 = abs(v3254);
                                                                float v3263 = abs(v3255);
                                                                bool v3264 = (v3263 >= v3261);
                                                                bool v3265 = (v3263 >= v3262);
                                                                bool v3266 = (v3264 & v3265);
                                                                bool v3267 = (v3262 >= v3261);
                                                                bool v3268 = (v3255 < 0.0f);
                                                                bool v3269 = (v3254 < 0.0f);
                                                                bool v3270 = (v3253 < 0.0f);
                                                                float v3271 = (v3268 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3272 = (v3269 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3273 = (v3270 ? 1.0f : 0.0f);
                                                                float v3274 = (v3267 ? v3272 : v3273);
                                                                float v3275 = (v3266 ? v3271 : v3274);
                                                                float4 v3276 = _ht_3047.SampleLevel(s2, float3(v3232, v3233, v3256), 0.0f);
                                                                float v3277 = v3276.x;
                                                                float v3278 = (v3036 * v3146);
                                                                float v3279 = (float)(v3257);
                                                                float v3280 = (v3180 * v3032);
                                                                uint v3281 = (uint)(v3275);
                                                                float v3282 = -(v3258);
                                                                float v3283 = mad(v2971, v3180, v3282);
                                                                float v3284 = mad(v2980, v3180, v3278);
                                                                float4 v3285 = _ht_3047.SampleLevel(s2, float3(v3259, v3260, v3279), 0.0f);
                                                                float v3286 = v3285.x;
                                                                float v3287 = (v3036 * v3180);
                                                                uint v3288 = (v3281 >> (v2441 & 31u));
                                                                float v3289 = (asfloat(0x3F610000u) * v3283);
                                                                float v3290 = -(v3280);
                                                                float v3291 = mad(v2971, v3146, v3290);
                                                                float v3292 = (asfloat(0x3F610000u) * v3284);
                                                                float v3293 = mad(v2980, v3146, v3287);
                                                                float v3294 = (v3267 ? v3254 : v3253);
                                                                float v3295 = (v3266 ? v3255 : v3294);
                                                                float v3296 = (v3295 * 2.0f);
                                                                float v3297 = mad(v3289, v2435, v2134);
                                                                float v3298 = mad(v3289, v2436, v2136);
                                                                float v3299 = mad(v3289, v2437, v2138);
                                                                float v3300 = (asfloat(0x3F908000u) * v3291);
                                                                float v3301 = (asfloat(0x3F908000u) * v3293);
                                                                float v3302 = mad(v2982, v3292, v3297);
                                                                float v3303 = mad(v2984, v3292, v3298);
                                                                float v3304 = mad(v2985, v3292, v3299);
                                                                float v3305 = mad(v3300, v2437, v2138);
                                                                float v3306 = mad(v3300, v2435, v2134);
                                                                float v3307 = mad(v3300, v2436, v2136);
                                                                float v3308 = abs(v3296);
                                                                float v3309 = rcp(v3308);
                                                                float v3310 = abs(v3302);
                                                                float v3311 = abs(v3303);
                                                                float v3312 = abs(v3304);
                                                                bool v3313 = (v3312 >= v3310);
                                                                bool v3314 = (v3312 >= v3311);
                                                                bool v3315 = (v3313 & v3314);
                                                                bool v3316 = (v3311 >= v3310);
                                                                float v3317 = (v3316 ? v3303 : v3302);
                                                                float v3318 = (v3315 ? v3304 : v3317);
                                                                float v3319 = (v3318 * 2.0f);
                                                                bool v3320 = (v3304 < 0.0f);
                                                                bool v3321 = (v3303 < 0.0f);
                                                                bool v3322 = (v3302 < 0.0f);
                                                                float v3323 = (v3320 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3324 = (v3321 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3325 = (v3322 ? 1.0f : 0.0f);
                                                                float v3326 = (v3316 ? v3324 : v3325);
                                                                float v3327 = (v3315 ? v3323 : v3326);
                                                                float v3328 = mad(v2982, v3301, v3306);
                                                                float v3329 = mad(v2984, v3301, v3307);
                                                                float v3330 = mad(v2985, v3301, v3305);
                                                                float v3331 = abs(v3319);
                                                                float v3332 = rcp(v3331);
                                                                float v3333 = -(v3253);
                                                                float v3334 = -(v3255);
                                                                float v3335 = (v3268 ? v3333 : v3253);
                                                                float v3336 = (v3270 ? v3255 : v3334);
                                                                float v3337 = (v3267 ? v3253 : v3336);
                                                                float v3338 = (v3266 ? v3335 : v3337);
                                                                uint v3339 = (uint)(v3327);
                                                                float v3340 = -(v3302);
                                                                float v3341 = -(v3304);
                                                                float v3342 = (v3320 ? v3340 : v3302);
                                                                float v3343 = (v3322 ? v3304 : v3341);
                                                                float v3344 = (v3316 ? v3302 : v3343);
                                                                float v3345 = (v3315 ? v3342 : v3344);
                                                                float v3346 = abs(v3328);
                                                                float v3347 = abs(v3329);
                                                                float v3348 = abs(v3330);
                                                                bool v3349 = (v3348 >= v3346);
                                                                bool v3350 = (v3348 >= v3347);
                                                                bool v3351 = (v3349 & v3350);
                                                                bool v3352 = (v3347 >= v3346);
                                                                float v3353 = (v3352 ? v3329 : v3328);
                                                                float v3354 = (v3351 ? v3330 : v3353);
                                                                float v3355 = (v3354 * 2.0f);
                                                                float v3356 = -(v3254);
                                                                float v3357 = (v3269 ? v3334 : v3255);
                                                                float v3358 = (v3267 ? v3357 : v3356);
                                                                float v3359 = (v3266 ? v3356 : v3358);
                                                                float v3360 = -(v3303);
                                                                float v3361 = (v3321 ? v3341 : v3304);
                                                                float v3362 = (v3316 ? v3361 : v3360);
                                                                float v3363 = (v3315 ? v3360 : v3362);
                                                                bool v3364 = (v3330 < 0.0f);
                                                                bool v3365 = (v3329 < 0.0f);
                                                                bool v3366 = (v3328 < 0.0f);
                                                                float v3367 = (v3364 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                                float v3368 = (v3365 ? asfloat(0x40400000u) : 2.0f);
                                                                float v3369 = (v3366 ? 1.0f : 0.0f);
                                                                float v3370 = (v3352 ? v3368 : v3369);
                                                                float v3371 = (v3351 ? v3367 : v3370);
                                                                uint v3372 = (v3339 >> (v2441 & 31u));
                                                                float v3373 = mad(v3309, v3338, 0.5f);
                                                                float v3374 = mad(v3309, v3359, 0.5f);
                                                                float v3375 = (float)(v3288);
                                                                float v3376 = mad(v3332, v3345, 0.5f);
                                                                float v3377 = mad(v3332, v3363, 0.5f);
                                                                float v3378 = abs(v3355);
                                                                float v3379 = rcp(v3378);
                                                                uint v3380 = (uint)(v3371);
                                                                float4 v3381 = _ht_3047.SampleLevel(s2, float3(v3373, v3374, v3375), 0.0f);
                                                                float v3382 = v3381.x;
                                                                float v3383 = -(v3328);
                                                                float v3384 = -(v3330);
                                                                float v3385 = (v3364 ? v3383 : v3328);
                                                                float v3386 = (v3366 ? v3330 : v3384);
                                                                float v3387 = (v3352 ? v3328 : v3386);
                                                                float v3388 = (v3351 ? v3385 : v3387);
                                                                float v3389 = -(v3329);
                                                                float v3390 = (v3365 ? v3384 : v3330);
                                                                float v3391 = (v3352 ? v3390 : v3389);
                                                                float v3392 = (v3351 ? v3389 : v3391);
                                                                float v3393 = (float)(v3372);
                                                                uint v3394 = (v3380 >> (v2441 & 31u));
                                                                float4 v3395 = _ht_3047.SampleLevel(s2, float3(v3376, v3377, v3393), 0.0f);
                                                                float v3396 = v3395.x;
                                                                float v3397 = mad(v3379, v3388, 0.5f);
                                                                float v3398 = mad(v3379, v3392, 0.5f);
                                                                float v3399 = (float)(v3394);
                                                                float4 v3400 = _ht_3047.SampleLevel(s2, float3(v3397, v3398, v3399), 0.0f);
                                                                float v3401 = v3400.x;
                                                                float v3402 = mad(v2115, v2817, v2810);
                                                                float v3403 = mad(asfloat(0xBD100000u), v3402, v2140);
                                                                float v3404 = mad(asfloat(0xBDC80000u), v3402, v2140);
                                                                float v3405 = mad(asfloat(0xBE440000u), v3402, v2140);
                                                                float v3406 = mad(asfloat(0xBEA20000u), v3402, v2140);
                                                                float v3407 = mad(asfloat(0xBF290000u), v3402, v2140);
                                                                float v3408 = mad(asfloat(0xBF610000u), v3402, v2140);
                                                                v3409 = (v3403 > v3051);
                                                                bool v3410 = (v3409 & v1695);
                                                                v3411 = (v3404 > v3166);
                                                                v3412 = (v3405 > v3169);
                                                                bool v3413 = (v3411 & v1695);
                                                                float v3414 = mad(asfloat(0xBEF20000u), v3402, v2140);
                                                                float v3415 = (v3413 ? asfloat(0x3F670000u) : 0.0f);
                                                                float v3416 = (v3410 ? asfloat(0x3F770000u) : 0.0f);
                                                                float v3417 = (v3415 + v3416);
                                                                float v3418 = (v3416 * v3051);
                                                                float v3419 = mad(v3415, v3166, v3418);
                                                                v3420 = (v3406 > v3277);
                                                                bool v3421 = (v3412 & v1695);
                                                                bool v3422 = (v3420 & v1695);
                                                                float v3423 = (v3421 ? asfloat(0x3F4F0000u) : 0.0f);
                                                                float v3424 = (v3417 + v3423);
                                                                v3425 = (v3414 > v3286);
                                                                float v3426 = mad(v3423, v3169, v3419);
                                                                uint v3427 = (v3410 ? 1u : 0u);
                                                                float v3428 = (v3422 ? asfloat(0x3F2F0000u) : 0.0f);
                                                                float v3429 = (v3424 + v3428);
                                                                float v3430 = mad(v3428, v3277, v3426);
                                                                float v3431 = mad(asfloat(0xBF908000u), v3402, v2140);
                                                                bool v3432 = (v3407 > v3382);
                                                                bool v3433 = (v3425 & v1695);
                                                                bool v3434 = (v3432 & v1695);
                                                                float v3435 = (v3433 ? asfloat(0x3F070000u) : 0.0f);
                                                                float v3436 = (v3429 + v3435);
                                                                float v3437 = mad(v3435, v3286, v3430);
                                                                bool v3438 = (v3408 > v3396);
                                                                uint v3439 = (v3422 ? 0u : 8u);
                                                                float v3440 = (v3434 ? asfloat(0x3EAE0000u) : 0.0f);
                                                                float v3441 = (v3436 + v3440);
                                                                float v3442 = mad(v3440, v3382, v3437);
                                                                bool v3443 = (v3438 & v1695);
                                                                uint v3444 = (v3433 ? 0u : 16u);
                                                                bool v3445 = (v3431 > v3401);
                                                                uint v3446 = (v3413 ? 0u : 2u);
                                                                float v3447 = (v3443 ? asfloat(0x3DF80000u) : 0.0f);
                                                                float v3448 = (v3441 + v3447);
                                                                float v3449 = mad(v3447, v3396, v3442);
                                                                bool v3450 = (v3445 & v1695);
                                                                uint v3451 = (v3446 | v3427);
                                                                uint v3452 = (v3421 ? 0u : 4u);
                                                                float v3453 = (v3450 ? asfloat(0xBE040000u) : 0.0f);
                                                                float v3454 = (v3448 + v3453);
                                                                float v3455 = mad(v3453, v3401, v3449);
                                                                uint v3456 = (v3451 | v3452);
                                                                uint v3457 = (v3456 | v3439);
                                                                uint v3458 = (v3434 ? 0u : 32u);
                                                                uint v3459 = (v3443 ? 0u : 64u);
                                                                float v3460 = max(asfloat(0x3727C5ACu), v3454);
                                                                bool v3461 = (0.0f < v3454);
                                                                bool v3462 = (0.0f > v3454);
                                                                bool v3463 = (v3461 | v3462);
                                                                uint v3464 = (v3457 | v3444);
                                                                v3465 = (v3464 | v3458);
                                                                float v3466 = rcp(v3460);
                                                                v3467 = (v3450 ? 0u : 128u);
                                                                v3468 = (v3465 | v3459);
                                                                float v3469 = (v3455 * v3466);
                                                                float v3470 = -(v3455);
                                                                float v3471 = mad(v3470, v3466, v2140);
                                                                v3472 = (v3468 | v3467);
                                                                float v3473 = (v2958 * 2.0f);
                                                                float v3474 = max(asfloat(0x38D1B717u), v3469);
                                                                float v3475 = (v3471 * v2793);
                                                                bool v3476 = (1u == v3472);
                                                                float v3477 = rcp(v3474);
                                                                bool v3478 = (v3463 & v1695);
                                                                bool v3479 = (v3476 ? false : v1695);
                                                                uint v3480 = WaveActiveCountBits(v3479);
                                                                bool v3481 = (v3480 != 0u);
                                                                float v3482 = (v3478 ? v3475 : 0.0f);
                                                                v3483 = (v3482 * v3477);
                                                                bool v3484 = (v3481 != true);
                                                                bool v3485 = (v3483 <= v3473);
                                                                bool v3486 = (v3485 | v3484);
                                                                if (v3486)
                                                                {
                                                                    v4583 = v2800;
                                                                    v4584 = 0.0f;
                                                                    v4585 = v3467;
                                                                    v4586 = true;
                                                                    _go_4582 = true;
                                                                }
                                                                else
                                                                {
                                                                    v4090 = v3472;
                                                                    v4091 = v3483;
                                                                    v4092 = v2817;
                                                                    v4093 = v3468;
                                                                    v4094 = v3465;
                                                                    v4095 = v3467;
                                                                    v4096 = v3409;
                                                                    v4097 = v3411;
                                                                    v4098 = v3412;
                                                                    v4099 = v3420;
                                                                    v4100 = v3425;
                                                                    _go_4089 = true;
                                                                }
                                                            }
                                                            else
                                                            {
                                                                v4589 = v2800;
                                                                v4590 = v2434;
                                                                _go_4588 = true;
                                                            }
                                                        }
                                                        if (_go_4089)
                                                        {
                                                            float v4101 = rcp(v4092);
                                                            uint v4102 = (v4090 >> (7u & 31u));
                                                            uint v4103 = Ubfe(1u, 5u, v4094);
                                                            uint v4104 = Ubfe(1u, 6u, v4093);
                                                            float v4105 = (v4091 * v4101);
                                                            bool v4106 = (v4091 == 0.0f);
                                                            float v4107 = (v4106 ? 0.0f : v4105);
                                                            float v4108 = saturate(v4107);
                                                            float v4109 = max(asfloat(0x3D000000u), v4108);
                                                            float v4110 = (v4109 * v4109);
                                                            float v4111 = min(asfloat(0x3AA20000u), v4110);
                                                            float v4112 = min(asfloat(0x3C1C4000u), v4110);
                                                            float v4113 = min(asfloat(0x3D161000u), v4110);
                                                            float v4114 = min(asfloat(0x3DCD0800u), v4110);
                                                            float v4115 = (asfloat(0xBA800000u) + v4111);
                                                            float v4116 = saturate(v4115);
                                                            float v4117 = (asfloat(0xBAA20000u) + v4112);
                                                            float v4118 = saturate(v4117);
                                                            float v4119 = (asfloat(0xBC1C4000u) + v4113);
                                                            float v4120 = saturate(v4119);
                                                            float v4121 = (asfloat(0xBD161000u) + v4114);
                                                            float v4122 = saturate(v4121);
                                                            bool v4123 = (1u == v4103);
                                                            float v4124 = (v4096 ? 0.0f : v4116);
                                                            float v4125 = mad(asfloat(0x39AAAAABu), v2799, v4124);
                                                            float v4126 = min(asfloat(0x3E64C400u), v4110);
                                                            float v4127 = (v4097 ? 0.0f : v4118);
                                                            float v4128 = (v4125 + v4127);
                                                            float v4129 = min(asfloat(0x3EDF2200u), v4110);
                                                            float v4130 = (asfloat(0xBDCD0800u) + v4126);
                                                            float v4131 = saturate(v4130);
                                                            float v4132 = (v4098 ? 0.0f : v4120);
                                                            float v4133 = (v4128 + v4132);
                                                            float v4134 = min(asfloat(0x3F45C100u), v4110);
                                                            float v4135 = (asfloat(0xBE64C400u) + v4129);
                                                            float v4136 = saturate(v4135);
                                                            float v4137 = (v4099 ? 0.0f : v4122);
                                                            float v4138 = (v4133 + v4137);
                                                            float v4139 = (asfloat(0xBEDF2200u) + v4134);
                                                            float v4140 = saturate(v4139);
                                                            bool v4141 = (1u == v4104);
                                                            float v4142 = min(asfloat(0x3FA32080u), v4110);
                                                            float v4143 = (v4100 ? 0.0f : v4131);
                                                            float v4144 = (v4138 + v4143);
                                                            float v4145 = (v4141 ? v4140 : 0.0f);
                                                            float v4146 = (v4123 ? v4136 : 0.0f);
                                                            float v4147 = (v4144 + v4146);
                                                            v4565 = v2800;
                                                            v4566 = v4102;
                                                            v4567 = v4110;
                                                            v4568 = v4147;
                                                            v4569 = v4145;
                                                            v4570 = v4142;
                                                            v4571 = v4095;
                                                            _go_4564 = true;
                                                        }
                                                    }
                                                }
                                                else
                                                {
                                                    uint v2143 = asuint(v2134);
                                                    uint v2144 = asuint(v2136);
                                                    float v2145 = abs(v2138);
                                                    float v2146 = abs(v2134);
                                                    bool v2147 = (v2145 < v2146);
                                                    float v2148 = abs(v2136);
                                                    bool v2149 = (v2145 < v2148);
                                                    v2150 = (2147483647u & v2143);
                                                    v2151 = (2147483647u & v2144);
                                                    v2152 = (v2149 | v2147);
                                                    bool v2153 = (v2152 != true);
                                                    if (v2153)
                                                    {
                                                        v2192 = v2150;
                                                        v2193 = v2151;
                                                    }
                                                    else
                                                    {
                                                        uint v2155 = asuint(v2134);
                                                        uint v2156 = asuint(v2136);
                                                        uint v2157 = asuint(v2138);
                                                        uint v2158 = (2147483647u & v2157);
                                                        float v2159 = asfloat(v2151);
                                                        float v2160 = asfloat(v2150);
                                                        bool v2161 = (v2159 < v2160);
                                                        float v2162 = asfloat(v2158);
                                                        bool v2163 = (v2159 < v2162);
                                                        bool v2164 = (v2163 | v2161);
                                                        uint v2165 = (2147483648u & v2155);
                                                        uint v2166 = (1065353216u | v2165);
                                                        bool v2167 = (0.0f < v2134);
                                                        bool v2168 = (0.0f > v2134);
                                                        bool v2169 = (v2167 | v2168);
                                                        bool v2170 = (v2161 & v1695);
                                                        bool v2171 = (v2163 ? v1695 : v2170);
                                                        bool v2172 = (v2169 & v2171);
                                                        uint v2173 = (v2172 ? v2166 : 0u);
                                                        float v2174 = asfloat(v2173);
                                                        float v2175 = (0.0f - v2174);
                                                        uint v2176 = asuint(v2175);
                                                        uint v2177 = (2147483648u & v2156);
                                                        uint v2178 = (1065353216u | v2177);
                                                        bool v2179 = (0.0f < v2136);
                                                        bool v2180 = (0.0f > v2136);
                                                        bool v2181 = (v2179 | v2180);
                                                        uint v2182 = (v2164 ? v2176 : 0u);
                                                        bool v2183 = (v2181 & v1695);
                                                        uint v2184 = (v2183 ? v2178 : 0u);
                                                        uint v2185 = (v2164 ? 0u : v2184);
                                                        float v2186 = asfloat(v2185);
                                                        float v2187 = (0.0f - v2186);
                                                        float v2188 = (v2164 ? v2186 : v2187);
                                                        uint v2189 = asuint(v2188);
                                                        v2192 = v2189;
                                                        v2193 = v2182;
                                                    }
                                                    uint v2194 = asuint(v2138);
                                                    uint v2195 = (2147483648u & v2194);
                                                    uint v2196 = (1065353216u | v2195);
                                                    bool v2197 = (0.0f < v2138);
                                                    bool v2198 = (0.0f > v2138);
                                                    bool v2199 = (v2197 | v2198);
                                                    uint v2200 = (v2152 ? v2193 : 0u);
                                                    bool v2201 = (v2199 & v1695);
                                                    uint v2202 = (v2201 ? v2196 : 0u);
                                                    uint v2203 = (v2152 ? v2192 : v2202);
                                                    float v2204 = asfloat(v2203);
                                                    float v2205 = (0.0f - v2204);
                                                    float v2206 = (v2152 ? v2204 : v2205);
                                                    float v2207 = asfloat(v2200);
                                                    float v2208 = (v2207 * v2136);
                                                    float v2209 = (v2207 * v2134);
                                                    bool v2210 = (v2125 & v1695);
                                                    uint v2211 = (v2210 ? 1u : 0u);
                                                    float v2212 = -(v2209);
                                                    float v2213 = mad(v2206, v2138, v2212);
                                                    float v2214 = (v2136 * v2206);
                                                    float v2215 = (v2213 * v2213);
                                                    float v2216 = mad(v2208, v2208, v2215);
                                                    float v2217 = mad(v2214, v2214, v2216);
                                                    float v2218 = max(v2217, asfloat(0x00800000u));
                                                    float v2219 = rsqrt(v2218);
                                                    float v2220 = (v2213 * v2219);
                                                    float v2221 = (v2219 * v2208);
                                                    float v2222 = -(v2214);
                                                    float v2223 = (v2219 * v2222);
                                                    float v2224 = (v2220 * v2134);
                                                    float v2225 = -(v2224);
                                                    float v2226 = mad(v2221, v2136, v2225);
                                                    float v2227 = (v2221 * v2138);
                                                    float v2228 = -(v2227);
                                                    float v2229 = mad(v2223, v2134, v2228);
                                                    float v2230 = (v2223 * v2136);
                                                    float v2231 = -(v2230);
                                                    float v2232 = mad(v2220, v2138, v2231);
                                                    float v2233 = abs(v1974);
                                                    float v2234 = (asfloat(0x3FCCCCCDu) * v2233);
                                                    float v2235 = (v2234 * v2040);
                                                    float v2236 = (v2234 * v2039);
                                                    float v2237 = (v2235 * v2235);
                                                    float v2238 = mad(v2236, v2232, v2134);
                                                    float v2239 = mad(v2236, v2226, v2138);
                                                    float v2240 = -(v2236);
                                                    float v2241 = mad(v2240, v2232, v2134);
                                                    float v2242 = mad(v2240, v2226, v2138);
                                                    float v2243 = mad(v2236, v2236, v2237);
                                                    float v2244 = mad(v2235, v2221, v2238);
                                                    float v2245 = mad(v2235, v2223, v2239);
                                                    float v2246 = -(v2235);
                                                    float v2247 = mad(v2246, v2221, v2241);
                                                    float v2248 = mad(v2246, v2223, v2242);
                                                    float v2249 = sqrt(v2243);
                                                    float v2250 = (v2249 * v2065);
                                                    float v2251 = mad(v2236, v2229, v2136);
                                                    float v2252 = mad(v2240, v2229, v2136);
                                                    float v2253 = mad(0.5f, v2250, v2140);
                                                    float v2254 = mad(v2235, v2220, v2251);
                                                    float v2255 = mad(v2246, v2220, v2252);
                                                    float v2256 = abs(v2244);
                                                    float v2257 = abs(v2254);
                                                    float v2258 = abs(v2245);
                                                    bool v2259 = (v2258 >= v2256);
                                                    bool v2260 = (v2258 >= v2257);
                                                    bool v2261 = (v2259 & v2260);
                                                    bool v2262 = (v2257 >= v2256);
                                                    bool v2263 = (v2245 < 0.0f);
                                                    bool v2264 = (v2254 < 0.0f);
                                                    bool v2265 = (v2244 < 0.0f);
                                                    float v2266 = (v2263 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2267 = (v2264 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2268 = (v2265 ? 1.0f : 0.0f);
                                                    float v2269 = (v2262 ? v2267 : v2268);
                                                    float v2270 = (v2261 ? v2266 : v2269);
                                                    float v2271 = abs(v2247);
                                                    float v2272 = abs(v2255);
                                                    float v2273 = abs(v2248);
                                                    bool v2274 = (v2273 >= v2271);
                                                    bool v2275 = (v2273 >= v2272);
                                                    bool v2276 = (v2274 & v2275);
                                                    bool v2277 = (v2272 >= v2271);
                                                    bool v2278 = (v2248 < 0.0f);
                                                    bool v2279 = (v2255 < 0.0f);
                                                    bool v2280 = (v2247 < 0.0f);
                                                    float v2281 = (v2278 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v2282 = (v2279 ? asfloat(0x40400000u) : 2.0f);
                                                    float v2283 = (v2280 ? 1.0f : 0.0f);
                                                    float v2284 = (v2277 ? v2282 : v2283);
                                                    float v2285 = (v2276 ? v2281 : v2284);
                                                    float v2286 = (v2262 ? v2254 : v2244);
                                                    float v2287 = (v2261 ? v2245 : v2286);
                                                    float v2288 = (v2287 * 2.0f);
                                                    float v2289 = (v2277 ? v2255 : v2247);
                                                    float v2290 = (v2276 ? v2248 : v2289);
                                                    float v2291 = (v2290 * 2.0f);
                                                    float v2292 = -(v2254);
                                                    float v2293 = -(v2245);
                                                    float v2294 = (v2264 ? v2293 : v2245);
                                                    float v2295 = (v2262 ? v2294 : v2292);
                                                    float v2296 = (v2261 ? v2292 : v2295);
                                                    uint v2297 = (uint)(v2270);
                                                    uint v2298 = (uint)(v2285);
                                                    float v2299 = -(v2244);
                                                    float v2300 = (v2263 ? v2299 : v2244);
                                                    float v2301 = (v2265 ? v2245 : v2293);
                                                    float v2302 = (v2262 ? v2244 : v2301);
                                                    float v2303 = (v2261 ? v2300 : v2302);
                                                    float v2304 = abs(v2288);
                                                    float v2305 = rcp(v2304);
                                                    float v2306 = -(v2255);
                                                    float v2307 = -(v2248);
                                                    float v2308 = (v2279 ? v2307 : v2248);
                                                    float v2309 = (v2277 ? v2308 : v2306);
                                                    float v2310 = (v2276 ? v2306 : v2309);
                                                    float v2311 = -(v2247);
                                                    float v2312 = (v2278 ? v2311 : v2247);
                                                    float v2313 = (v2280 ? v2248 : v2307);
                                                    float v2314 = (v2277 ? v2247 : v2313);
                                                    float v2315 = (v2276 ? v2312 : v2314);
                                                    uint v2316 = (v2297 >> (v2211 & 31u));
                                                    uint v2317 = (v2298 >> (v2211 & 31u));
                                                    float v2318 = abs(v2291);
                                                    float v2319 = rcp(v2318);
                                                    float v2320 = (float)(v2316);
                                                    float v2321 = (float)(v2317);
                                                    float v2322 = mad(v2305, v2303, 0.5f);
                                                    float v2323 = mad(v2305, v2296, 0.5f);
                                                    float v2324 = mad(v2319, v2315, 0.5f);
                                                    float v2325 = mad(v2319, v2310, 0.5f);
                                                    uint v2326 = (v2123 & 134217727u);
                                                    Texture2DArray<float4> _ht_2328 = ResourceDescriptorHeap[v2326];
                                                    float4 v2331 = float4(_ht_2328.SampleCmpLevelZero(s1, float3(v2322, v2323, v2320), v2253), 0.0f, 0.0f, 0.0f);
                                                    float v2332 = v2331.x;
                                                    float4 v2333 = float4(_ht_2328.SampleCmpLevelZero(s1, float3(v2324, v2325, v2321), v2253), 0.0f, 0.0f, 0.0f);
                                                    float v2334 = v2333.x;
                                                    v4599 = v2332;
                                                    v4600 = v2334;
                                                    v4601 = v2211;
                                                }
                                            }
                                            if (_go_4564)
                                            {
                                                uint v4572 = (1u & v4566);
                                                float v4573 = (asfloat(0xBF45C100u) + v4570);
                                                float v4574 = saturate(v4573);
                                                float v4575 = rcp(v4567);
                                                float v4576 = (v4568 + v4569);
                                                bool v4577 = (1u == v4572);
                                                float v4578 = (v4577 ? v4574 : 0.0f);
                                                float v4579 = (v4576 + v4578);
                                                float v4580 = (v4579 * v4575);
                                                v4583 = v4565;
                                                v4584 = v4580;
                                                v4585 = v4571;
                                                v4586 = false;
                                                _go_4582 = true;
                                            }
                                            if (_go_4582)
                                            {
                                                float v4587 = (v4586 ? v4583 : v4584);
                                                v4589 = v4587;
                                                v4590 = v4585;
                                                _go_4588 = true;
                                            }
                                            if (_go_4588)
                                            {
                                                v4595 = v4589;
                                                v4596 = v4589;
                                                v4597 = v4590;
                                                _go_4594 = true;
                                            }
                                            if (_go_4594)
                                            {
                                                v4599 = v4595;
                                                v4600 = v4596;
                                                v4601 = v4597;
                                            }
                                            float v4602 = (0.0f - v1882);
                                            v4604 = v4599;
                                            v4605 = v4600;
                                            v4606 = v4602;
                                            v4607 = v4601;
                                            _go_4603 = true;
                                        }
                                        else
                                        {
                                            v4609 = 0.0f;
                                            v4610 = 1.0f;
                                            v4611 = 0.0f;
                                            v4612 = v1761;
                                            v4613 = v1878;
                                        }
                                    }
                                    else
                                    {
                                        v4604 = 0.0f;
                                        v4605 = 1.0f;
                                        v4606 = 0.0f;
                                        v4607 = v1878;
                                        _go_4603 = true;
                                    }
                                    if (_go_4603)
                                    {
                                        v4609 = v4604;
                                        v4610 = v4605;
                                        v4611 = v4606;
                                        v4612 = v1714;
                                        v4613 = v4607;
                                    }
                                    uint v4614 = WaveReadLaneFirst(v4612);
                                    v4616 = v4614;
                                    v4617 = v4609;
                                    v4618 = v4610;
                                    v4619 = v4611;
                                    v4620 = v4613;
                                }
                                else
                                {
                                    v4616 = v1714;
                                    v4617 = 0.0f;
                                    v4618 = 1.0f;
                                    v4619 = 0.0f;
                                    v4620 = v1472;
                                }
                                v4621 = (v4616 * 136u);
                                uint v4622 = (v27 >> (28u & 31u));
                                uint v4623 = (v4622 & 12u);
                                uint v4624 = (2147483584u - v4623);
                                uint v4625 = min(v4621, v4624);
                                uint v4626 = (v4625 + v4623);
                                float4 v4627 = float4(t0.Load<float>(v4626), 0.0f, 0.0f, 0.0f);
                                v4628 = v4627.x;
                                if (v1740)
                                {
                                    v4654 = 0.0f;
                                }
                                else
                                {
                                    uint v4630 = (v236 * 48u);
                                    uint v4631 = (v4630 + 12u);
                                    uint v4632 = (v27 >> (20u & 31u));
                                    uint v4633 = (v4632 & 12u);
                                    uint v4634 = (2147483584u - v4633);
                                    uint v4635 = min(v4631, v4634);
                                    uint v4636 = (v4635 + v4633);
                                    float4 v4637 = float4(t4.Load<float>(v4636), 0.0f, 0.0f, 0.0f);
                                    float v4638 = v4637.x;
                                    uint v4639 = asuint(v4638);
                                    uint v4640 = (v4639 >> (16u & 31u));
                                    uint v4641 = (v4640 << (5u & 31u));
                                    uint v4642 = (v4641 + 24u);
                                    uint v4643 = (v27 >> (22u & 31u));
                                    uint v4644 = (v4643 & 12u);
                                    uint v4645 = (v4642 + v4644);
                                    float4 v4646 = float4(t3.Load<float>(v4645), 0.0f, 0.0f, 0.0f);
                                    float v4647 = v4646.x;
                                    uint v4648 = asuint(v4647);
                                    uint v4649 = (v4648 >> (24u & 31u));
                                    float v4650 = (float)(v4649);
                                    float v4651 = (asfloat(0x3B808081u) * v4650);
                                    v4654 = v4651;
                                }
                                uint v4655 = (v1252 << (9u & 31u));
                                float v4656 = (v1132 * v1484);
                                float v4657 = mad(v1155, v1485, v4656);
                                v4658 = mad(v1133, v1483, v4657);
                                bool v4659 = (v450 & v183);
                                bool v4660 = (v1166 ? v450 : v4659);
                                uint v4661 = (v4655 + 20u);
                                v4662 = saturate(v4658);
                                bool v4663 = (0.0f < v4662);
                                float4 v4664 = t7.Load(int4(asint(v1767), asint(v1764), 0, 0));
                                float v4665 = v4664.x;
                                float4 v4666 = t7.Load(int4(asint(v1767), asint(v1764), 1, 0));
                                float v4667 = v4666.x;
                                uint v4668 = (v27 & 12u);
                                uint v4669 = (1520u + v4668);
                                float4 v4670 = float4(t129.Load<float>(v4669), 0.0f, 0.0f, 0.0f);
                                float v4671 = v4670.x;
                                uint v4672 = asuint(v4671);
                                uint v4673 = (v4672 & 63u);
                                float v4674 = (float)(v4673);
                                uint v4675 = (v4621 + 96u);
                                uint v4676 = (v27 >> (28u & 31u));
                                uint v4677 = (v4676 & 12u);
                                uint v4678 = (2147483584u - v4677);
                                uint v4679 = min(v4675, v4678);
                                uint v4680 = (v4679 + v4677);
                                float4 v4681 = float4(t0.Load<float>(v4680), 0.0f, 0.0f, 0.0f);
                                v4682 = v4681.x;
                                uint v4683 = (v27 >> (26u & 31u));
                                uint v4684 = (v4683 & 12u);
                                uint v4685 = (v4661 + v4684);
                                uint v4686 = min(v4685, 2147483584u);
                                float4 v4687 = float4(t1.Load<float2>(v4686), 0.0f, 0.0f);
                                v4688 = v4687.x;
                                v4689 = v4687.y;
                                float v4690 = mad(asfloat(0x3F1E377Au), v4674, v4665);
                                v4691 = mad(asfloat(0x3F1E377Au), v4674, v4667);
                                float v4692 = frac(v4690);
                                bool v4693 = (v4692 >= 1.0f);
                                float v4694 = (v4693 ? asfloat(0x3F7FFFFFu) : v4692);
                                float v4695 = frac(v4691);
                                bool v4696 = (v4695 >= 1.0f);
                                v4697 = (v4696 ? asfloat(0x3F7FFFFFu) : v4695);
                                float v4698 = trunc(v4694);
                                float v4699 = (v4694 - v4698);
                                float v4700 = (v4660 ? asfloat(0x3E1EB852u) : 0.0f);
                                float v4701 = (v4654 + v4700);
                                float v4702 = round(v4699);
                                v4703 = (v4699 - v4702);
                                v4704 = mad(v4701, v1132, v380);
                                v4705 = mad(v4701, v1133, v379);
                                v4706 = mad(v4701, v1155, v378);
                                bool v4707 = (v1179 & v1173);
                                bool v4708 = (v4707 != true);
                                bool v4709 = (v1179 != true);
                                bool v4710 = (v1698 ? v4709 : v4708);
                                bool v4711 = (v4663 ? v4710 : true);
                                if (v4711)
                                {
                                    v4744 = 0.0f;
                                    v4745 = v4691;
                                }
                                else
                                {
                                    float v4713 = (v4704 * v4704);
                                    float v4714 = mad(v4706, v4706, v4713);
                                    float v4715 = mad(v4705, v4705, v4714);
                                    float v4716 = max(v4715, asfloat(0x00800000u));
                                    float v4717 = rsqrt(v4716);
                                    uint v4718 = (v27 & 12u);
                                    uint v4719 = (308u + v4718);
                                    float4 v4720 = float4(t129.Load<float>(v4719), 0.0f, 0.0f, 0.0f);
                                    float v4721 = v4720.x;
                                    float v4722 = (v4704 * v4717);
                                    float v4723 = (v4706 * v4717);
                                    float v4724 = (v4705 * v4717);
                                    float v4725 = (v1132 * v4722);
                                    float v4726 = -(v4723);
                                    float v4727 = -(v4725);
                                    float v4728 = mad(v1155, v4726, v4727);
                                    float v4729 = -(v1133);
                                    float v4730 = mad(v4729, v4724, v4728);
                                    float v4731 = max(asfloat(0x3D000000u), v4662);
                                    float v4732 = (v4721 * 0.5f);
                                    float v4733 = (v4721 * -0.5f);
                                    float v4734 = (v4730 * v1034);
                                    float v4735 = rcp(v4731);
                                    float v4736 = min(v4734, v4733);
                                    float v4737 = max(v4734, v4733);
                                    float v4738 = min(v4737, v4732);
                                    float v4739 = max(v4736, v4738);
                                    float v4740 = abs(v4739);
                                    float v4741 = (v4740 * v4735);
                                    v4744 = v4741;
                                    v4745 = v4733;
                                }
                                bool _go_7092 = false;
                                bool _go_7418 = false;
                                bool _go_7425 = false;
                                bool _go_7433 = false;
                                bool _go_7440 = false;
                                v4746 = asuint(v4628);
                                uint v4747 = Ubfe(1u, 5u, v4746);
                                uint v4748 = asuint(v4658);
                                float v4749 = (v4703 * asfloat(0x40C90FDBu));
                                v4750 = (v4747 != 0u);
                                v4751 = (0.0f >= v4658);
                                uint v4752 = (2147483647u & v4748);
                                v4753 = cos(v4749);
                                v4754 = sin(v4749);
                                uint v4755 = (v4621 + 112u);
                                uint v4756 = (v1216 ? 1065353216u : v4752);
                                float v4757 = (asfloat(0x3D99999Au) + v4744);
                                v4758 = asfloat(v4756);
                                float v4759 = saturate(v4758);
                                bool v4760 = (v1157 != true);
                                bool v4761 = (v1173 & v4760);
                                bool v4762 = (v1175 ? false : v4761);
                                bool v4763 = (v1175 | v1157);
                                bool v4764 = (v4763 != true);
                                bool v4765 = (v1698 ? v4764 : v4762);
                                bool v4766 = (v1176 & v4765);
                                bool v4767 = (v1695 & v4766);
                                bool v4768 = (v4751 & v4767);
                                float v4769 = (v4768 ? v4757 : v4744);
                                uint v4770 = (v4746 & 3u);
                                v4771 = (-1.0f + v4759);
                                v4772 = (v1216 ? 0.0f : v4769);
                                uint v4773 = (v27 >> (28u & 31u));
                                uint v4774 = (v4773 & 12u);
                                uint v4775 = (2147483584u - v4774);
                                uint v4776 = min(v4755, v4775);
                                uint v4777 = (v4776 + v4774);
                                float4 v4778 = float4(t0.Load<float>(v4777), 0.0f, 0.0f, 0.0f);
                                float v4779 = v4778.x;
                                uint v4780 = asuint(v4779);
                                v4781 = (v4780 & 2147483647u);
                                bool v4782 = (asint(v4616) > -1);
                                uint v4783 = (v4782 ? v4770 : 0u);
                                bool v4784 = (v4783 == 3u);
                                if (v4784)
                                {
                                    uint v6969 = (v4621 + 48u);
                                    uint v6970 = Ubfe(8u, 16u, v4746);
                                    uint v6971 = (v4621 + 100u);
                                    uint v6972 = (v6970 << (7u & 31u));
                                    float v6973 = (float)(v6972);
                                    uint v6974 = Ubfe(8u, 8u, v4746);
                                    uint v6975 = (v6974 << (7u & 31u));
                                    v6976 = (float)(v6975);
                                    uint v6977 = (v27 >> (28u & 31u));
                                    uint v6978 = (v6977 & 12u);
                                    uint v6979 = (2147483584u - v6978);
                                    uint v6980 = min(v6969, v6979);
                                    uint v6981 = (v6980 + v6978);
                                    float4 v6982 = float4(t0.Load<float2>(v6981), 0.0f, 0.0f);
                                    float v6983 = v6982.x;
                                    float v6984 = v6982.y;
                                    uint v6985 = (v4621 + 56u);
                                    uint v6986 = min(v6985, v6979);
                                    uint v6987 = (v6986 + v6978);
                                    float4 v6988 = float4(t0.Load<float2>(v6987), 0.0f, 0.0f);
                                    float v6989 = v6988.x;
                                    float v6990 = v6988.y;
                                    uint v6991 = (v27 >> (2u & 31u));
                                    uint v6992 = (v6991 & 12u);
                                    uint v6993 = (220u + v6992);
                                    float4 v6994 = float4(t130.Load<float3>(v6993), 0.0f);
                                    float v6995 = v6994.x;
                                    float v6996 = v6994.y;
                                    float v6997 = v6994.z;
                                    uint v6998 = (v4621 + 16u);
                                    uint v6999 = min(v6998, v6979);
                                    uint v7000 = (v6999 + v6978);
                                    float4 v7001 = float4(t0.Load<float2>(v7000), 0.0f, 0.0f);
                                    float v7002 = v7001.x;
                                    float v7003 = v7001.y;
                                    uint v7004 = (v4621 + 24u);
                                    uint v7005 = min(v7004, v6979);
                                    uint v7006 = (v7005 + v6978);
                                    float4 v7007 = float4(t0.Load<float2>(v7006), 0.0f, 0.0f);
                                    float v7008 = v7007.x;
                                    float v7009 = v7007.y;
                                    uint v7010 = (v4621 + 32u);
                                    uint v7011 = min(v7010, v6979);
                                    uint v7012 = (v7011 + v6978);
                                    float4 v7013 = float4(t0.Load<float2>(v7012), 0.0f, 0.0f);
                                    float v7014 = v7013.x;
                                    float v7015 = v7013.y;
                                    uint v7016 = (v4621 + 40u);
                                    uint v7017 = min(v7016, v6979);
                                    uint v7018 = (v7017 + v6978);
                                    float4 v7019 = float4(t0.Load<float2>(v7018), 0.0f, 0.0f);
                                    float v7020 = v7019.x;
                                    float v7021 = v7019.y;
                                    uint v7022 = (v4621 + 92u);
                                    uint v7023 = min(v7022, v6979);
                                    uint v7024 = (v7023 + v6978);
                                    float4 v7025 = float4(t0.Load<float>(v7024), 0.0f, 0.0f, 0.0f);
                                    float v7026 = v7025.x;
                                    uint v7027 = min(v6971, v6979);
                                    uint v7028 = (v7027 + v6978);
                                    float4 v7029 = float4(t0.Load<float>(v7028), 0.0f, 0.0f, 0.0f);
                                    v7030 = v7029.x;
                                    uint v7031 = (v4621 + 4u);
                                    uint v7032 = min(v7031, v6979);
                                    uint v7033 = (v7032 + v6978);
                                    float4 v7034 = float4(t0.Load<float>(v7033), 0.0f, 0.0f, 0.0f);
                                    float v7035 = v7034.x;
                                    v7036 = asuint(v7035);
                                    float v7037 = (v6989 + v4704);
                                    float v7038 = (v6984 + v4706);
                                    float v7039 = (v6990 + v4705);
                                    float v7040 = (v6996 + v7037);
                                    float v7041 = (v6995 + v7038);
                                    float v7042 = (v6997 + v7039);
                                    float v7043 = (v7021 * v7040);
                                    float v7044 = (v7040 * v7040);
                                    float v7045 = (v7014 * v7040);
                                    float v7046 = (v7003 * v7040);
                                    float v7047 = mad(v7020, v7041, v7043);
                                    float v7048 = mad(v7041, v7041, v7044);
                                    float v7049 = mad(v7009, v7041, v7045);
                                    float v7050 = mad(v7002, v7041, v7046);
                                    float v7051 = mad(v6983, v7042, v7047);
                                    float v7052 = mad(v7042, v7042, v7048);
                                    v7053 = mad(v7015, v7042, v7049);
                                    float v7054 = mad(v7008, v7042, v7050);
                                    float v7055 = rcp(v7051);
                                    float v7056 = sqrt(v7052);
                                    v7057 = rcp(v6973);
                                    float v7058 = (v7054 * v7055);
                                    bool v7059 = (v7054 == 0.0f);
                                    float v7060 = (v7059 ? 0.0f : v7058);
                                    float v7061 = (v7053 * v7055);
                                    bool v7062 = (v7053 == 0.0f);
                                    float v7063 = (v7062 ? 0.0f : v7061);
                                    float v7064 = (v7056 - v4772);
                                    float v7065 = (v6976 * v7057);
                                    bool v7066 = (v6976 == 0.0f);
                                    v7067 = (v7066 ? 0.0f : v7065);
                                    v7068 = mad(v7063, 0.5f, 0.5f);
                                    v7069 = mad(v7060, -0.5f, 0.5f);
                                    float v7070 = -(v7030);
                                    v7071 = mad(v7026, v7064, v7070);
                                    bool v7072 = (v4750 != true);
                                    if (v7072)
                                    {
                                        float v7097 = (0.5f * v4753);
                                        float v7098 = asfloat(v4781);
                                        float v7099 = (v7098 * v7067);
                                        float v7100 = (v7098 * v4754);
                                        float v7101 = (0.5f * v4754);
                                        float v7102 = (asfloat(0x3E800000u) * v4753);
                                        float v7103 = (v7098 * v7097);
                                        float v7104 = (v7099 * v4753);
                                        float v7105 = (v7100 * v7100);
                                        float v7106 = (v7101 * v7099);
                                        float v7107 = (asfloat(0x3E800000u) * v4754);
                                        float v7108 = (v7103 * v7103);
                                        float v7109 = (v7098 * v7102);
                                        float v7110 = mad(v7104, v7104, v7105);
                                        float v7111 = (v7107 * v7099);
                                        float v7112 = mad(v7106, v7106, v7108);
                                        float v7113 = (v7109 * v7109);
                                        float v7114 = sqrt(v7110);
                                        float v7115 = -(v7097);
                                        float v7116 = mad(v7098, v7115, v7069);
                                        float v7117 = mad(v7101, v7099, v7068);
                                        float v7118 = mad(v7098, v4754, v7069);
                                        float v7119 = mad(v7111, v7111, v7113);
                                        float v7120 = sqrt(v7112);
                                        float v7121 = mad(v7099, v4753, v7068);
                                        float v7122 = -(v7098);
                                        float v7123 = mad(v4754, v7122, v7069);
                                        float v7124 = -(v7099);
                                        float v7125 = mad(v4753, v7124, v7068);
                                        float v7126 = mad(v7098, v7097, v7069);
                                        float v7127 = sqrt(v7119);
                                        float v7128 = mad(v7114, v4771, v7071);
                                        float v7129 = -(v7101);
                                        float v7130 = mad(v7099, v7129, v7068);
                                        float v7131 = mad(v7120, v4771, v7071);
                                        uint v7132 = (v7036 & 134217727u);
                                        Texture2D<float4> _ht_7134 = ResourceDescriptorHeap[v7132];
                                        float4 v7137 = float4(_ht_7134.SampleCmpLevelZero(s1, float2(v7118, v7121), v7128), 0.0f, 0.0f, 0.0f);
                                        float v7138 = v7137.x;
                                        float4 v7139 = float4(_ht_7134.SampleCmpLevelZero(s1, float2(v7116, v7117), v7131), 0.0f, 0.0f, 0.0f);
                                        float v7140 = v7139.x;
                                        float v7141 = -(v7107);
                                        float v7142 = mad(v7099, v7141, v7068);
                                        float4 v7143 = float4(_ht_7134.SampleCmpLevelZero(s1, float2(v7123, v7125), v7128), 0.0f, 0.0f, 0.0f);
                                        float v7144 = v7143.x;
                                        float4 v7145 = float4(_ht_7134.SampleCmpLevelZero(s1, float2(v7126, v7130), v7131), 0.0f, 0.0f, 0.0f);
                                        float v7146 = v7145.x;
                                        float v7147 = mad(v7098, v7102, v7069);
                                        float v7148 = mad(v7127, v4771, v7071);
                                        float v7149 = -(v7102);
                                        float v7150 = mad(v7098, v7149, v7069);
                                        float v7151 = mad(v7107, v7099, v7068);
                                        uint v7152 = (v4621 + 76u);
                                        float4 v7153 = float4(_ht_7134.SampleCmpLevelZero(s1, float2(v7147, v7142), v7148), 0.0f, 0.0f, 0.0f);
                                        float v7154 = v7153.x;
                                        float4 v7155 = float4(_ht_7134.SampleCmpLevelZero(s1, float2(v7150, v7151), v7148), 0.0f, 0.0f, 0.0f);
                                        float v7156 = v7155.x;
                                        uint v7157 = (v27 >> (28u & 31u));
                                        uint v7158 = (v7157 & 12u);
                                        uint v7159 = (2147483584u - v7158);
                                        uint v7160 = min(v7152, v7159);
                                        uint v7161 = (v7160 + v7158);
                                        float4 v7162 = float4(t0.Load<float>(v7161), 0.0f, 0.0f, 0.0f);
                                        v7163 = v7162.x;
                                        bool v7164 = (v7163 < v7098);
                                        bool v7165 = (v7163 <= 0.0f);
                                        v7166 = (v7140 + v7138);
                                        float v7167 = (v7146 + v7144);
                                        v7168 = (v7166 + v7154);
                                        v7169 = (v7167 + v7156);
                                        v7170 = (asfloat(0x3EAAAAABu) * v7168);
                                        bool v7171 = (v7164 | v4751);
                                        bool v7172 = (v7165 | v7171);
                                        if (v7172)
                                        {
                                            uint v7438 = asuint(v7166);
                                            float v7439 = (asfloat(0x3EAAAAABu) * v7169);
                                            v7441 = v7170;
                                            v7442 = 0u;
                                            v7443 = v7438;
                                            v7444 = v7439;
                                            _go_7440 = true;
                                        }
                                        else
                                        {
                                            float v7174 = rcp(v6976);
                                            float v7175 = (v6976 * v4754);
                                            float v7176 = (v6976 * v4753);
                                            float v7177 = (v7163 * v7175);
                                            float v7178 = (v7174 * v7176);
                                            bool v7179 = (v7176 == 0.0f);
                                            float v7180 = (v7179 ? 0.0f : v7178);
                                            float v7181 = (v7163 * v7176);
                                            float v7182 = (v7174 * v7175);
                                            bool v7183 = (v7175 == 0.0f);
                                            float v7184 = (v7183 ? 0.0f : v7182);
                                            float v7185 = (v7177 * v7057);
                                            bool v7186 = (v7177 == 0.0f);
                                            float v7187 = (v7186 ? 0.0f : v7185);
                                            float v7188 = (v7163 * v7180);
                                            float v7189 = (v7181 * v7057);
                                            bool v7190 = (v7181 == 0.0f);
                                            float v7191 = (v7190 ? 0.0f : v7189);
                                            float v7192 = (v7163 * v7184);
                                            float v7193 = mad(asfloat(0x3D100000u), v7187, v7068);
                                            float v7194 = mad(asfloat(0xBDC80000u), v7187, v7068);
                                            float v7195 = (v4753 - v4754);
                                            float v7196 = mad(asfloat(0x3D100000u), v7188, v7069);
                                            float v7197 = mad(asfloat(0xBDC80000u), v7188, v7069);
                                            float v7198 = (v4753 + v4754);
                                            float v7199 = mad(asfloat(0xBE440000u), v7192, v7069);
                                            uint v7200 = (v7036 & 134217727u);
                                            Texture2D<float4> _ht_7202 = ResourceDescriptorHeap[v7200];
                                            float4 v7205 = _ht_7202.SampleLevel(s2, float2(v7196, v7193), 0.0f);
                                            float v7206 = v7205.x;
                                            float4 v7207 = _ht_7202.SampleLevel(s2, float2(v7197, v7194), 0.0f);
                                            float v7208 = v7207.x;
                                            float v7209 = mad(asfloat(0x3E440000u), v7191, v7068);
                                            float v7210 = (v6976 * v7195);
                                            float v7211 = (asfloat(0x3EAB1811u) * v7198);
                                            float v7212 = (v4754 - v4753);
                                            float v7213 = mad(asfloat(0x3EA20000u), v7192, v7069);
                                            float4 v7214 = _ht_7202.SampleLevel(s2, float2(v7199, v7209), 0.0f);
                                            float v7215 = v7214.x;
                                            float v7216 = (v7211 * v6976);
                                            float v7217 = (v7174 * v7210);
                                            bool v7218 = (v7210 == 0.0f);
                                            float v7219 = (v7218 ? 0.0f : v7217);
                                            float v7220 = (v6976 * v7212);
                                            float v7221 = mad(asfloat(0xBEA20000u), v7191, v7068);
                                            float v7222 = (v7163 * v7216);
                                            float v7223 = (v7163 * v7219);
                                            float v7224 = (asfloat(0x3EEEF74Cu) * v7198);
                                            float4 v7225 = _ht_7202.SampleLevel(s2, float2(v7213, v7221), 0.0f);
                                            float v7226 = v7225.x;
                                            float v7227 = (v7174 * v7220);
                                            bool v7228 = (v7220 == 0.0f);
                                            float v7229 = (v7228 ? 0.0f : v7227);
                                            float v7230 = mad(v7222, v7057, v7068);
                                            float v7231 = mad(asfloat(0x3EAB1811u), v7223, v7069);
                                            float v7232 = (v7224 * v6976);
                                            float v7233 = (asfloat(0x3F1F1333u) * v7198);
                                            float v7234 = (v7163 * v7229);
                                            float v7235 = (asfloat(0x3F4C52B0u) * v7198);
                                            float4 v7236 = _ht_7202.SampleLevel(s2, float2(v7231, v7230), 0.0f);
                                            float v7237 = v7236.x;
                                            float v7238 = (v7163 * v7232);
                                            float v7239 = (v7163 * v7210);
                                            float v7240 = (v7233 * v6976);
                                            float v7241 = (v7235 * v6976);
                                            float v7242 = (v7163 * v7220);
                                            float v7243 = mad(asfloat(0x3EEEF74Cu), v7234, v7069);
                                            float v7244 = -(v7238);
                                            float v7245 = mad(v7057, v7244, v7068);
                                            float v7246 = (v7240 * v7174);
                                            bool v7247 = (v7240 == 0.0f);
                                            float v7248 = (v7247 ? 0.0f : v7246);
                                            float v7249 = (v7057 * v7239);
                                            bool v7250 = (v7239 == 0.0f);
                                            float v7251 = (v7250 ? 0.0f : v7249);
                                            float v7252 = (v7057 * v7242);
                                            bool v7253 = (v7242 == 0.0f);
                                            float v7254 = (v7253 ? 0.0f : v7252);
                                            float4 v7255 = _ht_7202.SampleLevel(s2, float2(v7243, v7245), 0.0f);
                                            float v7256 = v7255.x;
                                            float v7257 = -(v7248);
                                            float v7258 = mad(v7163, v7257, v7069);
                                            float v7259 = (v7241 * v7174);
                                            bool v7260 = (v7241 == 0.0f);
                                            float v7261 = (v7260 ? 0.0f : v7259);
                                            float v7262 = mad(asfloat(0x3F1F1333u), v7251, v7068);
                                            float v7263 = mad(asfloat(0x3F4C52B0u), v7254, v7068);
                                            float v7264 = mad(v7163, v7261, v7069);
                                            float4 v7265 = _ht_7202.SampleLevel(s2, float2(v7258, v7262), 0.0f);
                                            float v7266 = v7265.x;
                                            float4 v7267 = _ht_7202.SampleLevel(s2, float2(v7264, v7263), 0.0f);
                                            float v7268 = v7267.x;
                                            float v7269 = asfloat(v1769);
                                            float v7270 = abs(v7269);
                                            float v7271 = mad(v7270, v4758, v7030);
                                            float v7272 = min(asfloat(0x3CA3D70Au), v7271);
                                            float v7273 = (v7272 * v4697);
                                            float v7274 = mad(v7163, v7030, v7273);
                                            float v7275 = mad(asfloat(0xBD100000u), v7274, v7071);
                                            float v7276 = mad(asfloat(0xBDC80000u), v7274, v7071);
                                            float v7277 = mad(asfloat(0xBE440000u), v7274, v7071);
                                            float v7278 = mad(asfloat(0xBEA20000u), v7274, v7071);
                                            float v7279 = mad(asfloat(0xBF290000u), v7274, v7071);
                                            float v7280 = mad(asfloat(0xBF610000u), v7274, v7071);
                                            bool v7281 = (v7275 > v7206);
                                            bool v7282 = (v7276 > v7208);
                                            v7283 = (v7281 & v1695);
                                            float v7284 = mad(asfloat(0xBEF20000u), v7274, v7071);
                                            bool v7285 = (v7277 > v7215);
                                            v7286 = (v7282 & v1695);
                                            float v7287 = (v7286 ? asfloat(0x3F670000u) : 0.0f);
                                            float v7288 = (v7283 ? asfloat(0x3F770000u) : 0.0f);
                                            float v7289 = (v7287 + v7288);
                                            float v7290 = (v7288 * v7206);
                                            bool v7291 = (v7278 > v7226);
                                            v7292 = (v7285 & v1695);
                                            float v7293 = mad(v7287, v7208, v7290);
                                            float v7294 = (v7292 ? asfloat(0x3F4F0000u) : 0.0f);
                                            float v7295 = (v7289 + v7294);
                                            float v7296 = mad(v7294, v7215, v7293);
                                            bool v7297 = (v7284 > v7237);
                                            v7298 = (v7291 & v1695);
                                            uint v7299 = (v7286 ? 0u : 2u);
                                            float v7300 = (v7298 ? asfloat(0x3F2F0000u) : 0.0f);
                                            float v7301 = (v7295 + v7300);
                                            float v7302 = mad(v7300, v7226, v7296);
                                            bool v7303 = (v7279 > v7256);
                                            v7304 = (v7297 & v1695);
                                            float v7305 = mad(asfloat(0xBF908000u), v7274, v7071);
                                            float v7306 = (v7304 ? asfloat(0x3F070000u) : 0.0f);
                                            float v7307 = (v7301 + v7306);
                                            float v7308 = mad(v7306, v7237, v7302);
                                            bool v7309 = (v7280 > v7266);
                                            bool v7310 = (v7303 & v1695);
                                            uint v7311 = (v7283 ? 1u : 0u);
                                            uint v7312 = (v7298 ? 0u : 8u);
                                            bool v7313 = (v7305 > v7268);
                                            bool v7314 = (v7309 & v1695);
                                            float v7315 = (v7310 ? asfloat(0x3EAE0000u) : 0.0f);
                                            float v7316 = (v7307 + v7315);
                                            float v7317 = mad(v7315, v7256, v7308);
                                            uint v7318 = (v7299 | v7311);
                                            uint v7319 = (v7292 ? 0u : 4u);
                                            float v7320 = (v7314 ? asfloat(0x3DF80000u) : 0.0f);
                                            float v7321 = (v7316 + v7320);
                                            bool v7322 = (v7313 & v1695);
                                            float v7323 = mad(v7320, v7266, v7317);
                                            uint v7324 = (v7318 | v7319);
                                            uint v7325 = (v7324 | v7312);
                                            uint v7326 = (v7304 ? 0u : 16u);
                                            uint v7327 = (v7310 ? 0u : 32u);
                                            float v7328 = (v7322 ? asfloat(0xBE040000u) : 0.0f);
                                            float v7329 = (v7321 + v7328);
                                            float v7330 = mad(v7328, v7268, v7323);
                                            uint v7331 = (v7314 ? 0u : 64u);
                                            uint v7332 = (v7325 | v7326);
                                            v7333 = (v7332 | v7327);
                                            float v7334 = max(asfloat(0x3727C5ACu), v7329);
                                            bool v7335 = (0.0f < v7329);
                                            bool v7336 = (0.0f > v7329);
                                            bool v7337 = (v7335 | v7336);
                                            float v7338 = (v7174 + v7174);
                                            float v7339 = rcp(v7334);
                                            v7340 = (v7333 | v7331);
                                            uint v7341 = (v7322 ? 0u : 128u);
                                            v7342 = (v7340 | v7341);
                                            float v7343 = (v7330 * v7339);
                                            v7344 = asuint(v7343);
                                            float v7345 = -(v7330);
                                            float v7346 = mad(v7345, v7339, v7071);
                                            bool v7347 = (1u == v7342);
                                            float v7348 = max(asfloat(0x38D1B717u), v7343);
                                            float v7349 = (v7163 * v7346);
                                            float v7350 = rcp(v7348);
                                            bool v7351 = (v7337 & v1695);
                                            bool v7352 = (v7347 ? false : v1695);
                                            uint v7353 = WaveActiveCountBits(v7352);
                                            bool v7354 = (v7353 != 0u);
                                            float v7355 = (v7351 ? v7349 : 0.0f);
                                            v7356 = (v7355 * v7350);
                                            bool v7357 = (v7354 != true);
                                            bool v7358 = (v7356 <= v7338);
                                            bool v7359 = (v7358 | v7357);
                                            if (v7359)
                                            {
                                                v7426 = v7170;
                                                v7427 = 0.0f;
                                                v7428 = v7344;
                                                v7429 = true;
                                                _go_7425 = true;
                                            }
                                            else
                                            {
                                                float v7361 = rcp(v7163);
                                                uint v7362 = Ubfe(1u, 6u, v7340);
                                                uint v7363 = Ubfe(1u, 7u, v7342);
                                                float v7364 = (v7356 * v7361);
                                                bool v7365 = (v7356 == 0.0f);
                                                float v7366 = (v7365 ? 0.0f : v7364);
                                                float v7367 = saturate(v7366);
                                                float v7368 = max(asfloat(0x3D000000u), v7367);
                                                float v7369 = (v7368 * v7368);
                                                float v7370 = min(asfloat(0x3AA20000u), v7369);
                                                float v7371 = min(asfloat(0x3C1C4000u), v7369);
                                                float v7372 = min(asfloat(0x3D161000u), v7369);
                                                float v7373 = min(asfloat(0x3DCD0800u), v7369);
                                                float v7374 = (asfloat(0xBA800000u) + v7370);
                                                float v7375 = saturate(v7374);
                                                float v7376 = (asfloat(0xBAA20000u) + v7371);
                                                float v7377 = saturate(v7376);
                                                float v7378 = (asfloat(0xBC1C4000u) + v7372);
                                                float v7379 = saturate(v7378);
                                                float v7380 = (asfloat(0xBD161000u) + v7373);
                                                float v7381 = saturate(v7380);
                                                float v7382 = (v7283 ? 0.0f : v7375);
                                                float v7383 = mad(asfloat(0x39AAAAABu), v7168, v7382);
                                                float v7384 = min(asfloat(0x3E64C400u), v7369);
                                                float v7385 = (v7286 ? 0.0f : v7377);
                                                float v7386 = (v7383 + v7385);
                                                float v7387 = min(asfloat(0x3EDF2200u), v7369);
                                                float v7388 = (asfloat(0xBDCD0800u) + v7384);
                                                float v7389 = saturate(v7388);
                                                uint v7390 = Ubfe(1u, 5u, v7333);
                                                float v7391 = (v7292 ? 0.0f : v7379);
                                                float v7392 = (v7386 + v7391);
                                                float v7393 = min(asfloat(0x3F45C100u), v7369);
                                                float v7394 = (asfloat(0xBE64C400u) + v7387);
                                                float v7395 = saturate(v7394);
                                                bool v7396 = (1u == v7390);
                                                float v7397 = (v7298 ? 0.0f : v7381);
                                                float v7398 = (v7392 + v7397);
                                                float v7399 = (asfloat(0xBEDF2200u) + v7393);
                                                float v7400 = saturate(v7399);
                                                bool v7401 = (v7396 & v1695);
                                                bool v7402 = (1u == v7362);
                                                float v7403 = (v7304 ? 0.0f : v7389);
                                                float v7404 = (v7398 + v7403);
                                                float v7405 = min(asfloat(0x3FA32080u), v7369);
                                                float v7406 = rcp(v7369);
                                                bool v7407 = (v7402 & v1695);
                                                float v7408 = (v7401 ? v7395 : 0.0f);
                                                float v7409 = (v7404 + v7408);
                                                float v7410 = (asfloat(0xBF45C100u) + v7405);
                                                float v7411 = saturate(v7410);
                                                bool v7412 = (1u == v7363);
                                                float v7413 = (v7407 ? v7400 : 0.0f);
                                                float v7414 = (v7409 + v7413);
                                                bool v7415 = (v7412 & v1695);
                                                float v7416 = (v7415 ? v7411 : 0.0f);
                                                float v7417 = (v7414 + v7416);
                                                v7419 = v7170;
                                                v7420 = v7406;
                                                v7421 = v7417;
                                                v7422 = v7344;
                                                _go_7418 = true;
                                            }
                                        }
                                    }
                                    else
                                    {
                                        uint v7074 = asuint(v7053);
                                        float v7075 = (v4682 * v4754);
                                        float v7076 = (v4682 * v4753);
                                        float v7077 = mad(v4682, v4754, v7069);
                                        float v7078 = -(v4682);
                                        float v7079 = mad(v7078, v4753, v7069);
                                        float v7080 = mad(v7067, v7076, v7068);
                                        float v7081 = -(v7067);
                                        float v7082 = mad(v7081, v7075, v7068);
                                        uint v7083 = (v7036 & 134217727u);
                                        Texture2D<float4> _ht_7085 = ResourceDescriptorHeap[v7083];
                                        float4 v7088 = float4(_ht_7085.SampleCmpLevelZero(s1, float2(v7077, v7080), v7071), 0.0f, 0.0f, 0.0f);
                                        float v7089 = v7088.x;
                                        float4 v7090 = float4(_ht_7085.SampleCmpLevelZero(s1, float2(v7079, v7082), v7071), 0.0f, 0.0f, 0.0f);
                                        float v7091 = v7090.x;
                                        v7093 = v7089;
                                        v7094 = v7074;
                                        v7095 = v7091;
                                        _go_7092 = true;
                                    }
                                }
                                else
                                {
                                    uint v4786 = (v4621 + 48u);
                                    uint v4787 = (v4621 + 16u);
                                    uint v4788 = (v4621 + 92u);
                                    uint v4789 = (v27 >> (28u & 31u));
                                    uint v4790 = (v4789 & 12u);
                                    uint v4791 = (2147483584u - v4790);
                                    uint v4792 = min(v4786, v4791);
                                    uint v4793 = (v4792 + v4790);
                                    float4 v4794 = float4(t0.Load<float2>(v4793), 0.0f, 0.0f);
                                    float v4795 = v4794.x;
                                    float v4796 = v4794.y;
                                    uint v4797 = (v4621 + 56u);
                                    uint v4798 = min(v4797, v4791);
                                    uint v4799 = (v4798 + v4790);
                                    float4 v4800 = float4(t0.Load<float2>(v4799), 0.0f, 0.0f);
                                    float v4801 = v4800.x;
                                    float v4802 = v4800.y;
                                    uint v4803 = (v27 >> (2u & 31u));
                                    uint v4804 = (v4803 & 12u);
                                    uint v4805 = (220u + v4804);
                                    float4 v4806 = float4(t130.Load<float3>(v4805), 0.0f);
                                    float v4807 = v4806.x;
                                    float v4808 = v4806.y;
                                    float v4809 = v4806.z;
                                    uint v4810 = min(v4787, v4791);
                                    uint v4811 = (v4810 + v4790);
                                    float4 v4812 = float4(t0.Load<float2>(v4811), 0.0f, 0.0f);
                                    float v4813 = v4812.x;
                                    float v4814 = v4812.y;
                                    uint v4815 = (v4621 + 24u);
                                    uint v4816 = min(v4815, v4791);
                                    uint v4817 = (v4816 + v4790);
                                    float4 v4818 = float4(t0.Load<float2>(v4817), 0.0f, 0.0f);
                                    float v4819 = v4818.x;
                                    float v4820 = v4818.y;
                                    uint v4821 = (v4621 + 32u);
                                    uint v4822 = min(v4821, v4791);
                                    uint v4823 = (v4822 + v4790);
                                    float4 v4824 = float4(t0.Load<float2>(v4823), 0.0f, 0.0f);
                                    float v4825 = v4824.x;
                                    float v4826 = v4824.y;
                                    uint v4827 = (v4621 + 40u);
                                    uint v4828 = min(v4827, v4791);
                                    uint v4829 = (v4828 + v4790);
                                    float4 v4830 = float4(t0.Load<float2>(v4829), 0.0f, 0.0f);
                                    float v4831 = v4830.x;
                                    float v4832 = v4830.y;
                                    float v4833 = (v4801 + v4704);
                                    float v4834 = (v4796 + v4706);
                                    float v4835 = (v4802 + v4705);
                                    float v4836 = (v4808 + v4833);
                                    float v4837 = (v4807 + v4834);
                                    float v4838 = (v4809 + v4835);
                                    float v4839 = (v4814 * v4836);
                                    float v4840 = (v4825 * v4836);
                                    float v4841 = (v4832 * v4836);
                                    float v4842 = mad(v4813, v4837, v4839);
                                    float v4843 = mad(v4820, v4837, v4840);
                                    float v4844 = mad(v4831, v4837, v4841);
                                    uint v4845 = (v4621 + 4u);
                                    float v4846 = mad(v4819, v4838, v4842);
                                    float v4847 = mad(v4826, v4838, v4843);
                                    float v4848 = mad(v4795, v4838, v4844);
                                    uint v4849 = (v4621 + 100u);
                                    uint v4850 = min(v4788, v4791);
                                    uint v4851 = (v4850 + v4790);
                                    float4 v4852 = float4(t0.Load<float>(v4851), 0.0f, 0.0f, 0.0f);
                                    float v4853 = v4852.x;
                                    float v4854 = (v4846 * v4846);
                                    uint v4855 = min(v4849, v4791);
                                    uint v4856 = (v4855 + v4790);
                                    float4 v4857 = float4(t0.Load<float>(v4856), 0.0f, 0.0f, 0.0f);
                                    v4858 = v4857.x;
                                    uint v4859 = min(v4845, v4791);
                                    uint v4860 = (v4859 + v4790);
                                    float4 v4861 = float4(t0.Load<float>(v4860), 0.0f, 0.0f, 0.0f);
                                    float v4862 = v4861.x;
                                    v4863 = asuint(v4862);
                                    uint v4864 = Ubfe(1u, 6u, v4746);
                                    v4865 = (v4864 != 0u);
                                    float v4866 = mad(v4847, v4847, v4854);
                                    float v4867 = mad(v4848, v4848, v4866);
                                    float v4868 = sqrt(v4867);
                                    float v4869 = max(v4867, asfloat(0x00800000u));
                                    float v4870 = rsqrt(v4869);
                                    float v4871 = (v4868 - v4772);
                                    float v4872 = -(v4848);
                                    v4873 = (v4872 * v4870);
                                    float v4874 = -(v4858);
                                    v4875 = mad(v4853, v4871, v4874);
                                    float v4876 = -(v4847);
                                    v4877 = (v4876 * v4870);
                                    float v4878 = -(v4846);
                                    v4879 = (v4878 * v4870);
                                    bool v4880 = (v4750 != true);
                                    if (v4880)
                                    {
                                        v5075 = asuint(v4689);
                                        v5076 = (v5075 >> (30u & 31u));
                                        uint v5077 = (v5076 & 2u);
                                        v5078 = (v5077 == 0u);
                                        bool v5079 = (v5076 != 1u);
                                        bool v5080 = (v5079 & v5078);
                                        if (v5080)
                                        {
                                            float v5113 = abs(v4873);
                                            float v5114 = abs(v4879);
                                            bool v5115 = (v5113 < v5114);
                                            float v5116 = abs(v4877);
                                            bool v5117 = (v5113 < v5116);
                                            v5118 = (v5117 | v5115);
                                            bool v5119 = (v5118 != true);
                                            if (v5119)
                                            {
                                                v5158 = v4745;
                                                v5159 = v4620;
                                            }
                                            else
                                            {
                                                uint v5121 = asuint(v4873);
                                                uint v5122 = asuint(v4877);
                                                uint v5123 = asuint(v4879);
                                                uint v5124 = (2147483647u & v5123);
                                                uint v5125 = (2147483647u & v5122);
                                                uint v5126 = (2147483647u & v5121);
                                                float v5127 = asfloat(v5125);
                                                float v5128 = asfloat(v5124);
                                                bool v5129 = (v5127 < v5128);
                                                float v5130 = asfloat(v5126);
                                                bool v5131 = (v5127 < v5130);
                                                bool v5132 = (v5131 | v5129);
                                                uint v5133 = (2147483648u & v5123);
                                                uint v5134 = (1065353216u | v5133);
                                                bool v5135 = (0.0f < v4879);
                                                bool v5136 = (0.0f > v4879);
                                                bool v5137 = (v5135 | v5136);
                                                bool v5138 = (v5129 & v1695);
                                                bool v5139 = (v5131 ? v1695 : v5138);
                                                bool v5140 = (v5137 & v5139);
                                                uint v5141 = (v5140 ? v5134 : 0u);
                                                float v5142 = asfloat(v5141);
                                                float v5143 = (0.0f - v5142);
                                                uint v5144 = (2147483648u & v5122);
                                                uint v5145 = (1065353216u | v5144);
                                                bool v5146 = (0.0f < v4877);
                                                bool v5147 = (0.0f > v4877);
                                                bool v5148 = (v5146 | v5147);
                                                float v5149 = (v5132 ? v5143 : 0.0f);
                                                bool v5150 = (v5148 & v1695);
                                                uint v5151 = (v5150 ? v5145 : 0u);
                                                float v5152 = asfloat(v5151);
                                                float v5153 = (0.0f - v5152);
                                                float v5154 = (v5132 ? 0.0f : v5153);
                                                uint v5155 = asuint(v5154);
                                                v5158 = v5149;
                                                v5159 = v5155;
                                            }
                                            uint v5160 = asuint(v4873);
                                            uint v5161 = (2147483648u & v5160);
                                            uint v5162 = (1065353216u | v5161);
                                            bool v5163 = (0.0f < v4873);
                                            bool v5164 = (0.0f > v4873);
                                            bool v5165 = (v5163 | v5164);
                                            float v5166 = (v5118 ? v5158 : 0.0f);
                                            bool v5167 = (v5165 & v1695);
                                            uint v5168 = (v5167 ? v5162 : 0u);
                                            float v5169 = asfloat(v5168);
                                            float v5170 = (0.0f - v5169);
                                            float v5171 = asfloat(v5159);
                                            float v5172 = (v5118 ? v5171 : v5170);
                                            uint v5173 = asuint(v5172);
                                            v5175 = v5166;
                                            v5176 = v5173;
                                            v5177 = 0.0f;
                                        }
                                        else
                                        {
                                            uint v5082 = (v4621 + 64u);
                                            uint v5083 = (v27 >> (28u & 31u));
                                            uint v5084 = (v5083 & 12u);
                                            uint v5085 = (2147483584u - v5084);
                                            uint v5086 = min(v5082, v5085);
                                            uint v5087 = (v5086 + v5084);
                                            float4 v5088 = float4(t0.Load<float2>(v5087), 0.0f, 0.0f);
                                            float v5089 = v5088.x;
                                            float v5090 = v5088.y;
                                            uint v5091 = (v4621 + 72u);
                                            uint v5092 = min(v5091, v5085);
                                            uint v5093 = (v5092 + v5084);
                                            float4 v5094 = float4(t0.Load<float>(v5093), 0.0f, 0.0f, 0.0f);
                                            float v5095 = v5094.x;
                                            float v5096 = (v5090 * v4877);
                                            float v5097 = mad(v5089, v4879, v5096);
                                            float v5098 = mad(v5095, v4873, v5097);
                                            float v5099 = -(v5098);
                                            float v5100 = mad(v5099, v4877, v5090);
                                            float v5101 = mad(v5099, v4879, v5089);
                                            float v5102 = mad(v5099, v4873, v5095);
                                            float v5103 = (v5100 * v5100);
                                            float v5104 = mad(v5101, v5101, v5103);
                                            float v5105 = mad(v5102, v5102, v5104);
                                            float v5106 = max(v5105, asfloat(0x00800000u));
                                            float v5107 = rsqrt(v5106);
                                            float v5108 = (v5101 * v5107);
                                            uint v5109 = asuint(v5108);
                                            float v5110 = (v5100 * v5107);
                                            float v5111 = (v5102 * v5107);
                                            v5175 = v5111;
                                            v5176 = v5109;
                                            v5177 = v5110;
                                        }
                                        float v5178 = (v5175 * v4879);
                                        float v5179 = (v5177 * v4873);
                                        bool v5180 = (v4865 & v1695);
                                        v5181 = (v5180 ? 1u : 0u);
                                        v5182 = asfloat(v5176);
                                        float v5183 = -(v5178);
                                        v5184 = mad(v5182, v4873, v5183);
                                        float v5185 = (v5182 * v4877);
                                        float v5186 = -(v5179);
                                        v5187 = mad(v5175, v4877, v5186);
                                        float v5188 = (v5184 * v5184);
                                        float v5189 = -(v5185);
                                        v5190 = mad(v5177, v4879, v5189);
                                        float v5191 = asfloat(v4781);
                                        float v5192 = (v5191 + v5191);
                                        float v5193 = mad(v5187, v5187, v5188);
                                        float v5194 = (v4754 * v5192);
                                        float v5195 = (v4753 * v5192);
                                        float v5196 = mad(v5190, v5190, v5193);
                                        float v5197 = (v5194 * v5177);
                                        float v5198 = (v5195 * v5184);
                                        float v5199 = (v5195 * v5187);
                                        v5200 = rsqrt(v5196);
                                        float v5201 = (v5194 * v5182);
                                        float v5202 = (v5195 * v5190);
                                        float v5203 = (v5194 * v5175);
                                        uint v5204 = (v4621 + 76u);
                                        float v5205 = (v5198 * v5200);
                                        bool v5206 = (v5198 == 0.0f);
                                        float v5207 = (v5206 ? 0.0f : v5205);
                                        float v5208 = mad(v5198, v5200, v5197);
                                        float v5209 = (v5199 * v5200);
                                        bool v5210 = (v5199 == 0.0f);
                                        float v5211 = (v5210 ? 0.0f : v5209);
                                        float v5212 = mad(v5199, v5200, v5201);
                                        float v5213 = mad(v5202, v5200, v5203);
                                        float v5214 = -(v5207);
                                        float v5215 = mad(v5194, v5177, v5214);
                                        float v5216 = (v5208 + v4877);
                                        float v5217 = (v5208 * v5208);
                                        float v5218 = (v5202 * v5200);
                                        bool v5219 = (v5202 == 0.0f);
                                        float v5220 = (v5219 ? 0.0f : v5218);
                                        float v5221 = -(v5211);
                                        float v5222 = mad(v5194, v5182, v5221);
                                        float v5223 = (0.5f * v5215);
                                        float v5224 = (v5212 + v4879);
                                        float v5225 = mad(v5212, v5212, v5217);
                                        float v5226 = -(v5220);
                                        float v5227 = mad(v5194, v5175, v5226);
                                        float v5228 = (v5213 + v4873);
                                        float v5229 = mad(0.5f, v5222, v4879);
                                        float v5230 = (v5223 * v5223);
                                        float v5231 = mad(v5213, v5213, v5225);
                                        float v5232 = mad(0.5f, v5215, v4877);
                                        float v5233 = abs(v5224);
                                        float v5234 = abs(v5216);
                                        float v5235 = abs(v5228);
                                        bool v5236 = (v5235 >= v5233);
                                        bool v5237 = (v5235 >= v5234);
                                        bool v5238 = (v5236 & v5237);
                                        bool v5239 = (v5234 >= v5233);
                                        bool v5240 = (v5228 < 0.0f);
                                        bool v5241 = (v5216 < 0.0f);
                                        bool v5242 = (v5224 < 0.0f);
                                        float v5243 = (v5240 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5244 = (v5241 ? asfloat(0x40400000u) : 2.0f);
                                        float v5245 = (v5242 ? 1.0f : 0.0f);
                                        float v5246 = (v5239 ? v5244 : v5245);
                                        float v5247 = (v5238 ? v5243 : v5246);
                                        float v5248 = (v5239 ? v5216 : v5224);
                                        float v5249 = (v5238 ? v5228 : v5248);
                                        float v5250 = (v5249 * 2.0f);
                                        float v5251 = -(v5216);
                                        float v5252 = -(v5228);
                                        float v5253 = (v5241 ? v5252 : v5228);
                                        float v5254 = (v5239 ? v5253 : v5251);
                                        float v5255 = (v5238 ? v5251 : v5254);
                                        float v5256 = -(v5224);
                                        float v5257 = (v5240 ? v5256 : v5224);
                                        float v5258 = (v5242 ? v5228 : v5252);
                                        float v5259 = (v5239 ? v5224 : v5258);
                                        float v5260 = (v5238 ? v5257 : v5259);
                                        float v5261 = (0.5f * v5222);
                                        float v5262 = mad(0.5f, v5227, v4873);
                                        uint v5263 = (uint)(v5247);
                                        float v5264 = sqrt(v5231);
                                        float v5265 = (0.5f * v5227);
                                        float v5266 = mad(v5261, v5261, v5230);
                                        float v5267 = abs(v5229);
                                        float v5268 = abs(v5232);
                                        float v5269 = abs(v5262);
                                        bool v5270 = (v5269 >= v5267);
                                        bool v5271 = (v5269 >= v5268);
                                        bool v5272 = (v5270 & v5271);
                                        bool v5273 = (v5268 >= v5267);
                                        float v5274 = (v5273 ? v5232 : v5229);
                                        float v5275 = (v5272 ? v5262 : v5274);
                                        float v5276 = (v5275 * 2.0f);
                                        uint v5277 = (v5263 >> (v5181 & 31u));
                                        float v5278 = abs(v5250);
                                        float v5279 = rcp(v5278);
                                        bool v5280 = (v5262 < 0.0f);
                                        bool v5281 = (v5232 < 0.0f);
                                        bool v5282 = (v5229 < 0.0f);
                                        float v5283 = (v5280 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5284 = (v5281 ? asfloat(0x40400000u) : 2.0f);
                                        float v5285 = (v5282 ? 1.0f : 0.0f);
                                        float v5286 = (v5273 ? v5284 : v5285);
                                        float v5287 = (v5272 ? v5283 : v5286);
                                        float v5288 = mad(v5265, v5265, v5266);
                                        float v5289 = -(v5229);
                                        float v5290 = -(v5262);
                                        float v5291 = (v5280 ? v5289 : v5229);
                                        float v5292 = (v5282 ? v5262 : v5290);
                                        float v5293 = (v5273 ? v5229 : v5292);
                                        float v5294 = (v5272 ? v5291 : v5293);
                                        float v5295 = -(v5232);
                                        float v5296 = (v5281 ? v5290 : v5262);
                                        float v5297 = (v5273 ? v5296 : v5295);
                                        float v5298 = (v5272 ? v5295 : v5297);
                                        float v5299 = abs(v5276);
                                        float v5300 = rcp(v5299);
                                        float v5301 = (float)(v5277);
                                        float v5302 = mad(v5264, v4771, v4875);
                                        float v5303 = -(v5201);
                                        float v5304 = mad(v5199, v5200, v5303);
                                        uint v5305 = (uint)(v5287);
                                        float v5306 = mad(v5279, v5260, 0.5f);
                                        float v5307 = mad(v5279, v5255, 0.5f);
                                        float v5308 = -(v5197);
                                        float v5309 = mad(v5198, v5200, v5308);
                                        float v5310 = sqrt(v5288);
                                        float v5311 = mad(v5300, v5294, 0.5f);
                                        uint v5312 = (v4863 & 134217727u);
                                        Texture2DArray<float4> _ht_5314 = ResourceDescriptorHeap[v5312];
                                        float4 v5317 = float4(_ht_5314.SampleCmpLevelZero(s1, float3(v5306, v5307, v5301), v5302), 0.0f, 0.0f, 0.0f);
                                        float v5318 = v5317.x;
                                        float v5319 = mad(v5300, v5298, 0.5f);
                                        float v5320 = (asfloat(0x3E800000u) * v5309);
                                        float v5321 = -(v5203);
                                        float v5322 = mad(v5202, v5200, v5321);
                                        uint v5323 = (v5305 >> (v5181 & 31u));
                                        float v5324 = mad(asfloat(0x3E800000u), v5309, v4877);
                                        float v5325 = mad(v5310, v4771, v4875);
                                        float v5326 = (asfloat(0x3E800000u) * v5304);
                                        float v5327 = (v5320 * v5320);
                                        float v5328 = (asfloat(0x3E800000u) * v5322);
                                        float v5329 = mad(asfloat(0x3E800000u), v5304, v4879);
                                        float v5330 = mad(asfloat(0x3E800000u), v5322, v4873);
                                        float v5331 = -(v5198);
                                        float v5332 = mad(v5331, v5200, v5308);
                                        float v5333 = mad(v5326, v5326, v5327);
                                        float v5334 = (float)(v5323);
                                        float v5335 = -(v5199);
                                        float v5336 = mad(v5335, v5200, v5303);
                                        float v5337 = abs(v5329);
                                        float v5338 = abs(v5324);
                                        float v5339 = abs(v5330);
                                        bool v5340 = (v5339 >= v5337);
                                        bool v5341 = (v5339 >= v5338);
                                        bool v5342 = (v5340 & v5341);
                                        bool v5343 = (v5338 >= v5337);
                                        float v5344 = (v5343 ? v5324 : v5329);
                                        float v5345 = (v5342 ? v5330 : v5344);
                                        float v5346 = (v5345 * 2.0f);
                                        float v5347 = (v5332 * v5332);
                                        float v5348 = mad(v5328, v5328, v5333);
                                        float4 v5349 = float4(_ht_5314.SampleCmpLevelZero(s1, float3(v5311, v5319, v5334), v5325), 0.0f, 0.0f, 0.0f);
                                        float v5350 = v5349.x;
                                        float v5351 = -(v5202);
                                        float v5352 = mad(v5351, v5200, v5321);
                                        float v5353 = abs(v5346);
                                        float v5354 = rcp(v5353);
                                        float v5355 = mad(v5336, v5336, v5347);
                                        bool v5356 = (v5330 < 0.0f);
                                        bool v5357 = (v5329 < 0.0f);
                                        float v5358 = -(v5329);
                                        float v5359 = -(v5330);
                                        float v5360 = (v5356 ? v5358 : v5329);
                                        float v5361 = (v5357 ? v5330 : v5359);
                                        float v5362 = (v5343 ? v5329 : v5361);
                                        float v5363 = (v5342 ? v5360 : v5362);
                                        float v5364 = (v5336 + v4879);
                                        float v5365 = (v5332 + v4877);
                                        float v5366 = sqrt(v5348);
                                        float v5367 = mad(v5352, v5352, v5355);
                                        float v5368 = (v5352 + v4873);
                                        bool v5369 = (v5324 < 0.0f);
                                        float v5370 = (v5356 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5371 = (v5369 ? asfloat(0x40400000u) : 2.0f);
                                        float v5372 = (v5357 ? 1.0f : 0.0f);
                                        float v5373 = (v5343 ? v5371 : v5372);
                                        float v5374 = (v5342 ? v5370 : v5373);
                                        float v5375 = (asfloat(0x3E800000u) * v5227);
                                        float v5376 = mad(v5354, v5363, 0.5f);
                                        float v5377 = sqrt(v5367);
                                        float v5378 = abs(v5364);
                                        float v5379 = abs(v5365);
                                        float v5380 = abs(v5368);
                                        bool v5381 = (v5380 >= v5378);
                                        bool v5382 = (v5380 >= v5379);
                                        bool v5383 = (v5381 & v5382);
                                        bool v5384 = (v5379 >= v5378);
                                        float v5385 = (v5384 ? v5365 : v5364);
                                        float v5386 = (v5383 ? v5368 : v5385);
                                        float v5387 = (v5386 * 2.0f);
                                        bool v5388 = (v5368 < 0.0f);
                                        bool v5389 = (v5365 < 0.0f);
                                        bool v5390 = (v5364 < 0.0f);
                                        float v5391 = (v5388 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5392 = (v5389 ? asfloat(0x40400000u) : 2.0f);
                                        float v5393 = (v5390 ? 1.0f : 0.0f);
                                        float v5394 = (v5384 ? v5392 : v5393);
                                        float v5395 = (v5383 ? v5391 : v5394);
                                        float v5396 = -(v5364);
                                        float v5397 = -(v5368);
                                        float v5398 = (v5388 ? v5396 : v5364);
                                        float v5399 = (v5390 ? v5368 : v5397);
                                        float v5400 = (v5384 ? v5364 : v5399);
                                        float v5401 = (v5383 ? v5398 : v5400);
                                        float v5402 = mad(v5366, v4771, v4875);
                                        float v5403 = -(v5324);
                                        float v5404 = (v5369 ? v5359 : v5330);
                                        float v5405 = (v5343 ? v5404 : v5403);
                                        float v5406 = (v5342 ? v5403 : v5405);
                                        float v5407 = (0.5f * v5304);
                                        float v5408 = (0.5f * v5322);
                                        float v5409 = abs(v5387);
                                        float v5410 = rcp(v5409);
                                        float v5411 = -(v5365);
                                        float v5412 = (v5389 ? v5397 : v5368);
                                        float v5413 = (v5384 ? v5412 : v5411);
                                        float v5414 = (v5383 ? v5411 : v5413);
                                        float v5415 = mad(v5354, v5406, 0.5f);
                                        float v5416 = (0.5f * v5309);
                                        uint v5417 = (uint)(v5395);
                                        float v5418 = mad(0.5f, v5304, v4879);
                                        float v5419 = mad(0.5f, v5309, v4877);
                                        float v5420 = (v5416 * v5416);
                                        float v5421 = mad(0.5f, v5322, v4873);
                                        float v5422 = mad(v5410, v5401, 0.5f);
                                        float v5423 = (asfloat(0x3E800000u) * v5222);
                                        uint v5424 = (v5417 >> (v5181 & 31u));
                                        float v5425 = mad(v5407, v5407, v5420);
                                        float v5426 = (asfloat(0x3E800000u) * v5215);
                                        float v5427 = abs(v5418);
                                        float v5428 = abs(v5419);
                                        float v5429 = abs(v5421);
                                        bool v5430 = (v5429 >= v5427);
                                        bool v5431 = (v5429 >= v5428);
                                        bool v5432 = (v5430 & v5431);
                                        bool v5433 = (v5428 >= v5427);
                                        bool v5434 = (v5421 < 0.0f);
                                        bool v5435 = (v5419 < 0.0f);
                                        bool v5436 = (v5418 < 0.0f);
                                        float v5437 = (v5434 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5438 = (v5435 ? asfloat(0x40400000u) : 2.0f);
                                        float v5439 = (v5436 ? 1.0f : 0.0f);
                                        float v5440 = (v5433 ? v5438 : v5439);
                                        float v5441 = (v5432 ? v5437 : v5440);
                                        float v5442 = mad(v5410, v5414, 0.5f);
                                        float v5443 = (v5433 ? v5419 : v5418);
                                        float v5444 = (v5432 ? v5421 : v5443);
                                        float v5445 = (v5444 * 2.0f);
                                        float v5446 = mad(v5408, v5408, v5425);
                                        float v5447 = (v5426 * v5426);
                                        float v5448 = mad(asfloat(0x3E800000u), v5215, v4877);
                                        float v5449 = mad(asfloat(0x3E800000u), v5227, v4873);
                                        float v5450 = sqrt(v5446);
                                        float v5451 = mad(asfloat(0x3E800000u), v5222, v4879);
                                        float v5452 = mad(v5423, v5423, v5447);
                                        uint v5453 = (uint)(v5441);
                                        float v5454 = -(v5418);
                                        float v5455 = -(v5421);
                                        float v5456 = (v5434 ? v5454 : v5418);
                                        float v5457 = (v5436 ? v5421 : v5455);
                                        float v5458 = (v5433 ? v5418 : v5457);
                                        float v5459 = (v5432 ? v5456 : v5458);
                                        float v5460 = abs(v5445);
                                        float v5461 = rcp(v5460);
                                        float v5462 = -(v5419);
                                        float v5463 = (v5435 ? v5455 : v5421);
                                        float v5464 = (v5433 ? v5463 : v5462);
                                        float v5465 = (v5432 ? v5462 : v5464);
                                        float v5466 = abs(v5451);
                                        float v5467 = abs(v5448);
                                        float v5468 = abs(v5449);
                                        bool v5469 = (v5468 >= v5466);
                                        bool v5470 = (v5468 >= v5467);
                                        bool v5471 = (v5469 & v5470);
                                        bool v5472 = (v5467 >= v5466);
                                        bool v5473 = (v5449 < 0.0f);
                                        bool v5474 = (v5448 < 0.0f);
                                        bool v5475 = (v5451 < 0.0f);
                                        float v5476 = (v5473 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5477 = (v5474 ? asfloat(0x40400000u) : 2.0f);
                                        float v5478 = (v5475 ? 1.0f : 0.0f);
                                        float v5479 = (v5472 ? v5477 : v5478);
                                        float v5480 = (v5471 ? v5476 : v5479);
                                        float v5481 = mad(v5375, v5375, v5452);
                                        uint v5482 = (v5453 >> (v5181 & 31u));
                                        float v5483 = mad(v5450, v4771, v4875);
                                        float v5484 = (v5472 ? v5448 : v5451);
                                        float v5485 = (v5471 ? v5449 : v5484);
                                        float v5486 = (v5485 * 2.0f);
                                        uint v5487 = (uint)(v5374);
                                        float v5488 = mad(v5377, v4771, v4875);
                                        float v5489 = (float)(v5424);
                                        float v5490 = sqrt(v5481);
                                        uint v5491 = (uint)(v5480);
                                        uint v5492 = (v5487 >> (v5181 & 31u));
                                        float v5493 = mad(v5461, v5459, 0.5f);
                                        float4 v5494 = float4(_ht_5314.SampleCmpLevelZero(s1, float3(v5422, v5442, v5489), v5488), 0.0f, 0.0f, 0.0f);
                                        float v5495 = v5494.x;
                                        float v5496 = abs(v5486);
                                        float v5497 = rcp(v5496);
                                        float v5498 = -(v5451);
                                        float v5499 = -(v5449);
                                        float v5500 = (v5473 ? v5498 : v5451);
                                        float v5501 = (v5475 ? v5449 : v5499);
                                        float v5502 = (v5472 ? v5451 : v5501);
                                        float v5503 = (v5471 ? v5500 : v5502);
                                        float v5504 = -(v5448);
                                        float v5505 = (v5474 ? v5499 : v5449);
                                        float v5506 = (v5472 ? v5505 : v5504);
                                        float v5507 = (v5471 ? v5504 : v5506);
                                        uint v5508 = (v5491 >> (v5181 & 31u));
                                        float v5509 = mad(v5461, v5465, 0.5f);
                                        float v5510 = (float)(v5482);
                                        float v5511 = (float)(v5492);
                                        float v5512 = (float)(v5508);
                                        float4 v5513 = float4(_ht_5314.SampleCmpLevelZero(s1, float3(v5493, v5509, v5510), v5483), 0.0f, 0.0f, 0.0f);
                                        float v5514 = v5513.x;
                                        float v5515 = mad(v5490, v4771, v4875);
                                        float v5516 = mad(v5497, v5503, 0.5f);
                                        float v5517 = mad(v5497, v5507, 0.5f);
                                        float4 v5518 = float4(_ht_5314.SampleCmpLevelZero(s1, float3(v5516, v5517, v5512), v5515), 0.0f, 0.0f, 0.0f);
                                        float v5519 = v5518.x;
                                        float4 v5520 = float4(_ht_5314.SampleCmpLevelZero(s1, float3(v5376, v5415, v5511), v5402), 0.0f, 0.0f, 0.0f);
                                        float v5521 = v5520.x;
                                        uint v5522 = (v27 >> (28u & 31u));
                                        uint v5523 = (v5522 & 12u);
                                        uint v5524 = (2147483584u - v5523);
                                        uint v5525 = min(v5204, v5524);
                                        uint v5526 = (v5525 + v5523);
                                        float4 v5527 = float4(t0.Load<float>(v5526), 0.0f, 0.0f, 0.0f);
                                        v5528 = v5527.x;
                                        uint v5529 = (v4621 + 80u);
                                        uint v5530 = min(v5529, v5524);
                                        uint v5531 = (v5530 + v5523);
                                        float4 v5532 = float4(t0.Load<float>(v5531), 0.0f, 0.0f, 0.0f);
                                        v5533 = v5532.x;
                                        v5534 = max(v5528, v5533);
                                        bool v5535 = (v5191 > v5534);
                                        bool v5536 = (0.0f >= v5534);
                                        float v5537 = (v5350 + v5318);
                                        float v5538 = (v5514 + v5495);
                                        v5539 = (v5538 + v5519);
                                        v5540 = (v5537 + v5521);
                                        v5541 = (asfloat(0x3EAAAAABu) * v5540);
                                        bool v5542 = (v5535 | v4751);
                                        bool v5543 = (v5536 | v5542);
                                        if (v5543)
                                        {
                                            float v6967 = (asfloat(0x3EAAAAABu) * v5539);
                                            v7441 = v5541;
                                            v7442 = 0u;
                                            v7443 = v5176;
                                            v7444 = v6967;
                                            _go_7440 = true;
                                        }
                                        else
                                        {
                                            uint v5545 = asuint(v4688);
                                            uint v5546 = (v5545 >> (16u & 31u));
                                            float v5547 = f16tof32(v5546);
                                            float v5548 = (v5547 * v5547);
                                            uint v5549 = Ubfe(1u, 4u, v4746);
                                            float v5550 = f16tof32(v5545);
                                            float v5551 = mad(v5550, v5550, v5548);
                                            bool v5552 = (v5549 == 0u);
                                            float v5553 = f16tof32(v5075);
                                            float v5554 = mad(v5553, v5553, v5551);
                                            float v5555 = max(v5554, asfloat(0x00800000u));
                                            float v5556 = rsqrt(v5555);
                                            v5557 = (v5556 * v5550);
                                            v5558 = (v5556 * v5547);
                                            v5559 = (v5556 * v5553);
                                            float v5560 = asfloat(v1769);
                                            float v5561 = abs(v5560);
                                            float v5562 = mad(v5561, v4758, v4858);
                                            float v5563 = min(asfloat(0x3CA3D70Au), v5562);
                                            v5564 = (v5563 * v4697);
                                            if (v5552)
                                            {
                                                v6309 = (v5076 == 2u);
                                                bool v6310 = (v6309 != true);
                                                if (v6310)
                                                {
                                                    v6370 = 0.0f;
                                                    v6371 = 0.0f;
                                                    v6372 = 0.0f;
                                                }
                                                else
                                                {
                                                    uint v6312 = (v4621 + 48u);
                                                    uint v6313 = (v4621 + 16u);
                                                    uint v6314 = (v27 >> (28u & 31u));
                                                    uint v6315 = (v6314 & 12u);
                                                    uint v6316 = (2147483584u - v6315);
                                                    uint v6317 = min(v6313, v6316);
                                                    uint v6318 = (v6317 + v6315);
                                                    float4 v6319 = float4(t0.Load<float2>(v6318), 0.0f, 0.0f);
                                                    float v6320 = v6319.x;
                                                    float v6321 = v6319.y;
                                                    uint v6322 = (v4621 + 24u);
                                                    uint v6323 = min(v6322, v6316);
                                                    uint v6324 = (v6323 + v6315);
                                                    float4 v6325 = float4(t0.Load<float2>(v6324), 0.0f, 0.0f);
                                                    float v6326 = v6325.x;
                                                    float v6327 = v6325.y;
                                                    uint v6328 = (v4621 + 32u);
                                                    uint v6329 = min(v6328, v6316);
                                                    uint v6330 = (v6329 + v6315);
                                                    float4 v6331 = float4(t0.Load<float2>(v6330), 0.0f, 0.0f);
                                                    float v6332 = v6331.x;
                                                    float v6333 = v6331.y;
                                                    uint v6334 = (v4621 + 40u);
                                                    uint v6335 = min(v6334, v6316);
                                                    uint v6336 = (v6335 + v6315);
                                                    float4 v6337 = float4(t0.Load<float2>(v6336), 0.0f, 0.0f);
                                                    float v6338 = v6337.x;
                                                    float v6339 = v6337.y;
                                                    uint v6340 = min(v6312, v6316);
                                                    uint v6341 = (v6340 + v6315);
                                                    float4 v6342 = float4(t0.Load<float>(v6341), 0.0f, 0.0f, 0.0f);
                                                    float v6343 = v6342.x;
                                                    float v6344 = (v6332 * v5558);
                                                    float v6345 = (v6321 * v5558);
                                                    float v6346 = (v6339 * v5558);
                                                    float v6347 = mad(v6327, v5557, v6344);
                                                    float v6348 = mad(v6320, v5557, v6345);
                                                    float v6349 = mad(v6338, v5557, v6346);
                                                    float v6350 = mad(v6333, v5559, v6347);
                                                    float v6351 = mad(v6326, v5559, v6348);
                                                    float v6352 = mad(v6343, v5559, v6349);
                                                    float v6353 = (v6350 * v5177);
                                                    float v6354 = mad(v6351, v5182, v6353);
                                                    float v6355 = mad(v6352, v5175, v6354);
                                                    float v6356 = -(v6355);
                                                    float v6357 = mad(v6356, v5177, v6350);
                                                    float v6358 = mad(v6356, v5182, v6351);
                                                    float v6359 = mad(v6356, v5175, v6352);
                                                    float v6360 = (v6357 * v6357);
                                                    float v6361 = mad(v6358, v6358, v6360);
                                                    float v6362 = mad(v6359, v6359, v6361);
                                                    float v6363 = max(v6362, asfloat(0x00800000u));
                                                    float v6364 = rsqrt(v6363);
                                                    float v6365 = (v6357 * v6364);
                                                    float v6366 = (v6358 * v6364);
                                                    float v6367 = (v6359 * v6364);
                                                    v6370 = v6365;
                                                    v6371 = v6366;
                                                    v6372 = v6367;
                                                }
                                                uint v6373 = Ubfe(8u, 8u, v4746);
                                                uint v6374 = (v6373 << (7u & 31u));
                                                float v6375 = (float)(v6374);
                                                float v6376 = rcp(v6375);
                                                float v6377 = (v6375 * v4754);
                                                float v6378 = (v6375 * v4753);
                                                float v6379 = (v5528 * v6378);
                                                bool v6380 = (v5076 == 3u);
                                                float v6381 = (v5078 ? v5528 : v5533);
                                                float v6382 = (v6381 * v6377);
                                                float v6383 = (v5200 * v5187);
                                                bool v6384 = (v5187 == 0.0f);
                                                float v6385 = (v6384 ? 0.0f : v6383);
                                                float v6386 = (v6380 ? asfloat(0x3F7759DFu) : 1.0f);
                                                float v6387 = (asfloat(0x3D100000u) * v6386);
                                                float v6388 = (v6379 * v6376);
                                                bool v6389 = (v6379 == 0.0f);
                                                float v6390 = (v6389 ? 0.0f : v6388);
                                                float v6391 = (v5200 * v5184);
                                                bool v6392 = (v5184 == 0.0f);
                                                float v6393 = (v6392 ? 0.0f : v6391);
                                                float v6394 = (v5200 * v5190);
                                                bool v6395 = (v5190 == 0.0f);
                                                float v6396 = (v6395 ? 0.0f : v6394);
                                                float v6397 = (v6382 * v6376);
                                                bool v6398 = (v6382 == 0.0f);
                                                float v6399 = (v6398 ? 0.0f : v6397);
                                                bool v6400 = (v6309 & v1695);
                                                float v6401 = (v6400 ? v6371 : v6385);
                                                float v6402 = (v6387 * v6390);
                                                float v6403 = (v6400 ? v6370 : v6393);
                                                float v6404 = (v6400 ? v6372 : v6396);
                                                float v6405 = (v6387 * v6399);
                                                float v6406 = mad(v6402, v5182, v4879);
                                                float v6407 = mad(v6402, v5177, v4877);
                                                float v6408 = mad(v6402, v5175, v4873);
                                                float v6409 = (v6380 ? asfloat(0xBF7759DFu) : -1.0f);
                                                float v6410 = (asfloat(0x3DC80000u) * v6409);
                                                float v6411 = mad(v6401, v6405, v6406);
                                                float v6412 = mad(v6403, v6405, v6407);
                                                float v6413 = mad(v6404, v6405, v6408);
                                                float v6414 = (v6381 * v6378);
                                                float v6415 = (v5528 * v6377);
                                                float v6416 = (asfloat(0x3E440000u) * v6386);
                                                float v6417 = abs(v6411);
                                                float v6418 = abs(v6412);
                                                float v6419 = abs(v6413);
                                                bool v6420 = (v6419 >= v6417);
                                                bool v6421 = (v6419 >= v6418);
                                                bool v6422 = (v6420 & v6421);
                                                bool v6423 = (v6418 >= v6417);
                                                float v6424 = (v6423 ? v6412 : v6411);
                                                float v6425 = (v6422 ? v6413 : v6424);
                                                float v6426 = (v6425 * 2.0f);
                                                bool v6427 = (v6413 < 0.0f);
                                                bool v6428 = (v6412 < 0.0f);
                                                bool v6429 = (v6411 < 0.0f);
                                                float v6430 = (v6427 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6431 = (v6428 ? asfloat(0x40400000u) : 2.0f);
                                                float v6432 = (v6429 ? 1.0f : 0.0f);
                                                float v6433 = (v6423 ? v6431 : v6432);
                                                float v6434 = (v6422 ? v6430 : v6433);
                                                float v6435 = -(v6411);
                                                float v6436 = -(v6413);
                                                float v6437 = (v6427 ? v6435 : v6411);
                                                float v6438 = (v6429 ? v6413 : v6436);
                                                float v6439 = (v6423 ? v6411 : v6438);
                                                float v6440 = (v6422 ? v6437 : v6439);
                                                float v6441 = -(v6412);
                                                float v6442 = (v6428 ? v6436 : v6413);
                                                float v6443 = (v6423 ? v6442 : v6441);
                                                float v6444 = (v6422 ? v6441 : v6443);
                                                float v6445 = (v6410 * v6390);
                                                float v6446 = abs(v6426);
                                                float v6447 = rcp(v6446);
                                                uint v6448 = (uint)(v6434);
                                                float v6449 = (v6415 * v6376);
                                                bool v6450 = (v6415 == 0.0f);
                                                float v6451 = (v6450 ? 0.0f : v6449);
                                                uint v6452 = (v6448 >> (v5181 & 31u));
                                                float v6453 = (v6414 * v6376);
                                                bool v6454 = (v6414 == 0.0f);
                                                float v6455 = (v6454 ? 0.0f : v6453);
                                                float v6456 = (v4753 - v4754);
                                                float v6457 = mad(v6447, v6440, 0.5f);
                                                float v6458 = mad(v6447, v6444, 0.5f);
                                                float v6459 = (float)(v6452);
                                                float v6460 = (v6410 * v6399);
                                                float v6461 = mad(v6445, v5182, v4879);
                                                float v6462 = mad(v6445, v5177, v4877);
                                                float v6463 = mad(v6445, v5175, v4873);
                                                uint v6464 = (v4863 & 134217727u);
                                                Texture2DArray<float4> _ht_6466 = ResourceDescriptorHeap[v6464];
                                                float4 v6469 = _ht_6466.SampleLevel(s2, float3(v6457, v6458, v6459), 0.0f);
                                                float v6470 = v6469.x;
                                                float v6471 = (v6416 * v6455);
                                                float v6472 = mad(v6401, v6460, v6461);
                                                float v6473 = mad(v6403, v6460, v6462);
                                                float v6474 = mad(v6404, v6460, v6463);
                                                float v6475 = -(v6451);
                                                float v6476 = (v6416 * v6475);
                                                float v6477 = (v4753 + v4754);
                                                float v6478 = (asfloat(0x3EF20000u) * v6456);
                                                float v6479 = abs(v6472);
                                                float v6480 = abs(v6473);
                                                float v6481 = abs(v6474);
                                                bool v6482 = (v6481 >= v6479);
                                                bool v6483 = (v6481 >= v6480);
                                                bool v6484 = (v6482 & v6483);
                                                bool v6485 = (v6480 >= v6479);
                                                float v6486 = (v6485 ? v6473 : v6472);
                                                float v6487 = (v6484 ? v6474 : v6486);
                                                float v6488 = (v6487 * 2.0f);
                                                float v6489 = mad(v6476, v5182, v4879);
                                                float v6490 = mad(v6476, v5177, v4877);
                                                float v6491 = mad(v6476, v5175, v4873);
                                                bool v6492 = (v6474 < 0.0f);
                                                bool v6493 = (v6473 < 0.0f);
                                                bool v6494 = (v6472 < 0.0f);
                                                float v6495 = (v6492 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6496 = (v6493 ? asfloat(0x40400000u) : 2.0f);
                                                float v6497 = (v6494 ? 1.0f : 0.0f);
                                                float v6498 = (v6485 ? v6496 : v6497);
                                                float v6499 = (v6484 ? v6495 : v6498);
                                                float v6500 = abs(v6488);
                                                float v6501 = rcp(v6500);
                                                float v6502 = mad(v6401, v6471, v6489);
                                                float v6503 = mad(v6403, v6471, v6490);
                                                float v6504 = mad(v6404, v6471, v6491);
                                                uint v6505 = (uint)(v6499);
                                                float v6506 = -(v6472);
                                                float v6507 = -(v6474);
                                                float v6508 = (v6492 ? v6506 : v6472);
                                                float v6509 = (v6494 ? v6474 : v6507);
                                                float v6510 = (v6485 ? v6472 : v6509);
                                                float v6511 = (v6484 ? v6508 : v6510);
                                                float v6512 = -(v6473);
                                                float v6513 = (v6493 ? v6507 : v6474);
                                                float v6514 = (v6485 ? v6513 : v6512);
                                                float v6515 = (v6484 ? v6512 : v6514);
                                                float v6516 = (asfloat(0x3EA20000u) * v6409);
                                                float v6517 = abs(v6502);
                                                float v6518 = abs(v6503);
                                                float v6519 = abs(v6504);
                                                bool v6520 = (v6519 >= v6517);
                                                bool v6521 = (v6519 >= v6518);
                                                bool v6522 = (v6520 & v6521);
                                                bool v6523 = (v6518 >= v6517);
                                                bool v6524 = (v6504 < 0.0f);
                                                bool v6525 = (v6503 < 0.0f);
                                                bool v6526 = (v6502 < 0.0f);
                                                float v6527 = (v6524 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6528 = (v6525 ? asfloat(0x40400000u) : 2.0f);
                                                float v6529 = (v6526 ? 1.0f : 0.0f);
                                                float v6530 = (v6523 ? v6528 : v6529);
                                                float v6531 = (v6522 ? v6527 : v6530);
                                                float v6532 = (v6523 ? v6503 : v6502);
                                                float v6533 = (v6522 ? v6504 : v6532);
                                                float v6534 = (v6533 * 2.0f);
                                                float v6535 = mad(v6501, v6511, 0.5f);
                                                float v6536 = mad(v6501, v6515, 0.5f);
                                                float v6537 = (v6516 * v6475);
                                                uint v6538 = (uint)(v6531);
                                                float v6539 = (v6516 * v6455);
                                                float v6540 = abs(v6534);
                                                float v6541 = rcp(v6540);
                                                float v6542 = mad(v6537, v5182, v4879);
                                                float v6543 = mad(v6537, v5177, v4877);
                                                float v6544 = mad(v6537, v5175, v4873);
                                                uint v6545 = (v6505 >> (v5181 & 31u));
                                                uint v6546 = (v6538 >> (v5181 & 31u));
                                                float v6547 = -(v6502);
                                                float v6548 = -(v6504);
                                                float v6549 = (v6524 ? v6547 : v6502);
                                                float v6550 = (v6526 ? v6504 : v6548);
                                                float v6551 = (v6523 ? v6502 : v6550);
                                                float v6552 = (v6522 ? v6549 : v6551);
                                                float v6553 = -(v6503);
                                                float v6554 = (v6525 ? v6548 : v6504);
                                                float v6555 = (v6523 ? v6554 : v6553);
                                                float v6556 = (v6522 ? v6553 : v6555);
                                                float v6557 = mad(v6401, v6539, v6542);
                                                float v6558 = mad(v6403, v6539, v6543);
                                                float v6559 = mad(v6404, v6539, v6544);
                                                bool v6560 = (v6380 & v1695);
                                                float v6561 = mad(v6541, v6552, 0.5f);
                                                float v6562 = (asfloat(0x3EF20000u) * v6477);
                                                float v6563 = mad(v6541, v6556, 0.5f);
                                                float v6564 = (float)(v6545);
                                                float v6565 = (v6560 ? asfloat(0x3F55FF2Bu) : asfloat(0x3F34FDF4u));
                                                float v6566 = (v6478 * v6565);
                                                float v6567 = (float)(v6546);
                                                float v6568 = (v6562 * v6565);
                                                float v6569 = abs(v6557);
                                                float v6570 = abs(v6558);
                                                float v6571 = abs(v6559);
                                                bool v6572 = (v6571 >= v6569);
                                                bool v6573 = (v6571 >= v6570);
                                                bool v6574 = (v6572 & v6573);
                                                bool v6575 = (v6570 >= v6569);
                                                bool v6576 = (v6559 < 0.0f);
                                                bool v6577 = (v6558 < 0.0f);
                                                bool v6578 = (v6557 < 0.0f);
                                                float v6579 = (v6576 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6580 = (v6577 ? asfloat(0x40400000u) : 2.0f);
                                                float v6581 = (v6578 ? 1.0f : 0.0f);
                                                float v6582 = (v6575 ? v6580 : v6581);
                                                float v6583 = (v6574 ? v6579 : v6582);
                                                float4 v6584 = _ht_6466.SampleLevel(s2, float3(v6535, v6536, v6564), 0.0f);
                                                float v6585 = v6584.x;
                                                float v6586 = (v5528 * v6566);
                                                float4 v6587 = _ht_6466.SampleLevel(s2, float3(v6561, v6563, v6567), 0.0f);
                                                float v6588 = v6587.x;
                                                float v6589 = (v6381 * v6568);
                                                float v6590 = (asfloat(0x3F290000u) * v6456);
                                                float v6591 = (v6586 * v6375);
                                                uint v6592 = (uint)(v6583);
                                                float v6593 = (v6589 * v6375);
                                                float v6594 = (asfloat(0x3F290000u) * v6477);
                                                float v6595 = (v6591 * v6376);
                                                bool v6596 = (v6591 == 0.0f);
                                                float v6597 = (v6596 ? 0.0f : v6595);
                                                uint v6598 = (v6592 >> (v5181 & 31u));
                                                float v6599 = (v6560 ? asfloat(0xBF55FF2Bu) : asfloat(0xBF34FDF4u));
                                                float v6600 = (v6590 * v6599);
                                                float v6601 = (v6575 ? v6558 : v6557);
                                                float v6602 = (v6574 ? v6559 : v6601);
                                                float v6603 = (v6602 * 2.0f);
                                                float v6604 = (v6594 * v6599);
                                                float v6605 = (v6593 * v6376);
                                                bool v6606 = (v6593 == 0.0f);
                                                float v6607 = (v6606 ? 0.0f : v6605);
                                                float v6608 = mad(v6597, v5182, v4879);
                                                float v6609 = mad(v6597, v5177, v4877);
                                                float v6610 = mad(v6597, v5175, v4873);
                                                float v6611 = (v5528 * v6600);
                                                float v6612 = (v6381 * v6604);
                                                float v6613 = abs(v6603);
                                                float v6614 = rcp(v6613);
                                                float v6615 = mad(v6401, v6607, v6608);
                                                float v6616 = mad(v6403, v6607, v6609);
                                                float v6617 = mad(v6404, v6607, v6610);
                                                float v6618 = (v6611 * v6375);
                                                float v6619 = -(v6557);
                                                float v6620 = -(v6559);
                                                float v6621 = (v6576 ? v6619 : v6557);
                                                float v6622 = (v6578 ? v6559 : v6620);
                                                float v6623 = (v6575 ? v6557 : v6622);
                                                float v6624 = (v6574 ? v6621 : v6623);
                                                float v6625 = -(v6558);
                                                float v6626 = (v6577 ? v6620 : v6559);
                                                float v6627 = (v6575 ? v6626 : v6625);
                                                float v6628 = (v6574 ? v6625 : v6627);
                                                float v6629 = (v6612 * v6375);
                                                float v6630 = abs(v6615);
                                                float v6631 = abs(v6616);
                                                float v6632 = abs(v6617);
                                                bool v6633 = (v6632 >= v6630);
                                                bool v6634 = (v6632 >= v6631);
                                                bool v6635 = (v6633 & v6634);
                                                bool v6636 = (v6631 >= v6630);
                                                bool v6637 = (v6617 < 0.0f);
                                                bool v6638 = (v6616 < 0.0f);
                                                bool v6639 = (v6615 < 0.0f);
                                                float v6640 = (v6637 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6641 = (v6638 ? asfloat(0x40400000u) : 2.0f);
                                                float v6642 = (v6639 ? 1.0f : 0.0f);
                                                float v6643 = (v6636 ? v6641 : v6642);
                                                float v6644 = (v6635 ? v6640 : v6643);
                                                float v6645 = (v6636 ? v6616 : v6615);
                                                float v6646 = (v6635 ? v6617 : v6645);
                                                float v6647 = (v6646 * 2.0f);
                                                float v6648 = (v6618 * v6376);
                                                bool v6649 = (v6618 == 0.0f);
                                                float v6650 = (v6649 ? 0.0f : v6648);
                                                float v6651 = mad(v6614, v6624, 0.5f);
                                                float v6652 = mad(v6614, v6628, 0.5f);
                                                uint v6653 = (uint)(v6644);
                                                float v6654 = abs(v6647);
                                                float v6655 = rcp(v6654);
                                                float v6656 = (v6629 * v6376);
                                                bool v6657 = (v6629 == 0.0f);
                                                float v6658 = (v6657 ? 0.0f : v6656);
                                                float v6659 = mad(v6650, v5182, v4879);
                                                float v6660 = mad(v6650, v5177, v4877);
                                                float v6661 = mad(v6650, v5175, v4873);
                                                float v6662 = -(v6616);
                                                float v6663 = -(v6617);
                                                float v6664 = (v6638 ? v6663 : v6617);
                                                float v6665 = (v6636 ? v6664 : v6662);
                                                float v6666 = (v6635 ? v6662 : v6665);
                                                float v6667 = -(v6615);
                                                float v6668 = (v6637 ? v6667 : v6615);
                                                float v6669 = (v6639 ? v6617 : v6663);
                                                float v6670 = (v6636 ? v6615 : v6669);
                                                float v6671 = (v6635 ? v6668 : v6670);
                                                float v6672 = mad(v6401, v6658, v6659);
                                                float v6673 = mad(v6403, v6658, v6660);
                                                float v6674 = mad(v6404, v6658, v6661);
                                                float v6675 = (float)(v6598);
                                                uint v6676 = (v6653 >> (v5181 & 31u));
                                                float v6677 = (v6565 * v6451);
                                                float v6678 = mad(v6655, v6671, 0.5f);
                                                float v6679 = mad(v6655, v6666, 0.5f);
                                                float v6680 = abs(v6672);
                                                float v6681 = abs(v6673);
                                                float v6682 = abs(v6674);
                                                bool v6683 = (v6682 >= v6680);
                                                bool v6684 = (v6682 >= v6681);
                                                bool v6685 = (v6683 & v6684);
                                                bool v6686 = (v6681 >= v6680);
                                                bool v6687 = (v6674 < 0.0f);
                                                bool v6688 = (v6673 < 0.0f);
                                                bool v6689 = (v6672 < 0.0f);
                                                float v6690 = (v6687 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6691 = (v6688 ? asfloat(0x40400000u) : 2.0f);
                                                float v6692 = (v6689 ? 1.0f : 0.0f);
                                                float v6693 = (v6686 ? v6691 : v6692);
                                                float v6694 = (v6685 ? v6690 : v6693);
                                                float4 v6695 = _ht_6466.SampleLevel(s2, float3(v6651, v6652, v6675), 0.0f);
                                                float v6696 = v6695.x;
                                                float v6697 = (v6455 * v6565);
                                                float v6698 = (float)(v6676);
                                                float v6699 = (v6599 * v6451);
                                                uint v6700 = (uint)(v6694);
                                                float v6701 = -(v6677);
                                                float v6702 = mad(v6390, v6599, v6701);
                                                float v6703 = mad(v6399, v6599, v6697);
                                                float4 v6704 = _ht_6466.SampleLevel(s2, float3(v6678, v6679, v6698), 0.0f);
                                                float v6705 = v6704.x;
                                                float v6706 = (v6455 * v6599);
                                                uint v6707 = (v6700 >> (v5181 & 31u));
                                                float v6708 = (asfloat(0x3F610000u) * v6702);
                                                float v6709 = (asfloat(0x3F610000u) * v6703);
                                                float v6710 = -(v6699);
                                                float v6711 = mad(v6390, v6565, v6710);
                                                float v6712 = (v6686 ? v6673 : v6672);
                                                float v6713 = (v6685 ? v6674 : v6712);
                                                float v6714 = (v6713 * 2.0f);
                                                float v6715 = mad(v6399, v6565, v6706);
                                                float v6716 = mad(v6708, v5182, v4879);
                                                float v6717 = mad(v6708, v5177, v4877);
                                                float v6718 = mad(v6708, v5175, v4873);
                                                float v6719 = abs(v6714);
                                                float v6720 = rcp(v6719);
                                                float v6721 = (asfloat(0x3F908000u) * v6715);
                                                float v6722 = mad(v6401, v6709, v6716);
                                                float v6723 = mad(v6403, v6709, v6717);
                                                float v6724 = mad(v6404, v6709, v6718);
                                                float v6725 = (asfloat(0x3F908000u) * v6711);
                                                float v6726 = -(v6672);
                                                float v6727 = -(v6674);
                                                float v6728 = (v6687 ? v6726 : v6672);
                                                float v6729 = (v6689 ? v6674 : v6727);
                                                float v6730 = (v6686 ? v6672 : v6729);
                                                float v6731 = (v6685 ? v6728 : v6730);
                                                float v6732 = -(v6673);
                                                float v6733 = (v6688 ? v6727 : v6674);
                                                float v6734 = (v6686 ? v6733 : v6732);
                                                float v6735 = (v6685 ? v6732 : v6734);
                                                float v6736 = (v6376 * 2.0f);
                                                float v6737 = abs(v6722);
                                                float v6738 = abs(v6723);
                                                float v6739 = abs(v6724);
                                                bool v6740 = (v6739 >= v6737);
                                                bool v6741 = (v6739 >= v6738);
                                                bool v6742 = (v6740 & v6741);
                                                bool v6743 = (v6738 >= v6737);
                                                float v6744 = (v6743 ? v6723 : v6722);
                                                float v6745 = (v6742 ? v6724 : v6744);
                                                float v6746 = (v6745 * 2.0f);
                                                float v6747 = mad(v6725, v5182, v4879);
                                                float v6748 = mad(v6725, v5177, v4877);
                                                float v6749 = mad(v6725, v5175, v4873);
                                                bool v6750 = (v6724 < 0.0f);
                                                bool v6751 = (v6723 < 0.0f);
                                                bool v6752 = (v6722 < 0.0f);
                                                float v6753 = (v6750 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6754 = (v6751 ? asfloat(0x40400000u) : 2.0f);
                                                float v6755 = (v6752 ? 1.0f : 0.0f);
                                                float v6756 = (v6743 ? v6754 : v6755);
                                                float v6757 = (v6742 ? v6753 : v6756);
                                                float v6758 = abs(v6746);
                                                float v6759 = rcp(v6758);
                                                float v6760 = mad(v6401, v6721, v6747);
                                                float v6761 = mad(v6403, v6721, v6748);
                                                float v6762 = mad(v6404, v6721, v6749);
                                                uint v6763 = (uint)(v6757);
                                                float v6764 = mad(v6720, v6735, 0.5f);
                                                float v6765 = -(v6722);
                                                float v6766 = -(v6724);
                                                float v6767 = (v6750 ? v6765 : v6722);
                                                float v6768 = (v6752 ? v6724 : v6766);
                                                float v6769 = (v6743 ? v6722 : v6768);
                                                float v6770 = (v6742 ? v6767 : v6769);
                                                float v6771 = -(v6723);
                                                float v6772 = (v6751 ? v6766 : v6724);
                                                float v6773 = (v6743 ? v6772 : v6771);
                                                float v6774 = (v6742 ? v6771 : v6773);
                                                float v6775 = abs(v6760);
                                                float v6776 = abs(v6761);
                                                float v6777 = abs(v6762);
                                                bool v6778 = (v6777 >= v6775);
                                                bool v6779 = (v6777 >= v6776);
                                                bool v6780 = (v6778 & v6779);
                                                bool v6781 = (v6776 >= v6775);
                                                float v6782 = (v6781 ? v6761 : v6760);
                                                float v6783 = (v6780 ? v6762 : v6782);
                                                float v6784 = (v6783 * 2.0f);
                                                bool v6785 = (v6762 < 0.0f);
                                                bool v6786 = (v6761 < 0.0f);
                                                bool v6787 = (v6760 < 0.0f);
                                                float v6788 = (v6785 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v6789 = (v6786 ? asfloat(0x40400000u) : 2.0f);
                                                float v6790 = (v6787 ? 1.0f : 0.0f);
                                                float v6791 = (v6781 ? v6789 : v6790);
                                                float v6792 = (v6780 ? v6788 : v6791);
                                                uint v6793 = (v6763 >> (v5181 & 31u));
                                                float v6794 = mad(v6759, v6770, 0.5f);
                                                float v6795 = mad(v6759, v6774, 0.5f);
                                                float v6796 = mad(v6720, v6731, 0.5f);
                                                float v6797 = (float)(v6707);
                                                float v6798 = abs(v6784);
                                                float v6799 = rcp(v6798);
                                                uint v6800 = (uint)(v6792);
                                                float v6801 = (float)(v6793);
                                                float4 v6802 = _ht_6466.SampleLevel(s2, float3(v6796, v6764, v6797), 0.0f);
                                                float v6803 = v6802.x;
                                                float v6804 = -(v6760);
                                                float v6805 = -(v6762);
                                                float v6806 = (v6785 ? v6804 : v6760);
                                                float v6807 = (v6787 ? v6762 : v6805);
                                                float v6808 = (v6781 ? v6760 : v6807);
                                                float v6809 = (v6780 ? v6806 : v6808);
                                                float v6810 = -(v6761);
                                                float v6811 = (v6786 ? v6805 : v6762);
                                                float v6812 = (v6781 ? v6811 : v6810);
                                                float v6813 = (v6780 ? v6810 : v6812);
                                                uint v6814 = (v6800 >> (v5181 & 31u));
                                                float4 v6815 = _ht_6466.SampleLevel(s2, float3(v6794, v6795, v6801), 0.0f);
                                                float v6816 = v6815.x;
                                                float v6817 = mad(v6799, v6809, 0.5f);
                                                float v6818 = mad(v6799, v6813, 0.5f);
                                                float v6819 = (float)(v6814);
                                                float4 v6820 = _ht_6466.SampleLevel(s2, float3(v6817, v6818, v6819), 0.0f);
                                                float v6821 = v6820.x;
                                                v6822 = max(v6381, v5528);
                                                float v6823 = mad(v4858, v6822, v5564);
                                                float v6824 = mad(asfloat(0xBD100000u), v6823, v4875);
                                                float v6825 = mad(asfloat(0xBDC80000u), v6823, v4875);
                                                float v6826 = mad(asfloat(0xBE440000u), v6823, v4875);
                                                float v6827 = mad(asfloat(0xBEA20000u), v6823, v4875);
                                                float v6828 = mad(asfloat(0xBF290000u), v6823, v4875);
                                                float v6829 = mad(asfloat(0xBF610000u), v6823, v4875);
                                                bool v6830 = (v6824 > v6470);
                                                v6831 = (v6830 & v1695);
                                                bool v6832 = (v6825 > v6585);
                                                bool v6833 = (v6826 > v6588);
                                                v6834 = (v6832 & v1695);
                                                float v6835 = mad(asfloat(0xBEF20000u), v6823, v4875);
                                                float v6836 = (v6834 ? asfloat(0x3F670000u) : 0.0f);
                                                float v6837 = (v6831 ? asfloat(0x3F770000u) : 0.0f);
                                                float v6838 = (v6836 + v6837);
                                                bool v6839 = (v6827 > v6696);
                                                v6840 = (v6833 & v1695);
                                                v6841 = (v6839 & v1695);
                                                float v6842 = (v6840 ? asfloat(0x3F4F0000u) : 0.0f);
                                                float v6843 = (v6838 + v6842);
                                                bool v6844 = (v6835 > v6705);
                                                float v6845 = (v6837 * v6470);
                                                float v6846 = (v6841 ? asfloat(0x3F2F0000u) : 0.0f);
                                                float v6847 = (v6843 + v6846);
                                                float v6848 = mad(v6836, v6585, v6845);
                                                float v6849 = mad(asfloat(0xBF908000u), v6823, v4875);
                                                float v6850 = mad(v6842, v6588, v6848);
                                                uint v6851 = (v6831 ? 1u : 0u);
                                                float v6852 = mad(v6846, v6696, v6850);
                                                bool v6853 = (v6828 > v6803);
                                                v6854 = (v6844 & v1695);
                                                bool v6855 = (v6829 > v6816);
                                                bool v6856 = (v6853 & v1695);
                                                float v6857 = (v6854 ? asfloat(0x3F070000u) : 0.0f);
                                                float v6858 = (v6847 + v6857);
                                                float v6859 = mad(v6857, v6705, v6852);
                                                uint v6860 = (v6841 ? 0u : 8u);
                                                bool v6861 = (v6855 & v1695);
                                                float v6862 = (v6856 ? asfloat(0x3EAE0000u) : 0.0f);
                                                float v6863 = (v6858 + v6862);
                                                float v6864 = mad(v6862, v6803, v6859);
                                                bool v6865 = (v6849 > v6821);
                                                uint v6866 = (v6834 ? 0u : 2u);
                                                uint v6867 = (v6854 ? 0u : 16u);
                                                float v6868 = (v6861 ? asfloat(0x3DF80000u) : 0.0f);
                                                float v6869 = (v6863 + v6868);
                                                float v6870 = mad(v6868, v6816, v6864);
                                                bool v6871 = (v6865 & v1695);
                                                uint v6872 = (v6866 | v6851);
                                                uint v6873 = (v6840 ? 0u : 4u);
                                                v6874 = (v6856 ? 0u : 32u);
                                                float v6875 = (v6871 ? asfloat(0xBE040000u) : 0.0f);
                                                float v6876 = (v6869 + v6875);
                                                float v6877 = mad(v6875, v6821, v6870);
                                                uint v6878 = (v6872 | v6873);
                                                uint v6879 = (v6878 | v6860);
                                                float v6880 = max(asfloat(0x3727C5ACu), v6876);
                                                bool v6881 = (0.0f < v6876);
                                                bool v6882 = (0.0f > v6876);
                                                bool v6883 = (v6881 | v6882);
                                                float v6884 = rcp(v6880);
                                                uint v6885 = (v6879 | v6867);
                                                v6886 = (v6885 | v6874);
                                                uint v6887 = (v6861 ? 0u : 64u);
                                                v6888 = (v6886 | v6887);
                                                uint v6889 = (v6871 ? 0u : 128u);
                                                float v6890 = (v6877 * v6884);
                                                float v6891 = -(v6877);
                                                float v6892 = mad(v6891, v6884, v4875);
                                                v6893 = (v6888 | v6889);
                                                float v6894 = max(asfloat(0x38D1B717u), v6890);
                                                float v6895 = (v6892 * v5534);
                                                bool v6896 = (1u == v6893);
                                                float v6897 = rcp(v6894);
                                                bool v6898 = (v6883 & v1695);
                                                bool v6899 = (v6896 ? false : v1695);
                                                uint v6900 = WaveActiveCountBits(v6899);
                                                bool v6901 = (v6900 != 0u);
                                                float v6902 = (v6898 ? v6895 : 0.0f);
                                                v6903 = (v6902 * v6897);
                                                bool v6904 = (v6901 != true);
                                                bool v6905 = (v6903 <= v6736);
                                                bool v6906 = (v6905 | v6904);
                                                if (v6906)
                                                {
                                                    v7426 = v5541;
                                                    v7427 = 0.0f;
                                                    v7428 = v6874;
                                                    v7429 = true;
                                                    _go_7425 = true;
                                                }
                                                else
                                                {
                                                    float v6908 = rcp(v6822);
                                                    uint v6909 = Ubfe(1u, 5u, v6886);
                                                    uint v6910 = Ubfe(1u, 6u, v6888);
                                                    uint v6911 = Ubfe(1u, 7u, v6893);
                                                    float v6912 = (v6903 * v6908);
                                                    bool v6913 = (v6903 == 0.0f);
                                                    float v6914 = (v6913 ? 0.0f : v6912);
                                                    float v6915 = saturate(v6914);
                                                    float v6916 = max(asfloat(0x3D000000u), v6915);
                                                    float v6917 = (v6916 * v6916);
                                                    float v6918 = min(asfloat(0x3AA20000u), v6917);
                                                    float v6919 = min(asfloat(0x3C1C4000u), v6917);
                                                    float v6920 = min(asfloat(0x3D161000u), v6917);
                                                    float v6921 = min(asfloat(0x3DCD0800u), v6917);
                                                    float v6922 = (asfloat(0xBA800000u) + v6918);
                                                    float v6923 = saturate(v6922);
                                                    float v6924 = (asfloat(0xBAA20000u) + v6919);
                                                    float v6925 = saturate(v6924);
                                                    float v6926 = (asfloat(0xBC1C4000u) + v6920);
                                                    float v6927 = saturate(v6926);
                                                    float v6928 = (asfloat(0xBD161000u) + v6921);
                                                    float v6929 = saturate(v6928);
                                                    bool v6930 = (1u == v6909);
                                                    float v6931 = (v6831 ? 0.0f : v6923);
                                                    float v6932 = mad(asfloat(0x39AAAAABu), v5540, v6931);
                                                    float v6933 = min(asfloat(0x3E64C400u), v6917);
                                                    float v6934 = (v6834 ? 0.0f : v6925);
                                                    float v6935 = (v6932 + v6934);
                                                    float v6936 = min(asfloat(0x3EDF2200u), v6917);
                                                    float v6937 = (asfloat(0xBDCD0800u) + v6933);
                                                    float v6938 = saturate(v6937);
                                                    float v6939 = (v6840 ? 0.0f : v6927);
                                                    float v6940 = (v6935 + v6939);
                                                    float v6941 = min(asfloat(0x3F45C100u), v6917);
                                                    float v6942 = (asfloat(0xBE64C400u) + v6936);
                                                    float v6943 = saturate(v6942);
                                                    float v6944 = (v6841 ? 0.0f : v6929);
                                                    float v6945 = (v6940 + v6944);
                                                    float v6946 = (asfloat(0xBEDF2200u) + v6941);
                                                    float v6947 = saturate(v6946);
                                                    bool v6948 = (v6930 & v1695);
                                                    bool v6949 = (1u == v6910);
                                                    float v6950 = min(asfloat(0x3FA32080u), v6917);
                                                    float v6951 = (v6854 ? 0.0f : v6938);
                                                    float v6952 = (v6945 + v6951);
                                                    float v6953 = rcp(v6917);
                                                    bool v6954 = (v6949 & v1695);
                                                    bool v6955 = (1u == v6911);
                                                    float v6956 = (v6948 ? v6943 : 0.0f);
                                                    float v6957 = (v6952 + v6956);
                                                    float v6958 = (asfloat(0xBF45C100u) + v6950);
                                                    float v6959 = saturate(v6958);
                                                    float v6960 = (v6954 ? v6947 : 0.0f);
                                                    float v6961 = (v6957 + v6960);
                                                    bool v6962 = (v6955 & v1695);
                                                    float v6963 = (v6962 ? v6959 : 0.0f);
                                                    float v6964 = (v6961 + v6963);
                                                    v7419 = v5541;
                                                    v7420 = v6953;
                                                    v7421 = v6964;
                                                    v7422 = v6874;
                                                    _go_7418 = true;
                                                }
                                            }
                                            else
                                            {
                                                float v5566 = (v5177 * v4754);
                                                float v5567 = (v5184 * v4753);
                                                float v5568 = (v5182 * v4754);
                                                float v5569 = (v5187 * v4753);
                                                v5570 = (v5078 ? v5528 : v5533);
                                                v5571 = max(v5570, v5528);
                                                float v5572 = (v5190 * v4753);
                                                float v5573 = mad(v5567, v5200, v5566);
                                                float v5574 = (v5175 * v4754);
                                                float v5575 = mad(v5569, v5200, v5568);
                                                float v5576 = (v4754 * v4754);
                                                float v5577 = (v5573 * v5571);
                                                float v5578 = mad(v5572, v5200, v5574);
                                                float v5579 = (v5575 * v5571);
                                                float v5580 = mad(v5575, v5571, v4879);
                                                float v5581 = mad(v5573, v5571, v4877);
                                                float v5582 = (v5577 * v5577);
                                                float v5583 = mad(v5578, v5571, v4873);
                                                float v5584 = (v5578 * v5571);
                                                float v5585 = mad(v4753, v4753, v5576);
                                                float v5586 = mad(v5579, v5579, v5582);
                                                float v5587 = abs(v5580);
                                                float v5588 = abs(v5581);
                                                float v5589 = abs(v5583);
                                                bool v5590 = (v5589 >= v5587);
                                                bool v5591 = (v5589 >= v5588);
                                                bool v5592 = (v5590 & v5591);
                                                bool v5593 = (v5588 >= v5587);
                                                float v5594 = (v5593 ? v5581 : v5580);
                                                float v5595 = (v5592 ? v5583 : v5594);
                                                float v5596 = (v5595 * 2.0f);
                                                float v5597 = sqrt(v5585);
                                                bool v5598 = (v5583 < 0.0f);
                                                bool v5599 = (v5581 < 0.0f);
                                                bool v5600 = (v5580 < 0.0f);
                                                float v5601 = (v5598 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                float v5602 = (v5599 ? asfloat(0x40400000u) : 2.0f);
                                                float v5603 = (v5600 ? 1.0f : 0.0f);
                                                float v5604 = (v5593 ? v5602 : v5603);
                                                float v5605 = (v5592 ? v5601 : v5604);
                                                float v5606 = mad(v5584, v5584, v5586);
                                                float v5607 = abs(v5596);
                                                float v5608 = rcp(v5607);
                                                uint v5609 = (uint)(v5605);
                                                float v5610 = -(v5580);
                                                float v5611 = -(v5583);
                                                float v5612 = (v5598 ? v5610 : v5580);
                                                float v5613 = (v5600 ? v5583 : v5611);
                                                float v5614 = (v5593 ? v5580 : v5613);
                                                float v5615 = (v5592 ? v5612 : v5614);
                                                float v5616 = -(v5581);
                                                float v5617 = (v5599 ? v5611 : v5583);
                                                float v5618 = (v5593 ? v5617 : v5616);
                                                float v5619 = (v5592 ? v5616 : v5618);
                                                float v5620 = sqrt(v5606);
                                                uint v5621 = (v5609 >> (v5181 & 31u));
                                                float v5622 = -(v5597);
                                                float v5623 = mad(v5564, v5622, v4875);
                                                uint4 v5624 = WaveActiveBallot(v1695);
                                                uint v5625 = v5624.x;
                                                uint v5626 = firstbitlow(v5625);
                                                float v5627 = mad(v5608, v5615, 0.5f);
                                                float v5628 = mad(v5608, v5619, 0.5f);
                                                float v5629 = (float)(v5621);
                                                float v5630 = mad(v5620, v4771, v5623);
                                                uint v5631 = (v4863 & 134217727u);
                                                Texture2DArray<float4> _ht_5633 = ResourceDescriptorHeap[v5631];
                                                float4 v5634 = float4(_ht_5633.SampleCmpLevelZero(s1, float3(v5627, v5628, v5629), v5630), 0.0f, 0.0f, 0.0f);
                                                float v5635 = v5634.x;
                                                uint v5636 = asuint(v5635);
                                                uint v5637 = WaveReadLaneAt(v5636, v5626);
                                                float v5638 = asfloat(v5637);
                                                bool v5639 = (v5638 == v5635);
                                                bool v5640 = (v5639 ? false : v1695);
                                                uint v5641 = WaveActiveCountBits(v5640);
                                                bool v5642 = (v5641 != 0u);
                                                if (v5642)
                                                {
                                                    v5645 = (v5076 == 2u);
                                                    bool v5646 = (v5645 != true);
                                                    if (v5646)
                                                    {
                                                        v5706 = 0.0f;
                                                        v5707 = 0.0f;
                                                        v5708 = 0.0f;
                                                    }
                                                    else
                                                    {
                                                        uint v5648 = (v4621 + 48u);
                                                        uint v5649 = (v4621 + 16u);
                                                        uint v5650 = (v27 >> (28u & 31u));
                                                        uint v5651 = (v5650 & 12u);
                                                        uint v5652 = (2147483584u - v5651);
                                                        uint v5653 = min(v5649, v5652);
                                                        uint v5654 = (v5653 + v5651);
                                                        float4 v5655 = float4(t0.Load<float2>(v5654), 0.0f, 0.0f);
                                                        float v5656 = v5655.x;
                                                        float v5657 = v5655.y;
                                                        uint v5658 = (v4621 + 24u);
                                                        uint v5659 = min(v5658, v5652);
                                                        uint v5660 = (v5659 + v5651);
                                                        float4 v5661 = float4(t0.Load<float2>(v5660), 0.0f, 0.0f);
                                                        float v5662 = v5661.x;
                                                        float v5663 = v5661.y;
                                                        uint v5664 = (v4621 + 32u);
                                                        uint v5665 = min(v5664, v5652);
                                                        uint v5666 = (v5665 + v5651);
                                                        float4 v5667 = float4(t0.Load<float2>(v5666), 0.0f, 0.0f);
                                                        float v5668 = v5667.x;
                                                        float v5669 = v5667.y;
                                                        uint v5670 = (v4621 + 40u);
                                                        uint v5671 = min(v5670, v5652);
                                                        uint v5672 = (v5671 + v5651);
                                                        float4 v5673 = float4(t0.Load<float2>(v5672), 0.0f, 0.0f);
                                                        float v5674 = v5673.x;
                                                        float v5675 = v5673.y;
                                                        uint v5676 = min(v5648, v5652);
                                                        uint v5677 = (v5676 + v5651);
                                                        float4 v5678 = float4(t0.Load<float>(v5677), 0.0f, 0.0f, 0.0f);
                                                        float v5679 = v5678.x;
                                                        float v5680 = (v5668 * v5558);
                                                        float v5681 = (v5657 * v5558);
                                                        float v5682 = (v5675 * v5558);
                                                        float v5683 = mad(v5663, v5557, v5680);
                                                        float v5684 = mad(v5656, v5557, v5681);
                                                        float v5685 = mad(v5674, v5557, v5682);
                                                        float v5686 = mad(v5669, v5559, v5683);
                                                        float v5687 = mad(v5662, v5559, v5684);
                                                        float v5688 = mad(v5679, v5559, v5685);
                                                        float v5689 = (v5686 * v5177);
                                                        float v5690 = mad(v5687, v5182, v5689);
                                                        float v5691 = mad(v5688, v5175, v5690);
                                                        float v5692 = -(v5691);
                                                        float v5693 = mad(v5692, v5177, v5686);
                                                        float v5694 = mad(v5692, v5182, v5687);
                                                        float v5695 = mad(v5692, v5175, v5688);
                                                        float v5696 = (v5693 * v5693);
                                                        float v5697 = mad(v5694, v5694, v5696);
                                                        float v5698 = mad(v5695, v5695, v5697);
                                                        float v5699 = max(v5698, asfloat(0x00800000u));
                                                        float v5700 = rsqrt(v5699);
                                                        float v5701 = (v5693 * v5700);
                                                        float v5702 = (v5694 * v5700);
                                                        float v5703 = (v5695 * v5700);
                                                        v5706 = v5701;
                                                        v5707 = v5702;
                                                        v5708 = v5703;
                                                    }
                                                    uint v5709 = Ubfe(8u, 8u, v4746);
                                                    uint v5710 = (v5709 << (7u & 31u));
                                                    float v5711 = (float)(v5710);
                                                    float v5712 = rcp(v5711);
                                                    float v5713 = (v5711 * v4754);
                                                    float v5714 = (v5711 * v4753);
                                                    float v5715 = (v5528 * v5714);
                                                    bool v5716 = (v5076 == 3u);
                                                    float v5717 = (v5570 * v5713);
                                                    float v5718 = (v5200 * v5187);
                                                    bool v5719 = (v5187 == 0.0f);
                                                    float v5720 = (v5719 ? 0.0f : v5718);
                                                    float v5721 = (v5716 ? asfloat(0x3F7759DFu) : 1.0f);
                                                    float v5722 = (asfloat(0x3D100000u) * v5721);
                                                    float v5723 = (v5715 * v5712);
                                                    bool v5724 = (v5715 == 0.0f);
                                                    float v5725 = (v5724 ? 0.0f : v5723);
                                                    float v5726 = (v5200 * v5184);
                                                    bool v5727 = (v5184 == 0.0f);
                                                    float v5728 = (v5727 ? 0.0f : v5726);
                                                    float v5729 = (v5200 * v5190);
                                                    bool v5730 = (v5190 == 0.0f);
                                                    float v5731 = (v5730 ? 0.0f : v5729);
                                                    float v5732 = (v5717 * v5712);
                                                    bool v5733 = (v5717 == 0.0f);
                                                    float v5734 = (v5733 ? 0.0f : v5732);
                                                    bool v5735 = (v5645 & v1695);
                                                    float v5736 = (v5735 ? v5707 : v5720);
                                                    float v5737 = (v5722 * v5725);
                                                    float v5738 = (v5735 ? v5706 : v5728);
                                                    float v5739 = (v5735 ? v5708 : v5731);
                                                    float v5740 = (v5722 * v5734);
                                                    float v5741 = mad(v5737, v5182, v4879);
                                                    float v5742 = mad(v5737, v5177, v4877);
                                                    float v5743 = mad(v5737, v5175, v4873);
                                                    float v5744 = (v5716 ? asfloat(0xBF7759DFu) : -1.0f);
                                                    float v5745 = (asfloat(0x3DC80000u) * v5744);
                                                    float v5746 = mad(v5736, v5740, v5741);
                                                    float v5747 = mad(v5738, v5740, v5742);
                                                    float v5748 = mad(v5739, v5740, v5743);
                                                    float v5749 = (v5570 * v5714);
                                                    float v5750 = (v5528 * v5713);
                                                    float v5751 = (asfloat(0x3E440000u) * v5721);
                                                    float v5752 = abs(v5746);
                                                    float v5753 = abs(v5747);
                                                    float v5754 = abs(v5748);
                                                    bool v5755 = (v5754 >= v5752);
                                                    bool v5756 = (v5754 >= v5753);
                                                    bool v5757 = (v5755 & v5756);
                                                    bool v5758 = (v5753 >= v5752);
                                                    float v5759 = (v5758 ? v5747 : v5746);
                                                    float v5760 = (v5757 ? v5748 : v5759);
                                                    float v5761 = (v5760 * 2.0f);
                                                    bool v5762 = (v5748 < 0.0f);
                                                    bool v5763 = (v5747 < 0.0f);
                                                    bool v5764 = (v5746 < 0.0f);
                                                    float v5765 = (v5762 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v5766 = (v5763 ? asfloat(0x40400000u) : 2.0f);
                                                    float v5767 = (v5764 ? 1.0f : 0.0f);
                                                    float v5768 = (v5758 ? v5766 : v5767);
                                                    float v5769 = (v5757 ? v5765 : v5768);
                                                    float v5770 = -(v5746);
                                                    float v5771 = -(v5748);
                                                    float v5772 = (v5762 ? v5770 : v5746);
                                                    float v5773 = (v5764 ? v5748 : v5771);
                                                    float v5774 = (v5758 ? v5746 : v5773);
                                                    float v5775 = (v5757 ? v5772 : v5774);
                                                    float v5776 = -(v5747);
                                                    float v5777 = (v5763 ? v5771 : v5748);
                                                    float v5778 = (v5758 ? v5777 : v5776);
                                                    float v5779 = (v5757 ? v5776 : v5778);
                                                    float v5780 = (v5745 * v5725);
                                                    float v5781 = abs(v5761);
                                                    float v5782 = rcp(v5781);
                                                    uint v5783 = (uint)(v5769);
                                                    float v5784 = (v5750 * v5712);
                                                    bool v5785 = (v5750 == 0.0f);
                                                    float v5786 = (v5785 ? 0.0f : v5784);
                                                    uint v5787 = (v5783 >> (v5181 & 31u));
                                                    float v5788 = (v5749 * v5712);
                                                    bool v5789 = (v5749 == 0.0f);
                                                    float v5790 = (v5789 ? 0.0f : v5788);
                                                    float v5791 = (v4753 - v4754);
                                                    float v5792 = mad(v5782, v5775, 0.5f);
                                                    float v5793 = mad(v5782, v5779, 0.5f);
                                                    float v5794 = (float)(v5787);
                                                    float v5795 = (v5745 * v5734);
                                                    float v5796 = mad(v5780, v5182, v4879);
                                                    float v5797 = mad(v5780, v5177, v4877);
                                                    float v5798 = mad(v5780, v5175, v4873);
                                                    uint v5799 = (v4863 & 134217727u);
                                                    Texture2DArray<float4> _ht_5801 = ResourceDescriptorHeap[v5799];
                                                    float4 v5804 = _ht_5801.SampleLevel(s2, float3(v5792, v5793, v5794), 0.0f);
                                                    float v5805 = v5804.x;
                                                    float v5806 = (v5751 * v5790);
                                                    float v5807 = mad(v5736, v5795, v5796);
                                                    float v5808 = mad(v5738, v5795, v5797);
                                                    float v5809 = mad(v5739, v5795, v5798);
                                                    float v5810 = -(v5786);
                                                    float v5811 = (v5751 * v5810);
                                                    float v5812 = (v4753 + v4754);
                                                    float v5813 = (asfloat(0x3EF20000u) * v5791);
                                                    float v5814 = abs(v5807);
                                                    float v5815 = abs(v5808);
                                                    float v5816 = abs(v5809);
                                                    bool v5817 = (v5816 >= v5814);
                                                    bool v5818 = (v5816 >= v5815);
                                                    bool v5819 = (v5817 & v5818);
                                                    bool v5820 = (v5815 >= v5814);
                                                    float v5821 = (v5820 ? v5808 : v5807);
                                                    float v5822 = (v5819 ? v5809 : v5821);
                                                    float v5823 = (v5822 * 2.0f);
                                                    float v5824 = mad(v5811, v5182, v4879);
                                                    float v5825 = mad(v5811, v5177, v4877);
                                                    float v5826 = mad(v5811, v5175, v4873);
                                                    bool v5827 = (v5809 < 0.0f);
                                                    bool v5828 = (v5808 < 0.0f);
                                                    bool v5829 = (v5807 < 0.0f);
                                                    float v5830 = (v5827 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v5831 = (v5828 ? asfloat(0x40400000u) : 2.0f);
                                                    float v5832 = (v5829 ? 1.0f : 0.0f);
                                                    float v5833 = (v5820 ? v5831 : v5832);
                                                    float v5834 = (v5819 ? v5830 : v5833);
                                                    float v5835 = abs(v5823);
                                                    float v5836 = rcp(v5835);
                                                    float v5837 = mad(v5736, v5806, v5824);
                                                    float v5838 = mad(v5738, v5806, v5825);
                                                    float v5839 = mad(v5739, v5806, v5826);
                                                    uint v5840 = (uint)(v5834);
                                                    float v5841 = -(v5807);
                                                    float v5842 = -(v5809);
                                                    float v5843 = (v5827 ? v5841 : v5807);
                                                    float v5844 = (v5829 ? v5809 : v5842);
                                                    float v5845 = (v5820 ? v5807 : v5844);
                                                    float v5846 = (v5819 ? v5843 : v5845);
                                                    float v5847 = -(v5808);
                                                    float v5848 = (v5828 ? v5842 : v5809);
                                                    float v5849 = (v5820 ? v5848 : v5847);
                                                    float v5850 = (v5819 ? v5847 : v5849);
                                                    float v5851 = (asfloat(0x3EA20000u) * v5744);
                                                    float v5852 = abs(v5837);
                                                    float v5853 = abs(v5838);
                                                    float v5854 = abs(v5839);
                                                    bool v5855 = (v5854 >= v5852);
                                                    bool v5856 = (v5854 >= v5853);
                                                    bool v5857 = (v5855 & v5856);
                                                    bool v5858 = (v5853 >= v5852);
                                                    bool v5859 = (v5839 < 0.0f);
                                                    bool v5860 = (v5838 < 0.0f);
                                                    bool v5861 = (v5837 < 0.0f);
                                                    float v5862 = (v5859 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v5863 = (v5860 ? asfloat(0x40400000u) : 2.0f);
                                                    float v5864 = (v5861 ? 1.0f : 0.0f);
                                                    float v5865 = (v5858 ? v5863 : v5864);
                                                    float v5866 = (v5857 ? v5862 : v5865);
                                                    float v5867 = (v5858 ? v5838 : v5837);
                                                    float v5868 = (v5857 ? v5839 : v5867);
                                                    float v5869 = (v5868 * 2.0f);
                                                    float v5870 = mad(v5836, v5846, 0.5f);
                                                    float v5871 = mad(v5836, v5850, 0.5f);
                                                    float v5872 = (v5851 * v5810);
                                                    uint v5873 = (uint)(v5866);
                                                    float v5874 = (v5851 * v5790);
                                                    float v5875 = abs(v5869);
                                                    float v5876 = rcp(v5875);
                                                    float v5877 = mad(v5872, v5182, v4879);
                                                    float v5878 = mad(v5872, v5177, v4877);
                                                    float v5879 = mad(v5872, v5175, v4873);
                                                    uint v5880 = (v5840 >> (v5181 & 31u));
                                                    uint v5881 = (v5873 >> (v5181 & 31u));
                                                    float v5882 = -(v5837);
                                                    float v5883 = -(v5839);
                                                    float v5884 = (v5859 ? v5882 : v5837);
                                                    float v5885 = (v5861 ? v5839 : v5883);
                                                    float v5886 = (v5858 ? v5837 : v5885);
                                                    float v5887 = (v5857 ? v5884 : v5886);
                                                    float v5888 = -(v5838);
                                                    float v5889 = (v5860 ? v5883 : v5839);
                                                    float v5890 = (v5858 ? v5889 : v5888);
                                                    float v5891 = (v5857 ? v5888 : v5890);
                                                    float v5892 = mad(v5736, v5874, v5877);
                                                    float v5893 = mad(v5738, v5874, v5878);
                                                    float v5894 = mad(v5739, v5874, v5879);
                                                    bool v5895 = (v5716 & v1695);
                                                    float v5896 = mad(v5876, v5887, 0.5f);
                                                    float v5897 = (asfloat(0x3EF20000u) * v5812);
                                                    float v5898 = mad(v5876, v5891, 0.5f);
                                                    float v5899 = (float)(v5880);
                                                    float v5900 = (v5895 ? asfloat(0x3F55FF2Bu) : asfloat(0x3F34FDF4u));
                                                    float v5901 = (v5813 * v5900);
                                                    float v5902 = (float)(v5881);
                                                    float v5903 = (v5897 * v5900);
                                                    float v5904 = abs(v5892);
                                                    float v5905 = abs(v5893);
                                                    float v5906 = abs(v5894);
                                                    bool v5907 = (v5906 >= v5904);
                                                    bool v5908 = (v5906 >= v5905);
                                                    bool v5909 = (v5907 & v5908);
                                                    bool v5910 = (v5905 >= v5904);
                                                    bool v5911 = (v5894 < 0.0f);
                                                    bool v5912 = (v5893 < 0.0f);
                                                    bool v5913 = (v5892 < 0.0f);
                                                    float v5914 = (v5911 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v5915 = (v5912 ? asfloat(0x40400000u) : 2.0f);
                                                    float v5916 = (v5913 ? 1.0f : 0.0f);
                                                    float v5917 = (v5910 ? v5915 : v5916);
                                                    float v5918 = (v5909 ? v5914 : v5917);
                                                    float4 v5919 = _ht_5801.SampleLevel(s2, float3(v5870, v5871, v5899), 0.0f);
                                                    float v5920 = v5919.x;
                                                    float v5921 = (v5528 * v5901);
                                                    float4 v5922 = _ht_5801.SampleLevel(s2, float3(v5896, v5898, v5902), 0.0f);
                                                    float v5923 = v5922.x;
                                                    float v5924 = (v5570 * v5903);
                                                    float v5925 = (asfloat(0x3F290000u) * v5791);
                                                    float v5926 = (v5921 * v5711);
                                                    uint v5927 = (uint)(v5918);
                                                    float v5928 = (v5924 * v5711);
                                                    float v5929 = (asfloat(0x3F290000u) * v5812);
                                                    float v5930 = (v5926 * v5712);
                                                    bool v5931 = (v5926 == 0.0f);
                                                    float v5932 = (v5931 ? 0.0f : v5930);
                                                    uint v5933 = (v5927 >> (v5181 & 31u));
                                                    float v5934 = (v5895 ? asfloat(0xBF55FF2Bu) : asfloat(0xBF34FDF4u));
                                                    float v5935 = (v5925 * v5934);
                                                    float v5936 = (v5910 ? v5893 : v5892);
                                                    float v5937 = (v5909 ? v5894 : v5936);
                                                    float v5938 = (v5937 * 2.0f);
                                                    float v5939 = (v5929 * v5934);
                                                    float v5940 = (v5928 * v5712);
                                                    bool v5941 = (v5928 == 0.0f);
                                                    float v5942 = (v5941 ? 0.0f : v5940);
                                                    float v5943 = mad(v5932, v5182, v4879);
                                                    float v5944 = mad(v5932, v5177, v4877);
                                                    float v5945 = mad(v5932, v5175, v4873);
                                                    float v5946 = (v5528 * v5935);
                                                    float v5947 = (v5570 * v5939);
                                                    float v5948 = abs(v5938);
                                                    float v5949 = rcp(v5948);
                                                    float v5950 = mad(v5736, v5942, v5943);
                                                    float v5951 = mad(v5738, v5942, v5944);
                                                    float v5952 = mad(v5739, v5942, v5945);
                                                    float v5953 = (v5946 * v5711);
                                                    float v5954 = -(v5892);
                                                    float v5955 = -(v5894);
                                                    float v5956 = (v5911 ? v5954 : v5892);
                                                    float v5957 = (v5913 ? v5894 : v5955);
                                                    float v5958 = (v5910 ? v5892 : v5957);
                                                    float v5959 = (v5909 ? v5956 : v5958);
                                                    float v5960 = -(v5893);
                                                    float v5961 = (v5912 ? v5955 : v5894);
                                                    float v5962 = (v5910 ? v5961 : v5960);
                                                    float v5963 = (v5909 ? v5960 : v5962);
                                                    float v5964 = (v5947 * v5711);
                                                    float v5965 = abs(v5950);
                                                    float v5966 = abs(v5951);
                                                    float v5967 = abs(v5952);
                                                    bool v5968 = (v5967 >= v5965);
                                                    bool v5969 = (v5967 >= v5966);
                                                    bool v5970 = (v5968 & v5969);
                                                    bool v5971 = (v5966 >= v5965);
                                                    bool v5972 = (v5952 < 0.0f);
                                                    bool v5973 = (v5951 < 0.0f);
                                                    bool v5974 = (v5950 < 0.0f);
                                                    float v5975 = (v5972 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v5976 = (v5973 ? asfloat(0x40400000u) : 2.0f);
                                                    float v5977 = (v5974 ? 1.0f : 0.0f);
                                                    float v5978 = (v5971 ? v5976 : v5977);
                                                    float v5979 = (v5970 ? v5975 : v5978);
                                                    float v5980 = (v5971 ? v5951 : v5950);
                                                    float v5981 = (v5970 ? v5952 : v5980);
                                                    float v5982 = (v5981 * 2.0f);
                                                    float v5983 = (v5953 * v5712);
                                                    bool v5984 = (v5953 == 0.0f);
                                                    float v5985 = (v5984 ? 0.0f : v5983);
                                                    float v5986 = mad(v5949, v5959, 0.5f);
                                                    float v5987 = mad(v5949, v5963, 0.5f);
                                                    uint v5988 = (uint)(v5979);
                                                    float v5989 = abs(v5982);
                                                    float v5990 = rcp(v5989);
                                                    float v5991 = (v5964 * v5712);
                                                    bool v5992 = (v5964 == 0.0f);
                                                    float v5993 = (v5992 ? 0.0f : v5991);
                                                    float v5994 = mad(v5985, v5182, v4879);
                                                    float v5995 = mad(v5985, v5177, v4877);
                                                    float v5996 = mad(v5985, v5175, v4873);
                                                    float v5997 = -(v5951);
                                                    float v5998 = -(v5952);
                                                    float v5999 = (v5973 ? v5998 : v5952);
                                                    float v6000 = (v5971 ? v5999 : v5997);
                                                    float v6001 = (v5970 ? v5997 : v6000);
                                                    float v6002 = -(v5950);
                                                    float v6003 = (v5972 ? v6002 : v5950);
                                                    float v6004 = (v5974 ? v5952 : v5998);
                                                    float v6005 = (v5971 ? v5950 : v6004);
                                                    float v6006 = (v5970 ? v6003 : v6005);
                                                    float v6007 = mad(v5736, v5993, v5994);
                                                    float v6008 = mad(v5738, v5993, v5995);
                                                    float v6009 = mad(v5739, v5993, v5996);
                                                    float v6010 = (float)(v5933);
                                                    uint v6011 = (v5988 >> (v5181 & 31u));
                                                    float v6012 = (v5900 * v5786);
                                                    float v6013 = mad(v5990, v6006, 0.5f);
                                                    float v6014 = mad(v5990, v6001, 0.5f);
                                                    float v6015 = abs(v6007);
                                                    float v6016 = abs(v6008);
                                                    float v6017 = abs(v6009);
                                                    bool v6018 = (v6017 >= v6015);
                                                    bool v6019 = (v6017 >= v6016);
                                                    bool v6020 = (v6018 & v6019);
                                                    bool v6021 = (v6016 >= v6015);
                                                    bool v6022 = (v6009 < 0.0f);
                                                    bool v6023 = (v6008 < 0.0f);
                                                    bool v6024 = (v6007 < 0.0f);
                                                    float v6025 = (v6022 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v6026 = (v6023 ? asfloat(0x40400000u) : 2.0f);
                                                    float v6027 = (v6024 ? 1.0f : 0.0f);
                                                    float v6028 = (v6021 ? v6026 : v6027);
                                                    float v6029 = (v6020 ? v6025 : v6028);
                                                    float4 v6030 = _ht_5801.SampleLevel(s2, float3(v5986, v5987, v6010), 0.0f);
                                                    float v6031 = v6030.x;
                                                    float v6032 = (v5790 * v5900);
                                                    float v6033 = (float)(v6011);
                                                    float v6034 = (v5934 * v5786);
                                                    uint v6035 = (uint)(v6029);
                                                    float v6036 = -(v6012);
                                                    float v6037 = mad(v5725, v5934, v6036);
                                                    float v6038 = mad(v5734, v5934, v6032);
                                                    float4 v6039 = _ht_5801.SampleLevel(s2, float3(v6013, v6014, v6033), 0.0f);
                                                    float v6040 = v6039.x;
                                                    float v6041 = (v5790 * v5934);
                                                    uint v6042 = (v6035 >> (v5181 & 31u));
                                                    float v6043 = (asfloat(0x3F610000u) * v6037);
                                                    float v6044 = (asfloat(0x3F610000u) * v6038);
                                                    float v6045 = -(v6034);
                                                    float v6046 = mad(v5725, v5900, v6045);
                                                    float v6047 = (v6021 ? v6008 : v6007);
                                                    float v6048 = (v6020 ? v6009 : v6047);
                                                    float v6049 = (v6048 * 2.0f);
                                                    float v6050 = mad(v5734, v5900, v6041);
                                                    float v6051 = mad(v6043, v5182, v4879);
                                                    float v6052 = mad(v6043, v5177, v4877);
                                                    float v6053 = mad(v6043, v5175, v4873);
                                                    float v6054 = abs(v6049);
                                                    float v6055 = rcp(v6054);
                                                    float v6056 = (asfloat(0x3F908000u) * v6050);
                                                    float v6057 = mad(v5736, v6044, v6051);
                                                    float v6058 = mad(v5738, v6044, v6052);
                                                    float v6059 = mad(v5739, v6044, v6053);
                                                    float v6060 = (asfloat(0x3F908000u) * v6046);
                                                    float v6061 = -(v6007);
                                                    float v6062 = -(v6009);
                                                    float v6063 = (v6022 ? v6061 : v6007);
                                                    float v6064 = (v6024 ? v6009 : v6062);
                                                    float v6065 = (v6021 ? v6007 : v6064);
                                                    float v6066 = (v6020 ? v6063 : v6065);
                                                    float v6067 = -(v6008);
                                                    float v6068 = (v6023 ? v6062 : v6009);
                                                    float v6069 = (v6021 ? v6068 : v6067);
                                                    float v6070 = (v6020 ? v6067 : v6069);
                                                    float v6071 = (v5712 * 2.0f);
                                                    float v6072 = abs(v6057);
                                                    float v6073 = abs(v6058);
                                                    float v6074 = abs(v6059);
                                                    bool v6075 = (v6074 >= v6072);
                                                    bool v6076 = (v6074 >= v6073);
                                                    bool v6077 = (v6075 & v6076);
                                                    bool v6078 = (v6073 >= v6072);
                                                    float v6079 = (v6078 ? v6058 : v6057);
                                                    float v6080 = (v6077 ? v6059 : v6079);
                                                    float v6081 = (v6080 * 2.0f);
                                                    float v6082 = mad(v6060, v5182, v4879);
                                                    float v6083 = mad(v6060, v5177, v4877);
                                                    float v6084 = mad(v6060, v5175, v4873);
                                                    bool v6085 = (v6059 < 0.0f);
                                                    bool v6086 = (v6058 < 0.0f);
                                                    bool v6087 = (v6057 < 0.0f);
                                                    float v6088 = (v6085 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v6089 = (v6086 ? asfloat(0x40400000u) : 2.0f);
                                                    float v6090 = (v6087 ? 1.0f : 0.0f);
                                                    float v6091 = (v6078 ? v6089 : v6090);
                                                    float v6092 = (v6077 ? v6088 : v6091);
                                                    float v6093 = abs(v6081);
                                                    float v6094 = rcp(v6093);
                                                    float v6095 = mad(v5736, v6056, v6082);
                                                    float v6096 = mad(v5738, v6056, v6083);
                                                    float v6097 = mad(v5739, v6056, v6084);
                                                    uint v6098 = (uint)(v6092);
                                                    float v6099 = mad(v6055, v6070, 0.5f);
                                                    float v6100 = -(v6057);
                                                    float v6101 = -(v6059);
                                                    float v6102 = (v6085 ? v6100 : v6057);
                                                    float v6103 = (v6087 ? v6059 : v6101);
                                                    float v6104 = (v6078 ? v6057 : v6103);
                                                    float v6105 = (v6077 ? v6102 : v6104);
                                                    float v6106 = -(v6058);
                                                    float v6107 = (v6086 ? v6101 : v6059);
                                                    float v6108 = (v6078 ? v6107 : v6106);
                                                    float v6109 = (v6077 ? v6106 : v6108);
                                                    float v6110 = abs(v6095);
                                                    float v6111 = abs(v6096);
                                                    float v6112 = abs(v6097);
                                                    bool v6113 = (v6112 >= v6110);
                                                    bool v6114 = (v6112 >= v6111);
                                                    bool v6115 = (v6113 & v6114);
                                                    bool v6116 = (v6111 >= v6110);
                                                    float v6117 = (v6116 ? v6096 : v6095);
                                                    float v6118 = (v6115 ? v6097 : v6117);
                                                    float v6119 = (v6118 * 2.0f);
                                                    bool v6120 = (v6097 < 0.0f);
                                                    bool v6121 = (v6096 < 0.0f);
                                                    bool v6122 = (v6095 < 0.0f);
                                                    float v6123 = (v6120 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                                    float v6124 = (v6121 ? asfloat(0x40400000u) : 2.0f);
                                                    float v6125 = (v6122 ? 1.0f : 0.0f);
                                                    float v6126 = (v6116 ? v6124 : v6125);
                                                    float v6127 = (v6115 ? v6123 : v6126);
                                                    uint v6128 = (v6098 >> (v5181 & 31u));
                                                    float v6129 = mad(v6094, v6105, 0.5f);
                                                    float v6130 = mad(v6094, v6109, 0.5f);
                                                    float v6131 = mad(v6055, v6066, 0.5f);
                                                    float v6132 = (float)(v6042);
                                                    float v6133 = abs(v6119);
                                                    float v6134 = rcp(v6133);
                                                    uint v6135 = (uint)(v6127);
                                                    float v6136 = (float)(v6128);
                                                    float4 v6137 = _ht_5801.SampleLevel(s2, float3(v6131, v6099, v6132), 0.0f);
                                                    float v6138 = v6137.x;
                                                    float v6139 = -(v6095);
                                                    float v6140 = -(v6097);
                                                    float v6141 = (v6120 ? v6139 : v6095);
                                                    float v6142 = (v6122 ? v6097 : v6140);
                                                    float v6143 = (v6116 ? v6095 : v6142);
                                                    float v6144 = (v6115 ? v6141 : v6143);
                                                    float v6145 = -(v6096);
                                                    float v6146 = (v6121 ? v6140 : v6097);
                                                    float v6147 = (v6116 ? v6146 : v6145);
                                                    float v6148 = (v6115 ? v6145 : v6147);
                                                    uint v6149 = (v6135 >> (v5181 & 31u));
                                                    float4 v6150 = _ht_5801.SampleLevel(s2, float3(v6129, v6130, v6136), 0.0f);
                                                    float v6151 = v6150.x;
                                                    float v6152 = mad(v6134, v6144, 0.5f);
                                                    float v6153 = mad(v6134, v6148, 0.5f);
                                                    float v6154 = (float)(v6149);
                                                    float4 v6155 = _ht_5801.SampleLevel(s2, float3(v6152, v6153, v6154), 0.0f);
                                                    float v6156 = v6155.x;
                                                    float v6157 = mad(v4858, v5571, v5564);
                                                    float v6158 = mad(asfloat(0xBD100000u), v6157, v4875);
                                                    float v6159 = mad(asfloat(0xBDC80000u), v6157, v4875);
                                                    float v6160 = mad(asfloat(0xBE440000u), v6157, v4875);
                                                    float v6161 = mad(asfloat(0xBEA20000u), v6157, v4875);
                                                    float v6162 = mad(asfloat(0xBF290000u), v6157, v4875);
                                                    float v6163 = mad(asfloat(0xBF610000u), v6157, v4875);
                                                    bool v6164 = (v6158 > v5805);
                                                    v6165 = (v6164 & v1695);
                                                    bool v6166 = (v6159 > v5920);
                                                    bool v6167 = (v6160 > v5923);
                                                    v6168 = (v6166 & v1695);
                                                    float v6169 = mad(asfloat(0xBEF20000u), v6157, v4875);
                                                    float v6170 = (v6168 ? asfloat(0x3F670000u) : 0.0f);
                                                    float v6171 = (v6165 ? asfloat(0x3F770000u) : 0.0f);
                                                    float v6172 = (v6170 + v6171);
                                                    bool v6173 = (v6161 > v6031);
                                                    v6174 = (v6167 & v1695);
                                                    v6175 = (v6173 & v1695);
                                                    float v6176 = (v6174 ? asfloat(0x3F4F0000u) : 0.0f);
                                                    float v6177 = (v6172 + v6176);
                                                    bool v6178 = (v6169 > v6040);
                                                    float v6179 = (v6171 * v5805);
                                                    float v6180 = (v6175 ? asfloat(0x3F2F0000u) : 0.0f);
                                                    float v6181 = (v6177 + v6180);
                                                    float v6182 = mad(v6170, v5920, v6179);
                                                    float v6183 = mad(asfloat(0xBF908000u), v6157, v4875);
                                                    float v6184 = mad(v6176, v5923, v6182);
                                                    uint v6185 = (v6165 ? 1u : 0u);
                                                    float v6186 = mad(v6180, v6031, v6184);
                                                    bool v6187 = (v6162 > v6138);
                                                    v6188 = (v6178 & v1695);
                                                    bool v6189 = (v6163 > v6151);
                                                    bool v6190 = (v6187 & v1695);
                                                    float v6191 = (v6188 ? asfloat(0x3F070000u) : 0.0f);
                                                    float v6192 = (v6181 + v6191);
                                                    float v6193 = mad(v6191, v6040, v6186);
                                                    uint v6194 = (v6175 ? 0u : 8u);
                                                    bool v6195 = (v6189 & v1695);
                                                    float v6196 = (v6190 ? asfloat(0x3EAE0000u) : 0.0f);
                                                    float v6197 = (v6192 + v6196);
                                                    float v6198 = mad(v6196, v6138, v6193);
                                                    bool v6199 = (v6183 > v6156);
                                                    uint v6200 = (v6168 ? 0u : 2u);
                                                    uint v6201 = (v6188 ? 0u : 16u);
                                                    float v6202 = (v6195 ? asfloat(0x3DF80000u) : 0.0f);
                                                    float v6203 = (v6197 + v6202);
                                                    float v6204 = mad(v6202, v6151, v6198);
                                                    bool v6205 = (v6199 & v1695);
                                                    uint v6206 = (v6200 | v6185);
                                                    uint v6207 = (v6174 ? 0u : 4u);
                                                    v6208 = (v6190 ? 0u : 32u);
                                                    float v6209 = (v6205 ? asfloat(0xBE040000u) : 0.0f);
                                                    float v6210 = (v6203 + v6209);
                                                    float v6211 = mad(v6209, v6156, v6204);
                                                    uint v6212 = (v6206 | v6207);
                                                    uint v6213 = (v6212 | v6194);
                                                    float v6214 = max(asfloat(0x3727C5ACu), v6210);
                                                    bool v6215 = (0.0f < v6210);
                                                    bool v6216 = (0.0f > v6210);
                                                    bool v6217 = (v6215 | v6216);
                                                    float v6218 = rcp(v6214);
                                                    uint v6219 = (v6213 | v6201);
                                                    v6220 = (v6219 | v6208);
                                                    uint v6221 = (v6195 ? 0u : 64u);
                                                    v6222 = (v6220 | v6221);
                                                    uint v6223 = (v6205 ? 0u : 128u);
                                                    float v6224 = (v6211 * v6218);
                                                    float v6225 = -(v6211);
                                                    float v6226 = mad(v6225, v6218, v4875);
                                                    v6227 = (v6222 | v6223);
                                                    float v6228 = max(asfloat(0x38D1B717u), v6224);
                                                    float v6229 = (v6226 * v5534);
                                                    bool v6230 = (1u == v6227);
                                                    float v6231 = rcp(v6228);
                                                    bool v6232 = (v6217 & v1695);
                                                    bool v6233 = (v6230 ? false : v1695);
                                                    uint v6234 = WaveActiveCountBits(v6233);
                                                    bool v6235 = (v6234 != 0u);
                                                    float v6236 = (v6232 ? v6229 : 0.0f);
                                                    v6237 = (v6236 * v6231);
                                                    v6238 = (v6235 != true);
                                                    v6239 = (v6237 <= v6071);
                                                    bool v6240 = (v6239 | v6238);
                                                    if (v6240)
                                                    {
                                                        v6302 = 0.0f;
                                                    }
                                                    else
                                                    {
                                                        float v6242 = rcp(v5571);
                                                        uint v6243 = Ubfe(1u, 5u, v6220);
                                                        uint v6244 = Ubfe(1u, 6u, v6222);
                                                        uint v6245 = Ubfe(1u, 7u, v6227);
                                                        float v6246 = (v6237 * v6242);
                                                        bool v6247 = (v6237 == 0.0f);
                                                        float v6248 = (v6247 ? 0.0f : v6246);
                                                        float v6249 = saturate(v6248);
                                                        float v6250 = max(asfloat(0x3D000000u), v6249);
                                                        float v6251 = (v6250 * v6250);
                                                        float v6252 = min(asfloat(0x3AA20000u), v6251);
                                                        float v6253 = min(asfloat(0x3C1C4000u), v6251);
                                                        float v6254 = min(asfloat(0x3D161000u), v6251);
                                                        float v6255 = min(asfloat(0x3DCD0800u), v6251);
                                                        float v6256 = (asfloat(0xBA800000u) + v6252);
                                                        float v6257 = saturate(v6256);
                                                        float v6258 = (asfloat(0xBAA20000u) + v6253);
                                                        float v6259 = saturate(v6258);
                                                        float v6260 = (asfloat(0xBC1C4000u) + v6254);
                                                        float v6261 = saturate(v6260);
                                                        float v6262 = (asfloat(0xBD161000u) + v6255);
                                                        float v6263 = saturate(v6262);
                                                        bool v6264 = (1u == v6243);
                                                        float v6265 = (v6165 ? 0.0f : v6257);
                                                        float v6266 = mad(asfloat(0x39AAAAABu), v5540, v6265);
                                                        float v6267 = min(asfloat(0x3E64C400u), v6251);
                                                        float v6268 = (v6168 ? 0.0f : v6259);
                                                        float v6269 = (v6266 + v6268);
                                                        float v6270 = min(asfloat(0x3EDF2200u), v6251);
                                                        float v6271 = (asfloat(0xBDCD0800u) + v6267);
                                                        float v6272 = saturate(v6271);
                                                        float v6273 = (v6174 ? 0.0f : v6261);
                                                        float v6274 = (v6269 + v6273);
                                                        float v6275 = min(asfloat(0x3F45C100u), v6251);
                                                        float v6276 = (asfloat(0xBE64C400u) + v6270);
                                                        float v6277 = saturate(v6276);
                                                        float v6278 = (v6175 ? 0.0f : v6263);
                                                        float v6279 = (v6274 + v6278);
                                                        float v6280 = (asfloat(0xBEDF2200u) + v6275);
                                                        float v6281 = saturate(v6280);
                                                        bool v6282 = (v6264 & v1695);
                                                        bool v6283 = (1u == v6244);
                                                        float v6284 = min(asfloat(0x3FA32080u), v6251);
                                                        float v6285 = (v6188 ? 0.0f : v6272);
                                                        float v6286 = (v6279 + v6285);
                                                        float v6287 = rcp(v6251);
                                                        bool v6288 = (v6283 & v1695);
                                                        bool v6289 = (1u == v6245);
                                                        float v6290 = (v6282 ? v6277 : 0.0f);
                                                        float v6291 = (v6286 + v6290);
                                                        float v6292 = (asfloat(0xBF45C100u) + v6284);
                                                        float v6293 = saturate(v6292);
                                                        float v6294 = (v6288 ? v6281 : 0.0f);
                                                        float v6295 = (v6291 + v6294);
                                                        bool v6296 = (v6289 & v1695);
                                                        float v6297 = (v6296 ? v6293 : 0.0f);
                                                        float v6298 = (v6295 + v6297);
                                                        float v6299 = (v6298 * v6287);
                                                        v6302 = v6299;
                                                    }
                                                    bool v6303 = (v6238 & v1695);
                                                    bool v6304 = (v6239 ? v1695 : v6303);
                                                    uint v6305 = (v6304 ? 1u : 0u);
                                                    float v6306 = (v6304 ? v5541 : v6302);
                                                    uint v6307 = (1u ^ v6305);
                                                    v7434 = v6306;
                                                    v7435 = v6307;
                                                    v7436 = v6208;
                                                    _go_7433 = true;
                                                }
                                                else
                                                {
                                                    v7434 = v5541;
                                                    v7435 = 0u;
                                                    v7436 = v5176;
                                                    _go_7433 = true;
                                                }
                                            }
                                        }
                                    }
                                    else
                                    {
                                        uint v4882 = asuint(v4877);
                                        uint v4883 = asuint(v4879);
                                        float v4884 = abs(v4873);
                                        float v4885 = abs(v4879);
                                        bool v4886 = (v4884 < v4885);
                                        float v4887 = abs(v4877);
                                        bool v4888 = (v4884 < v4887);
                                        v4889 = (2147483647u & v4883);
                                        v4890 = (2147483647u & v4882);
                                        v4891 = (v4888 | v4886);
                                        bool v4892 = (v4891 != true);
                                        if (v4892)
                                        {
                                            v4931 = v4889;
                                            v4932 = v4890;
                                        }
                                        else
                                        {
                                            uint v4894 = asuint(v4873);
                                            uint v4895 = asuint(v4877);
                                            uint v4896 = asuint(v4879);
                                            uint v4897 = (2147483647u & v4894);
                                            float v4898 = asfloat(v4890);
                                            float v4899 = asfloat(v4889);
                                            bool v4900 = (v4898 < v4899);
                                            float v4901 = asfloat(v4897);
                                            bool v4902 = (v4898 < v4901);
                                            bool v4903 = (v4902 | v4900);
                                            uint v4904 = (2147483648u & v4896);
                                            uint v4905 = (1065353216u | v4904);
                                            bool v4906 = (0.0f < v4879);
                                            bool v4907 = (0.0f > v4879);
                                            bool v4908 = (v4906 | v4907);
                                            bool v4909 = (v4900 & v1695);
                                            bool v4910 = (v4902 ? v1695 : v4909);
                                            bool v4911 = (v4908 & v4910);
                                            uint v4912 = (v4911 ? v4905 : 0u);
                                            float v4913 = asfloat(v4912);
                                            float v4914 = (0.0f - v4913);
                                            uint v4915 = asuint(v4914);
                                            uint v4916 = (2147483648u & v4895);
                                            uint v4917 = (1065353216u | v4916);
                                            bool v4918 = (0.0f < v4877);
                                            bool v4919 = (0.0f > v4877);
                                            bool v4920 = (v4918 | v4919);
                                            uint v4921 = (v4903 ? v4915 : 0u);
                                            bool v4922 = (v4920 & v1695);
                                            uint v4923 = (v4922 ? v4917 : 0u);
                                            uint v4924 = (v4903 ? 0u : v4923);
                                            float v4925 = asfloat(v4924);
                                            float v4926 = (0.0f - v4925);
                                            float v4927 = (v4903 ? v4925 : v4926);
                                            uint v4928 = asuint(v4927);
                                            v4931 = v4928;
                                            v4932 = v4921;
                                        }
                                        uint v4933 = asuint(v4873);
                                        uint v4934 = (2147483648u & v4933);
                                        uint v4935 = (1065353216u | v4934);
                                        bool v4936 = (0.0f < v4873);
                                        bool v4937 = (0.0f > v4873);
                                        bool v4938 = (v4936 | v4937);
                                        uint v4939 = (v4891 ? v4932 : 0u);
                                        bool v4940 = (v4938 & v1695);
                                        uint v4941 = (v4940 ? v4935 : 0u);
                                        uint v4942 = (v4891 ? v4931 : v4941);
                                        float v4943 = asfloat(v4942);
                                        float v4944 = (0.0f - v4943);
                                        float v4945 = (v4891 ? v4943 : v4944);
                                        float v4946 = asfloat(v4939);
                                        float v4947 = (v4946 * v4877);
                                        float v4948 = (v4946 * v4879);
                                        bool v4949 = (v4865 & v1695);
                                        uint v4950 = (v4949 ? 1u : 0u);
                                        float v4951 = -(v4948);
                                        float v4952 = mad(v4945, v4873, v4951);
                                        float v4953 = (v4877 * v4945);
                                        float v4954 = (v4952 * v4952);
                                        float v4955 = mad(v4947, v4947, v4954);
                                        float v4956 = mad(v4953, v4953, v4955);
                                        float v4957 = max(v4956, asfloat(0x00800000u));
                                        float v4958 = rsqrt(v4957);
                                        float v4959 = (v4952 * v4958);
                                        float v4960 = (v4958 * v4947);
                                        float v4961 = -(v4953);
                                        float v4962 = (v4958 * v4961);
                                        float v4963 = (v4959 * v4879);
                                        float v4964 = -(v4963);
                                        float v4965 = mad(v4960, v4877, v4964);
                                        float v4966 = (v4960 * v4873);
                                        float v4967 = -(v4966);
                                        float v4968 = mad(v4962, v4879, v4967);
                                        float v4969 = (v4962 * v4877);
                                        float v4970 = -(v4969);
                                        float v4971 = mad(v4959, v4873, v4970);
                                        float v4972 = abs(v4682);
                                        float v4973 = (asfloat(0x3FCCCCCDu) * v4972);
                                        float v4974 = (v4973 * v4753);
                                        float v4975 = (v4973 * v4754);
                                        float v4976 = (v4974 * v4974);
                                        float v4977 = mad(v4975, v4968, v4877);
                                        float v4978 = mad(v4975, v4965, v4873);
                                        float v4979 = -(v4975);
                                        float v4980 = mad(v4979, v4968, v4877);
                                        float v4981 = mad(v4979, v4965, v4873);
                                        float v4982 = mad(v4975, v4975, v4976);
                                        float v4983 = mad(v4974, v4959, v4977);
                                        float v4984 = mad(v4974, v4962, v4978);
                                        float v4985 = -(v4974);
                                        float v4986 = mad(v4985, v4959, v4980);
                                        float v4987 = mad(v4985, v4962, v4981);
                                        float v4988 = sqrt(v4982);
                                        float v4989 = (v4988 * v4771);
                                        float v4990 = mad(v4975, v4971, v4879);
                                        float v4991 = mad(v4979, v4971, v4879);
                                        float v4992 = mad(0.5f, v4989, v4875);
                                        float v4993 = mad(v4974, v4960, v4990);
                                        float v4994 = mad(v4985, v4960, v4991);
                                        float v4995 = abs(v4993);
                                        float v4996 = abs(v4983);
                                        float v4997 = abs(v4984);
                                        bool v4998 = (v4997 >= v4995);
                                        bool v4999 = (v4997 >= v4996);
                                        bool v5000 = (v4998 & v4999);
                                        bool v5001 = (v4996 >= v4995);
                                        bool v5002 = (v4984 < 0.0f);
                                        bool v5003 = (v4983 < 0.0f);
                                        bool v5004 = (v4993 < 0.0f);
                                        float v5005 = (v5002 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5006 = (v5003 ? asfloat(0x40400000u) : 2.0f);
                                        float v5007 = (v5004 ? 1.0f : 0.0f);
                                        float v5008 = (v5001 ? v5006 : v5007);
                                        float v5009 = (v5000 ? v5005 : v5008);
                                        float v5010 = abs(v4994);
                                        float v5011 = abs(v4986);
                                        float v5012 = abs(v4987);
                                        bool v5013 = (v5012 >= v5010);
                                        bool v5014 = (v5012 >= v5011);
                                        bool v5015 = (v5013 & v5014);
                                        bool v5016 = (v5011 >= v5010);
                                        bool v5017 = (v4987 < 0.0f);
                                        bool v5018 = (v4986 < 0.0f);
                                        bool v5019 = (v4994 < 0.0f);
                                        float v5020 = (v5017 ? asfloat(0x40A00000u) : asfloat(0x40800000u));
                                        float v5021 = (v5018 ? asfloat(0x40400000u) : 2.0f);
                                        float v5022 = (v5019 ? 1.0f : 0.0f);
                                        float v5023 = (v5016 ? v5021 : v5022);
                                        float v5024 = (v5015 ? v5020 : v5023);
                                        float v5025 = (v5001 ? v4983 : v4993);
                                        float v5026 = (v5000 ? v4984 : v5025);
                                        float v5027 = (v5026 * 2.0f);
                                        float v5028 = -(v4983);
                                        float v5029 = -(v4984);
                                        float v5030 = (v5003 ? v5029 : v4984);
                                        float v5031 = (v5001 ? v5030 : v5028);
                                        float v5032 = (v5000 ? v5028 : v5031);
                                        float v5033 = -(v4993);
                                        float v5034 = (v5002 ? v5033 : v4993);
                                        float v5035 = (v5004 ? v4984 : v5029);
                                        float v5036 = (v5001 ? v4993 : v5035);
                                        float v5037 = (v5000 ? v5034 : v5036);
                                        uint v5038 = (uint)(v5009);
                                        uint v5039 = (uint)(v5024);
                                        float v5040 = abs(v5027);
                                        float v5041 = rcp(v5040);
                                        float v5042 = -(v4986);
                                        float v5043 = -(v4987);
                                        float v5044 = (v5018 ? v5043 : v4987);
                                        float v5045 = (v5016 ? v5044 : v5042);
                                        float v5046 = (v5015 ? v5042 : v5045);
                                        uint v5047 = (v5038 >> (v4950 & 31u));
                                        uint v5048 = (v5039 >> (v4950 & 31u));
                                        float v5049 = (v5016 ? v4986 : v4994);
                                        float v5050 = (v5015 ? v4987 : v5049);
                                        float v5051 = (v5050 * 2.0f);
                                        float v5052 = -(v4994);
                                        float v5053 = (v5017 ? v5052 : v4994);
                                        float v5054 = (v5019 ? v4987 : v5043);
                                        float v5055 = (v5016 ? v4994 : v5054);
                                        float v5056 = (v5015 ? v5053 : v5055);
                                        float v5057 = (float)(v5047);
                                        float v5058 = (float)(v5048);
                                        float v5059 = abs(v5051);
                                        float v5060 = rcp(v5059);
                                        float v5061 = mad(v5041, v5037, 0.5f);
                                        float v5062 = mad(v5041, v5032, 0.5f);
                                        uint v5063 = (v4863 & 134217727u);
                                        Texture2DArray<float4> _ht_5065 = ResourceDescriptorHeap[v5063];
                                        float4 v5068 = float4(_ht_5065.SampleCmpLevelZero(s1, float3(v5061, v5062, v5057), v4992), 0.0f, 0.0f, 0.0f);
                                        float v5069 = v5068.x;
                                        float v5070 = mad(v5060, v5056, 0.5f);
                                        float v5071 = mad(v5060, v5046, 0.5f);
                                        float4 v5072 = float4(_ht_5065.SampleCmpLevelZero(s1, float3(v5070, v5071, v5058), v4992), 0.0f, 0.0f, 0.0f);
                                        float v5073 = v5072.x;
                                        v7093 = v5069;
                                        v7094 = v4950;
                                        v7095 = v5073;
                                        _go_7092 = true;
                                    }
                                }
                                if (_go_7092)
                                {
                                    v7446 = v7093;
                                    v7447 = 0u;
                                    v7448 = v7094;
                                    v7449 = v7095;
                                }
                                if (_go_7418)
                                {
                                    float v7423 = (v7421 * v7420);
                                    v7426 = v7419;
                                    v7427 = v7423;
                                    v7428 = v7422;
                                    v7429 = false;
                                    _go_7425 = true;
                                }
                                if (_go_7425)
                                {
                                    uint v7430 = (v7429 ? 1u : 0u);
                                    float v7431 = (v7429 ? v7426 : v7427);
                                    uint v7432 = (1u ^ v7430);
                                    v7434 = v7431;
                                    v7435 = v7432;
                                    v7436 = v7428;
                                    _go_7433 = true;
                                }
                                if (_go_7433)
                                {
                                    v7441 = v7434;
                                    v7442 = v7435;
                                    v7443 = v7436;
                                    v7444 = v7434;
                                    _go_7440 = true;
                                }
                                if (_go_7440)
                                {
                                    v7446 = v7441;
                                    v7447 = v7442;
                                    v7448 = v7443;
                                    v7449 = v7444;
                                }
                                float v7450 = (v4617 - v7446);
                                float v7451 = (v4618 - v7449);
                                float v7452 = mad(v7450, v4619, v7446);
                                float v7453 = mad(v7451, v4619, v7449);
                                bool v7454 = (asfloat(0x3D000000u) > v7452);
                                bool v7455 = (v7454 & v1695);
                                uint v7456 = (v7455 ? 1u : 0u);
                                v7459 = v7456;
                                v7460 = v7452;
                                v7461 = v7447;
                                v7462 = v7448;
                                v7463 = v7453;
                            }
                            bool v7464 = (0u == v7459);
                            bool v7465 = (v7464 != true);
                            if (v7465)
                            {
                                v8096 = 1.0f;
                                v8097 = 1.0f;
                                v8098 = v7462;
                            }
                            else
                            {
                                uint v7467 = (v1252 << (9u & 31u));
                                uint v7468 = (v7467 + 20u);
                                uint v7469 = (v27 >> (26u & 31u));
                                uint v7470 = (v7469 & 12u);
                                uint v7471 = (v7468 + v7470);
                                uint v7472 = min(v7471, 2147483584u);
                                float4 v7473 = float4(t1.Load<float2>(v7472), 0.0f, 0.0f);
                                v7474 = v7473.x;
                                float v7475 = v7473.y;
                                v7476 = asuint(v7475);
                                uint v7477 = (v7476 & 65536u);
                                bool v7478 = (v7477 == 0u);
                                if (v7478)
                                {
                                    v8096 = 1.0f;
                                    v8097 = 1.0f;
                                    v8098 = v7462;
                                }
                                else
                                {
                                    uint v7480 = (v1252 << (9u & 31u));
                                    uint v7481 = asuint((int)(v117));
                                    uint v7482 = asuint((int)(v116));
                                    uint v7483 = (63u & v7481);
                                    uint v7484 = (63u & v7482);
                                    uint v7485 = (v27 & 12u);
                                    uint v7486 = (1520u + v7485);
                                    float4 v7487 = float4(t129.Load<float>(v7486), 0.0f, 0.0f, 0.0f);
                                    float v7488 = v7487.x;
                                    v7489 = asuint(v7488);
                                    float4 v7490 = t7.Load(int4(asint(v7483), asint(v7484), 0, 0));
                                    float v7491 = v7490.x;
                                    uint v7492 = (v7480 + 96u);
                                    uint v7493 = (v27 >> (26u & 31u));
                                    uint v7494 = (v7493 & 12u);
                                    uint v7495 = (v7492 + v7494);
                                    uint v7496 = min(v7495, 2147483584u);
                                    float4 v7497 = float4(t1.Load<float>(v7496), 0.0f, 0.0f, 0.0f);
                                    v7498 = v7497.x;
                                    uint v7499 = (v27 & 3u);
                                    uint v7500 = (v7499 << (2u & 31u));
                                    uint v7501 = (76u + v7500);
                                    float4 v7502 = float4(t128.Load<float2>(v7501), 0.0f, 0.0f);
                                    v7503 = v7502.x;
                                    v7504 = v7502.y;
                                    uint v7505 = (v7489 & 63u);
                                    float v7506 = (float)(v7505);
                                    uint v7507 = (v7476 & 3221225472u);
                                    bool v7508 = (v7507 != 2147483648u);
                                    float v7509 = mad(asfloat(0x3F1E377Au), v7506, v7491);
                                    float v7510 = frac(v7509);
                                    bool v7511 = (v7510 >= 1.0f);
                                    v7512 = (v7511 ? asfloat(0x3F7FFFFFu) : v7510);
                                    if (v7508)
                                    {
                                        v7562 = v1483;
                                        v7563 = v1485;
                                        v7564 = v1484;
                                        v7565 = v1300;
                                        v7566 = v1301;
                                        v7567 = v1302;
                                    }
                                    else
                                    {
                                        uint v7514 = (v1252 << (9u & 31u));
                                        uint v7515 = asuint(v7474);
                                        uint v7516 = (v7515 >> (16u & 31u));
                                        float v7517 = f16tof32(v7516);
                                        float v7518 = (v7517 * v7517);
                                        float v7519 = asfloat(v1316);
                                        float v7520 = (v7519 * -0.5f);
                                        float v7521 = f16tof32(v7515);
                                        float v7522 = mad(v7521, v7521, v7518);
                                        float v7523 = f16tof32(v7476);
                                        float v7524 = mad(v7523, v7523, v7522);
                                        float v7525 = max(v7524, asfloat(0x00800000u));
                                        float v7526 = rsqrt(v7525);
                                        uint v7527 = (v27 >> (26u & 31u));
                                        uint v7528 = (v7527 & 12u);
                                        uint v7529 = (v7514 + v7528);
                                        uint v7530 = min(v7529, 2147483584u);
                                        float4 v7531 = float4(t1.Load<float3>(v7530), 0.0f);
                                        float v7532 = v7531.x;
                                        float v7533 = v7531.y;
                                        float v7534 = v7531.z;
                                        float v7535 = (v7526 * v7517);
                                        float v7536 = (v7526 * v7521);
                                        float v7537 = (v7526 * v7523);
                                        float v7538 = (v380 - v7533);
                                        float v7539 = (v378 - v7532);
                                        float v7540 = (v379 - v7534);
                                        float v7541 = (v7538 * v7535);
                                        float v7542 = mad(v7539, v7536, v7541);
                                        float v7543 = (v7519 * 0.5f);
                                        float v7544 = mad(v7540, v7537, v7542);
                                        float v7545 = min(v7544, v7520);
                                        float v7546 = max(v7544, v7520);
                                        float v7547 = min(v7546, v7543);
                                        float v7548 = max(v7545, v7547);
                                        float v7549 = mad(v7548, v7535, v1300);
                                        float v7550 = mad(v7548, v7536, v1301);
                                        float v7551 = mad(v7548, v7537, v1302);
                                        float v7552 = (v7549 * v7549);
                                        float v7553 = mad(v7550, v7550, v7552);
                                        float v7554 = mad(v7551, v7551, v7553);
                                        float v7555 = max(v7554, asfloat(0x00800000u));
                                        float v7556 = rsqrt(v7555);
                                        float v7557 = (v7550 * v7556);
                                        float v7558 = (v7549 * v7556);
                                        float v7559 = (v7551 * v7556);
                                        v7562 = v7559;
                                        v7563 = v7557;
                                        v7564 = v7558;
                                        v7565 = v7549;
                                        v7566 = v7550;
                                        v7567 = v7551;
                                    }
                                    float v7568 = mad(v7512, 0.5f, 0.5f);
                                    uint v7569 = (v27 & 3u);
                                    uint v7570 = (v7569 << (2u & 31u));
                                    uint v7571 = (260u + v7570);
                                    float4 v7572 = float4(t128.Load<float>(v7571), 0.0f, 0.0f, 0.0f);
                                    float v7573 = v7572.x;
                                    float v7574 = (v7573 * v7568);
                                    float v7575 = mad(v1228, v7574, v378);
                                    float v7576 = mad(v1229, v7574, v380);
                                    float v7577 = mad(v1230, v7574, v379);
                                    bool v7578 = (v1139 & v1138);
                                    bool v7579 = (v1154 & v7578);
                                    bool v7580 = (v1157 | v7579);
                                    float v7581 = (v456 * v1132);
                                    float v7582 = mad(asfloat(0x3BA3D70Au), v7512, asfloat(0x3BA3D70Au));
                                    float v7583 = mad(v453, v1155, v7581);
                                    float v7584 = mad(v459, v1133, v7583);
                                    float v7585 = (v7584 * v7584);
                                    float v7586 = -(v7585);
                                    float v7587 = mad(v7586, v7585, 1.0f);
                                    float v7588 = saturate(v7587);
                                    float v7589 = (v7588 * v7582);
                                    float v7590 = mad(v7589, v1155, v7575);
                                    v7591 = (v7580 ? v7590 : v7575);
                                    float v7592 = mad(v7589, v1132, v7576);
                                    v7593 = (v7580 ? v7592 : v7576);
                                    float v7594 = mad(v7589, v1133, v7577);
                                    v7595 = (v7580 ? v7594 : v7577);
                                    if (v1740)
                                    {
                                        v7621 = 0.0f;
                                    }
                                    else
                                    {
                                        uint v7597 = (v236 * 48u);
                                        uint v7598 = (v7597 + 12u);
                                        uint v7599 = (v27 >> (20u & 31u));
                                        uint v7600 = (v7599 & 12u);
                                        uint v7601 = (2147483584u - v7600);
                                        uint v7602 = min(v7598, v7601);
                                        uint v7603 = (v7602 + v7600);
                                        float4 v7604 = float4(t4.Load<float>(v7603), 0.0f, 0.0f, 0.0f);
                                        float v7605 = v7604.x;
                                        uint v7606 = asuint(v7605);
                                        uint v7607 = (v7606 >> (16u & 31u));
                                        uint v7608 = (v7607 << (5u & 31u));
                                        uint v7609 = (v7608 + 24u);
                                        uint v7610 = (v27 >> (22u & 31u));
                                        uint v7611 = (v7610 & 12u);
                                        uint v7612 = (v7609 + v7611);
                                        float4 v7613 = float4(t3.Load<float>(v7612), 0.0f, 0.0f, 0.0f);
                                        float v7614 = v7613.x;
                                        uint v7615 = asuint(v7614);
                                        uint v7616 = (v7615 >> (24u & 31u));
                                        float v7617 = (float)(v7616);
                                        float v7618 = (asfloat(0x3B808081u) * v7617);
                                        v7621 = v7618;
                                    }
                                    uint v7622 = (v1252 << (9u & 31u));
                                    uint v7623 = asuint(v7498);
                                    uint v7624 = (v7623 >> (24u & 31u));
                                    float v7625 = (float)(v7624);
                                    v7626 = mad(asfloat(0xBB808081u), v7625, 1.0f);
                                    float v7627 = (v7566 * v7566);
                                    v7628 = mad(v7621, v1133, v7595);
                                    float v7629 = mad(v7565, v7565, v7627);
                                    v7630 = mad(v7621, v1132, v7593);
                                    v7631 = mad(v7621, v1155, v7591);
                                    v7632 = mad(v7567, v7567, v7629);
                                    float v7633 = sqrt(v7632);
                                    uint v7634 = (v27 & 3u);
                                    uint v7635 = (v7634 << (2u & 31u));
                                    uint v7636 = (240u + v7635);
                                    float4 v7637 = float4(t128.Load<float>(v7636), 0.0f, 0.0f, 0.0f);
                                    v7638 = v7637.x;
                                    uint v7639 = (276u + v7635);
                                    float4 v7640 = float4(t128.Load<float2>(v7639), 0.0f, 0.0f);
                                    float v7641 = v7640.x;
                                    float v7642 = v7640.y;
                                    bool v7643 = (v450 & v183);
                                    bool v7644 = (v1166 ? v450 : v7643);
                                    bool v7645 = (v1695 & v7644);
                                    v7646 = WaveActiveCountBits(v7645);
                                    uint v7647 = (v7622 + 16u);
                                    uint v7648 = (v27 >> (26u & 31u));
                                    uint v7649 = (v7648 & 12u);
                                    uint v7650 = (v7647 + v7649);
                                    uint v7651 = min(v7650, 2147483584u);
                                    float4 v7652 = float4(t1.Load<float>(v7651), 0.0f, 0.0f, 0.0f);
                                    float v7653 = v7652.x;
                                    uint v7654 = asuint(v7653);
                                    uint v7655 = (v1262 >> (17u & 31u));
                                    float v7656 = f16tof32(v7655);
                                    float v7657 = -(v7656);
                                    v7658 = (v7633 + v7657);
                                    float v7659 = (v1165 ? asfloat(0x41A00000u) : 1.0f);
                                    float v7660 = -(v7642);
                                    float v7661 = mad(v7659, v7660, v7641);
                                    float v7662 = (v7642 * v7659);
                                    uint v7663 = (v7654 & 261632u);
                                    v7664 = mad(v7661, v7626, v7662);
                                    bool v7665 = (v7663 == 261632u);
                                    if (v7665)
                                    {
                                        float v7671 = (v7638 * v372);
                                        uint v7672 = (v27 & 3u);
                                        uint v7673 = (v7672 << (2u & 31u));
                                        uint v7674 = (244u + v7673);
                                        float4 v7675 = float4(t128.Load<float>(v7674), 0.0f, 0.0f, 0.0f);
                                        float v7676 = v7675.x;
                                        float v7677 = min(v7671, 0.0f);
                                        float v7678 = max(v7671, 0.0f);
                                        float v7679 = min(v7678, v7676);
                                        float v7680 = max(v7677, v7679);
                                        v7682 = v7680;
                                    }
                                    else
                                    {
                                        float v7667 = (asfloat(0x3FC00000u) - v7638);
                                        float v7668 = mad(asfloat(0x40900000u), v1178, v7667);
                                        float v7669 = mad(v7668, v7626, v7638);
                                        v7682 = v7669;
                                    }
                                    v7683 = max(0.0f, v7658);
                                    bool v7684 = (0.0f < v7683);
                                    bool v7685 = (v7684 != true);
                                    if (v7685)
                                    {
                                        v8090 = 1.0f;
                                        v8091 = 1.0f;
                                        v8092 = v7462;
                                    }
                                    else
                                    {
                                        float v7687 = (v7504 * v116);
                                        float v7688 = (v7503 * v117);
                                        bool v7689 = (v7646 != 0u);
                                        float v7690 = max(v7632, asfloat(0x00800000u));
                                        float v7691 = rsqrt(v7690);
                                        float v7692 = min(v7682, v7683);
                                        uint v7693 = (v7489 + 1u);
                                        uint v7694 = (v7693 & 63u);
                                        float v7695 = (float)(v7694);
                                        float v7696 = (v1132 * v7564);
                                        float v7697 = (v7691 * v7566);
                                        float v7698 = (v7691 * v7565);
                                        float v7699 = (v7691 * v7567);
                                        float v7700 = mad(asfloat(0x40B2D2D8u), v7695, v116);
                                        float v7701 = mad(asfloat(0x40B2D2D8u), v7695, v117);
                                        float v7702 = mad(v7697, v7692, v7631);
                                        float v7703 = mad(v7698, v7692, v7630);
                                        float v7704 = mad(v7699, v7692, v7628);
                                        bool v7705 = (v7689 & v1695);
                                        uint v7706 = (v7705 ? v1162 : v1161);
                                        uint4 v7707 = cb129[22u];
                                        uint v7708 = v7707.x;
                                        uint v7709 = v7707.y;
                                        uint v7710 = v7707.z;
                                        uint v7711 = v7707.w;
                                        uint4 v7712 = cb129[23u];
                                        uint v7713 = v7712.x;
                                        uint v7714 = v7712.y;
                                        uint v7715 = v7712.z;
                                        uint v7716 = v7712.w;
                                        uint4 v7717 = cb129[24u];
                                        uint v7718 = v7717.x;
                                        uint v7719 = v7717.y;
                                        uint v7720 = v7717.z;
                                        uint v7721 = v7717.w;
                                        uint4 v7722 = cb129[25u];
                                        uint v7723 = v7722.x;
                                        uint v7724 = v7722.y;
                                        uint v7725 = v7722.z;
                                        uint v7726 = v7722.w;
                                        float v7727 = mad(v1155, v7563, v7696);
                                        uint v7728 = WaveReadLaneFirst(v7706);
                                        float v7729 = mad(v1133, v7562, v7727);
                                        float v7730 = max(0.0f, v7729);
                                        float v7731 = (asfloat(0x41A00000u) * v7730);
                                        float v7732 = saturate(v7731);
                                        float v7733 = asfloat(v7711);
                                        float v7734 = (v7733 * v7702);
                                        float v7735 = asfloat(v7709);
                                        float v7736 = (v7735 * v7702);
                                        float v7737 = asfloat(v7708);
                                        float v7738 = (v7737 * v7702);
                                        uint v7739 = (v27 & 3u);
                                        uint v7740 = (v7739 << (2u & 31u));
                                        uint v7741 = (68u + v7740);
                                        float4 v7742 = float4(t128.Load<float2>(v7741), 0.0f, 0.0f);
                                        float v7743 = v7742.x;
                                        float v7744 = v7742.y;
                                        float v7745 = (v7733 * v7631);
                                        float v7746 = asfloat(v7716);
                                        float v7747 = mad(v7746, v7703, v7734);
                                        float v7748 = asfloat(v7714);
                                        float v7749 = mad(v7748, v7703, v7736);
                                        float v7750 = asfloat(v7713);
                                        float v7751 = mad(v7750, v7703, v7738);
                                        float v7752 = asfloat(v7710);
                                        float v7753 = (v7752 * v7702);
                                        float v7754 = mad(v7746, v7630, v7745);
                                        float v7755 = asfloat(v7721);
                                        float v7756 = mad(v7755, v7704, v7747);
                                        float v7757 = asfloat(v7719);
                                        float v7758 = mad(v7757, v7704, v7749);
                                        float v7759 = asfloat(v7718);
                                        float v7760 = mad(v7759, v7704, v7751);
                                        float v7761 = asfloat(v7715);
                                        float v7762 = mad(v7761, v7703, v7753);
                                        float v7763 = (v7752 * v7631);
                                        float v7764 = asfloat(v7726);
                                        float v7765 = (v7764 + v7756);
                                        float v7766 = asfloat(v7724);
                                        float v7767 = -(v7766);
                                        float v7768 = (v7767 - v7758);
                                        float v7769 = asfloat(v7723);
                                        float v7770 = (v7769 + v7760);
                                        float v7771 = mad(v7755, v7628, v7754);
                                        float v7772 = mad(v7761, v7630, v7763);
                                        float v7773 = rcp(v7765);
                                        float v7774 = (v7768 + v7765);
                                        float v7775 = (v7774 * 0.5f);
                                        float v7776 = (v7770 + v7765);
                                        float v7777 = (v7776 * 0.5f);
                                        float v7778 = (asfloat(0x3BBF4590u) * v7700);
                                        float v7779 = asfloat(v7720);
                                        float v7780 = mad(v7779, v7628, v7772);
                                        float v7781 = mad(v7779, v7704, v7762);
                                        float v7782 = (v7764 + v7771);
                                        float v7783 = mad(asfloat(0x3D897143u), v7701, v7778);
                                        float v7784 = asfloat(v7725);
                                        float v7785 = (v7784 + v7780);
                                        float v7786 = -(v7687);
                                        float v7787 = mad(v7775, v7773, v7786);
                                        float v7788 = -(v7688);
                                        float v7789 = mad(v7777, v7773, v7788);
                                        float v7790 = (v7784 + v7781);
                                        float v7791 = frac(v7783);
                                        bool v7792 = (v7791 >= 1.0f);
                                        float v7793 = (v7792 ? asfloat(0x3F7FFFFFu) : v7791);
                                        float v7794 = rcp(v7782);
                                        float v7795 = (asfloat(0x3D000000u) * v7787);
                                        float v7796 = (asfloat(0x3D000000u) * v7789);
                                        float v7797 = (v7790 * v7773);
                                        bool v7798 = (v7790 == 0.0f);
                                        float v7799 = (v7798 ? 0.0f : v7797);
                                        float v7800 = (asfloat(0x4253EE82u) * v7793);
                                        float v7801 = (v7744 * v7795);
                                        float v7802 = (v7743 * v7796);
                                        float v7803 = frac(v7800);
                                        bool v7804 = (v7803 >= 1.0f);
                                        float v7805 = (v7804 ? asfloat(0x3F7FFFFFu) : v7803);
                                        float v7806 = -(v7785);
                                        float v7807 = mad(v7806, v7794, v7799);
                                        float v7808 = (v7801 * v7801);
                                        float v7809 = (v7785 * v7794);
                                        bool v7810 = (v7785 == 0.0f);
                                        float v7811 = (v7810 ? 0.0f : v7809);
                                        float v7812 = (asfloat(0x3F1E377Au) + v7805);
                                        float v7813 = (asfloat(0x3D000000u) * v7807);
                                        float v7814 = mad(v7802, v7802, v7808);
                                        float v7815 = (asfloat(0x3D266666u) * v7787);
                                        float v7816 = (asfloat(0x3D266666u) * v7789);
                                        float v7817 = frac(v7812);
                                        bool v7818 = (v7817 >= 1.0f);
                                        float v7819 = (v7818 ? asfloat(0x3F7FFFFFu) : v7817);
                                        float v7820 = (asfloat(0x3D5851EAu) * v7787);
                                        float v7821 = rsqrt(v7814);
                                        float v7822 = (asfloat(0x3D5851EAu) * v7789);
                                        float v7823 = (asfloat(0x3D8C9BA5u) * v7787);
                                        float v7824 = (asfloat(0x3D8C9BA5u) * v7789);
                                        float v7825 = (asfloat(0x3DB6CA56u) * v7787);
                                        float v7826 = (asfloat(0x3DB6CA56u) * v7789);
                                        float v7827 = (asfloat(0x3DEDA0A2u) * v7787);
                                        float v7828 = (asfloat(0x3DEDA0A2u) * v7789);
                                        uint v7829 = (272u + v7740);
                                        float4 v7830 = float4(t128.Load<float>(v7829), 0.0f, 0.0f, 0.0f);
                                        float v7831 = v7830.x;
                                        uint v7832 = asuint(v7831);
                                        uint v7833 = (252u + v7740);
                                        float4 v7834 = float4(t128.Load<float2>(v7833), 0.0f, 0.0f);
                                        float v7835 = v7834.x;
                                        uint v7836 = asuint(v7835);
                                        float v7837 = v7834.y;
                                        float v7838 = mad(v7795, v7821, v7687);
                                        float v7839 = mad(v7796, v7821, v7688);
                                        float v7840 = mad(v7813, v7821, v7811);
                                        float v7841 = (asfloat(0x3D5851EAu) * v7807);
                                        float v7842 = (asfloat(0x3DB6CA56u) * v7807);
                                        float v7843 = mad(v7819, v7795, v7838);
                                        float v7844 = mad(v7819, v7796, v7839);
                                        float v7845 = mad(v7805, v7796, v7839);
                                        float v7846 = mad(v7805, v7795, v7838);
                                        float v7847 = mad(asfloat(0x3D000000u), v7787, v7838);
                                        float v7848 = mad(asfloat(0x3D000000u), v7789, v7839);
                                        float v7849 = -(v7840);
                                        float v7850 = mad(v7790, v7773, v7849);
                                        uint v7851 = (v7728 & 134217727u);
                                        Texture2D<float4> _ht_7853 = ResourceDescriptorHeap[v7851];
                                        float4 v7856 = _ht_7853.SampleLevel(s3, float2(v7845, v7846), 0.0f);
                                        float v7857 = v7856.x;
                                        float v7858 = mad(v7819, v7815, v7847);
                                        float v7859 = mad(v7819, v7816, v7848);
                                        float v7860 = mad(v7805, v7816, v7848);
                                        float v7861 = mad(v7805, v7815, v7847);
                                        float4 v7862 = _ht_7853.SampleLevel(s3, float2(v7844, v7843), 0.0f);
                                        float v7863 = v7862.x;
                                        float v7864 = (v7840 - v7850);
                                        float v7865 = mad(asfloat(0x3D266666u), v7787, v7847);
                                        float v7866 = mad(asfloat(0x3D266666u), v7789, v7848);
                                        float4 v7867 = _ht_7853.SampleLevel(s3, float2(v7860, v7861), 0.0f);
                                        float v7868 = v7867.x;
                                        float4 v7869 = _ht_7853.SampleLevel(s3, float2(v7859, v7858), 0.0f);
                                        float v7870 = v7869.x;
                                        float v7871 = (v7864 * v7664);
                                        float v7872 = mad(v7819, v7820, v7865);
                                        float v7873 = mad(v7819, v7822, v7866);
                                        float v7874 = mad(v7805, v7822, v7866);
                                        float v7875 = mad(v7805, v7820, v7865);
                                        float v7876 = mad(asfloat(0x3D5851EAu), v7789, v7866);
                                        float v7877 = abs(v7850);
                                        float v7878 = max(v7877, v7871);
                                        float v7879 = mad(v7813, v7805, v7840);
                                        float v7880 = mad(asfloat(0x3D5851EAu), v7787, v7865);
                                        float4 v7881 = _ht_7853.SampleLevel(s3, float2(v7873, v7872), 0.0f);
                                        float v7882 = v7881.x;
                                        float4 v7883 = _ht_7853.SampleLevel(s3, float2(v7874, v7875), 0.0f);
                                        float v7884 = v7883.x;
                                        float v7885 = mad(v7819, v7824, v7876);
                                        float v7886 = mad(v7805, v7824, v7876);
                                        float v7887 = mad(v7819, v7823, v7880);
                                        float v7888 = mad(v7805, v7823, v7880);
                                        float v7889 = mad(asfloat(0x3D000000u), v7878, v7879);
                                        float v7890 = mad(asfloat(0x3D8C9BA5u), v7789, v7876);
                                        float v7891 = mad(asfloat(0x3D000000u), v7878, v7840);
                                        float v7892 = mad(asfloat(0x3D8C9BA5u), v7787, v7880);
                                        float4 v7893 = _ht_7853.SampleLevel(s3, float2(v7885, v7887), 0.0f);
                                        float v7894 = v7893.x;
                                        float v7895 = mad(asfloat(0x3D000000u), v7807, v7840);
                                        float v7896 = mad(v7819, v7826, v7890);
                                        float v7897 = mad(v7805, v7826, v7890);
                                        float v7898 = mad(v7819, v7825, v7892);
                                        float v7899 = mad(v7805, v7825, v7892);
                                        float v7900 = mad(asfloat(0x3DB6CA56u), v7787, v7892);
                                        float v7901 = mad(asfloat(0x3DB6CA56u), v7789, v7890);
                                        float v7902 = mad(v7819, v7813, v7891);
                                        float4 v7903 = _ht_7853.SampleLevel(s3, float2(v7896, v7898), 0.0f);
                                        float v7904 = v7903.x;
                                        float v7905 = (asfloat(0x3D266666u) * v7807);
                                        float v7906 = mad(v7805, v7827, v7900);
                                        float v7907 = mad(v7805, v7828, v7901);
                                        float v7908 = mad(v7819, v7827, v7900);
                                        float v7909 = mad(v7819, v7828, v7901);
                                        float v7910 = mad(v7905, v7805, v7895);
                                        float4 v7911 = _ht_7853.SampleLevel(s3, float2(v7907, v7906), 0.0f);
                                        float v7912 = v7911.x;
                                        float v7913 = mad(asfloat(0x3D266666u), v7807, v7895);
                                        float4 v7914 = _ht_7853.SampleLevel(s3, float2(v7909, v7908), 0.0f);
                                        float v7915 = v7914.x;
                                        float v7916 = (asfloat(0x3D8C9BA5u) * v7807);
                                        float v7917 = mad(asfloat(0x3D266666u), v7878, v7895);
                                        float v7918 = (asfloat(0x3D8C9BA5u) * v7878);
                                        float v7919 = mad(v7841, v7805, v7913);
                                        float v7920 = mad(asfloat(0x3D266666u), v7878, v7910);
                                        float v7921 = mad(asfloat(0x3D5851EAu), v7807, v7913);
                                        float v7922 = mad(v7916, v7805, v7918);
                                        float v7923 = mad(asfloat(0x3D5851EAu), v7878, v7913);
                                        float v7924 = mad(v7819, v7905, v7917);
                                        float v7925 = (v7922 + v7921);
                                        float v7926 = mad(asfloat(0x3D8C9BA5u), v7807, v7921);
                                        float v7927 = (asfloat(0x3DB6CA56u) * v7878);
                                        float v7928 = mad(v7819, v7841, v7923);
                                        float v7929 = (asfloat(0x3DEDA0A2u) * v7807);
                                        float v7930 = mad(asfloat(0x3D5851EAu), v7878, v7919);
                                        float v7931 = (asfloat(0x3DEDA0A2u) * v7878);
                                        float v7932 = (asfloat(0x3D266666u) * v7878);
                                        float v7933 = (asfloat(0x3D000000u) * v7878);
                                        float v7934 = mad(asfloat(0x3D8C9BA5u), v7878, v7921);
                                        float v7935 = mad(v7842, v7805, v7927);
                                        float v7936 = mad(v7819, v7916, v7934);
                                        float v7937 = mad(asfloat(0x3DB6CA56u), v7878, v7926);
                                        float v7938 = mad(v7819, v7842, v7937);
                                        bool v7939 = (0.0f > v7857);
                                        float v7940 = abs(v7857);
                                        float v7941 = (v7889 - v7940);
                                        float4 v7942 = _ht_7853.SampleLevel(s3, float2(v7886, v7888), 0.0f);
                                        float v7943 = v7942.x;
                                        bool v7944 = (0.0f > v7863);
                                        float v7945 = abs(v7863);
                                        float v7946 = (v7902 - v7945);
                                        float4 v7947 = _ht_7853.SampleLevel(s3, float2(v7897, v7899), 0.0f);
                                        float v7948 = v7947.x;
                                        bool v7949 = (0.0f > v7868);
                                        bool v7950 = (0.0f > v7870);
                                        float v7951 = abs(v7870);
                                        float v7952 = (v7924 - v7951);
                                        float v7953 = abs(v7868);
                                        float v7954 = (v7920 - v7953);
                                        float v7955 = abs(v7941);
                                        bool v7956 = (v7955 < v7933);
                                        float v7957 = abs(v7952);
                                        bool v7958 = (v7957 < v7932);
                                        float v7959 = mad(v7929, v7805, v7931);
                                        float v7960 = (v7944 ? v7835 : v7831);
                                        float v7961 = (1.0f - v7960);
                                        float v7962 = abs(v7946);
                                        bool v7963 = (v7962 < v7933);
                                        bool v7964 = (0.0f > v7882);
                                        bool v7965 = (0.0f > v7884);
                                        float v7966 = (v7950 ? v7835 : v7831);
                                        float v7967 = (1.0f - v7966);
                                        float v7968 = (v7939 ? v7835 : v7831);
                                        float v7969 = (1.0f - v7968);
                                        float v7970 = (v7949 ? v7835 : v7831);
                                        float v7971 = (1.0f - v7970);
                                        float v7972 = abs(v7954);
                                        bool v7973 = (v7972 < v7932);
                                        float v7974 = (asfloat(0x3D5851EAu) * v7878);
                                        float v7975 = abs(v7884);
                                        float v7976 = (v7930 - v7975);
                                        float v7977 = abs(v7882);
                                        float v7978 = (v7928 - v7977);
                                        float v7979 = (v7935 + v7926);
                                        float v7980 = mad(asfloat(0x3DB6CA56u), v7807, v7926);
                                        bool v7981 = (0.0f > v7894);
                                        bool v7982 = (v7963 & v1695);
                                        bool v7983 = (v7956 & v1695);
                                        bool v7984 = (v7973 & v1695);
                                        bool v7985 = (v7958 & v1695);
                                        float v7986 = abs(v7976);
                                        bool v7987 = (v7986 < v7974);
                                        float v7988 = (v7965 ? v7835 : v7831);
                                        float v7989 = (1.0f - v7988);
                                        float v7990 = abs(v7978);
                                        bool v7991 = (v7990 < v7974);
                                        float v7992 = (v7964 ? v7835 : v7831);
                                        float v7993 = (1.0f - v7992);
                                        float v7994 = (v7959 + v7980);
                                        float v7995 = mad(asfloat(0x3DEDA0A2u), v7878, v7980);
                                        bool v7996 = (0.0f > v7904);
                                        float v7997 = (v7984 ? v7971 : 1.0f);
                                        float v7998 = (v7983 ? v7969 : 1.0f);
                                        float v7999 = (v7997 * v7998);
                                        float v8000 = (v7985 ? v7967 : 1.0f);
                                        float v8001 = (v7982 ? v7961 : 1.0f);
                                        float v8002 = (v8000 * v8001);
                                        bool v8003 = (v7991 & v1695);
                                        bool v8004 = (v7987 & v1695);
                                        float v8005 = abs(v7894);
                                        float v8006 = (v7936 - v8005);
                                        float v8007 = mad(v7819, v7929, v7995);
                                        bool v8008 = (v7996 & v1695);
                                        uint v8009 = (v8008 ? v7836 : v7832);
                                        float v8010 = (v8003 ? v7993 : 1.0f);
                                        float v8011 = (v8002 * v8010);
                                        float v8012 = (v7981 ? v7835 : v7831);
                                        float v8013 = (1.0f - v8012);
                                        float v8014 = abs(v8006);
                                        bool v8015 = (v8014 < v7918);
                                        bool v8016 = (0.0f > v7912);
                                        float v8017 = (v8004 ? v7989 : 1.0f);
                                        float v8018 = (v7999 * v8017);
                                        float v8019 = abs(v7904);
                                        float v8020 = (v7938 - v8019);
                                        float v8021 = (v8008 ? v7835 : v7831);
                                        float v8022 = (1.0f - v8021);
                                        bool v8023 = (v8015 & v1695);
                                        float v8024 = abs(v7915);
                                        float v8025 = (v8007 - v8024);
                                        float v8026 = (v8023 ? v8013 : 1.0f);
                                        float v8027 = (v8011 * v8026);
                                        bool v8028 = (0.0f > v7943);
                                        float v8029 = abs(v7943);
                                        float v8030 = (v7925 - v8029);
                                        bool v8031 = (0.0f > v7948);
                                        float v8032 = abs(v8030);
                                        bool v8033 = (v8032 < v7918);
                                        float v8034 = abs(v7948);
                                        float v8035 = (v7979 - v8034);
                                        float v8036 = (v8028 ? v7835 : v7831);
                                        float v8037 = (1.0f - v8036);
                                        bool v8038 = (0.0f > v7915);
                                        bool v8039 = (v8033 & v1695);
                                        float v8040 = abs(v8020);
                                        bool v8041 = (v8040 < v7927);
                                        float v8042 = abs(v8035);
                                        bool v8043 = (v8042 < v7927);
                                        float v8044 = (v8031 ? v7835 : v7831);
                                        float v8045 = (1.0f - v8044);
                                        float v8046 = (v8039 ? v8037 : 1.0f);
                                        float v8047 = (v8018 * v8046);
                                        float v8048 = abs(v7912);
                                        float v8049 = (v7994 - v8048);
                                        bool v8050 = (v8041 & v1695);
                                        float v8051 = (v8038 ? v7835 : v7831);
                                        float v8052 = (1.0f - v8051);
                                        bool v8053 = (v8043 & v1695);
                                        float v8054 = abs(v8025);
                                        bool v8055 = (v8054 < v7931);
                                        float v8056 = (v8016 ? v7835 : v7831);
                                        float v8057 = (1.0f - v8056);
                                        float v8058 = abs(v8049);
                                        bool v8059 = (v8058 < v7931);
                                        float v8060 = (v8050 ? v8022 : 1.0f);
                                        float v8061 = (v8027 * v8060);
                                        float v8062 = (v8053 ? v8045 : 1.0f);
                                        float v8063 = (v8047 * v8062);
                                        bool v8064 = (v8055 & v1695);
                                        bool v8065 = (v8059 & v1695);
                                        float v8066 = (v8064 ? v8052 : 1.0f);
                                        float v8067 = mad(v8061, v8066, -1.0f);
                                        float v8068 = (v8065 ? v8057 : 1.0f);
                                        float v8069 = mad(v8063, v8068, -1.0f);
                                        float v8070 = mad(v8067, v7732, 1.0f);
                                        float v8071 = mad(v8069, v7732, 1.0f);
                                        float v8072 = (v7837 * v372);
                                        float v8073 = saturate(v8072);
                                        float v8074 = -(v8070);
                                        float v8075 = mad(v8061, v8066, v8074);
                                        float v8076 = -(v8071);
                                        float v8077 = mad(v8063, v8068, v8076);
                                        float v8078 = mad(v8075, v8073, v8070);
                                        float v8079 = saturate(v8078);
                                        float v8080 = mad(v8073, v8077, v8071);
                                        float v8081 = saturate(v8080);
                                        float v8082 = (asfloat(0x41555555u) * v7683);
                                        float v8083 = saturate(v8082);
                                        float v8084 = (-1.0f + v8081);
                                        float v8085 = (-1.0f + v8079);
                                        float v8086 = mad(v8084, v8083, 1.0f);
                                        float v8087 = mad(v8085, v8083, 1.0f);
                                        v8090 = v8087;
                                        v8091 = v8086;
                                        v8092 = v8009;
                                    }
                                    v8096 = v8090;
                                    v8097 = v8091;
                                    v8098 = v8092;
                                }
                            }
                            float v8099 = (v8097 * v7460);
                            float v8100 = (v8096 * v7463);
                            v8104 = v1735;
                            v8105 = v8100;
                            v8106 = v8099;
                            v8107 = v7461;
                            v8108 = v8098;
                        }
                    }
                    v8109 = (v8106 * v1471);
                    float v8110 = (v1223 ? asfloat(0x41700000u) : asfloat(0x437F0000u));
                    float v8111 = mad(v8109, v8110, 0.5f);
                    uint v8112 = (uint)(v8111);
                    v8113 = (0u != v8112);
                    bool v8114 = (v8113 & v1491);
                    uint v8115 = WaveActiveCountBits(v8114);
                    bool v8116 = (v8115 != 0u);
                    if (v8116)
                    {
                        uint v8119 = (v1252 << (9u & 31u));
                        uint v8120 = (v8119 + 140u);
                        uint v8121 = (v27 >> (26u & 31u));
                        uint v8122 = (v8121 & 12u);
                        uint v8123 = (v8120 + v8122);
                        uint v8124 = min(v8123, 2147483584u);
                        float4 v8125 = float4(t1.Load<float>(v8124), 0.0f, 0.0f, 0.0f);
                        float v8126 = v8125.x;
                        uint v8127 = asuint(v8126);
                        uint v8128 = (v8127 & 1u);
                        bool v8129 = (v8128 == 0u);
                        if (v8129)
                        {
                            v8338 = v1248;
                            v8339 = 0u;
                            v8340 = v8108;
                        }
                        else
                        {
                            uint v8131 = (v1252 << (9u & 31u));
                            uint v8132 = (v8131 + 24u);
                            uint v8133 = (v27 >> (26u & 31u));
                            uint v8134 = (v8133 & 12u);
                            uint v8135 = (v8132 + v8134);
                            uint v8136 = min(v8135, 2147483584u);
                            float4 v8137 = float4(t1.Load<float>(v8136), 0.0f, 0.0f, 0.0f);
                            float v8138 = v8137.x;
                            uint v8139 = asuint(v8138);
                            uint v8140 = (v8139 & 268435456u);
                            bool v8141 = (v8140 == 0u);
                            if (v8141)
                            {
                                v8338 = v1248;
                                v8339 = 4294967295u;
                                v8340 = v8108;
                            }
                            else
                            {
                                uint4 v8143 = cb129[12u];
                                uint v8144 = v8143.x;
                                uint v8145 = v8143.y;
                                uint v8146 = v8143.z;
                                v8147 = asfloat(v8144);
                                float v8148 = (v378 - v8147);
                                v8149 = asfloat(v8145);
                                float v8150 = (v380 - v8149);
                                v8151 = asfloat(v8146);
                                float v8152 = (v379 - v8151);
                                bool v8153 = (v1698 ? v1695 : v1699);
                                bool v8154 = (v8113 & v8153);
                                float v8155 = BitSelectF32(v8154, v8148, asfloat(0x7149F2CAu));
                                v8156 = WaveActiveMin(v8155);
                                float v8157 = BitSelectF32(v8154, v8150, asfloat(0x7149F2CAu));
                                v8158 = WaveActiveMin(v8157);
                                float v8159 = BitSelectF32(v8154, v8152, asfloat(0x7149F2CAu));
                                v8160 = WaveActiveMin(v8159);
                                float v8161 = BitSelectF32(v8154, v8148, asfloat(0xF149F2CAu));
                                v8162 = WaveActiveMax(v8161);
                                float v8163 = BitSelectF32(v8154, v8150, asfloat(0xF149F2CAu));
                                v8164 = WaveActiveMax(v8163);
                                float v8165 = BitSelectF32(v8154, v8152, asfloat(0xF149F2CAu));
                                v8166 = WaveActiveMax(v8165);
                                uint v8167 = (v1233 + 31u);
                                v8168 = WaveGetLaneIndex();
                                uint v8169 = (v8167 & 31u);
                                v8170 = (v8167 - v8169);
                                bool v8171 = (v8170 > v8168);
                                if (v8171)
                                {
                                    uint v8174 = (v1252 << (9u & 31u));
                                    float v8175 = (v8166 + v8160);
                                    float v8176 = (v8164 + v8158);
                                    float v8177 = (v8162 + v8156);
                                    float v8178 = (v8162 - v8156);
                                    v8179 = (v8178 * 0.5f);
                                    float v8180 = (v8166 - v8160);
                                    v8181 = (v8180 * 0.5f);
                                    float v8182 = (v8164 - v8158);
                                    v8183 = (v8182 * 0.5f);
                                    uint v8184 = (v27 >> (26u & 31u));
                                    uint v8185 = (v8184 & 12u);
                                    uint v8186 = (v8174 + v8185);
                                    uint v8187 = min(v8186, 2147483584u);
                                    float4 v8188 = float4(t1.Load<float3>(v8187), 0.0f);
                                    float v8189 = v8188.x;
                                    float v8190 = v8188.y;
                                    float v8191 = v8188.z;
                                    uint v8192 = (v8174 + 508u);
                                    uint v8193 = (2147483584u - v8185);
                                    uint v8194 = min(v8192, v8193);
                                    uint v8195 = (v8194 + v8185);
                                    float4 v8196 = float4(t1.Load<float>(v8195), 0.0f, 0.0f, 0.0f);
                                    float v8197 = v8196.x;
                                    uint v8198 = asuint(v8197);
                                    v8199 = (v8189 - v8147);
                                    v8200 = (v8191 - v8151);
                                    v8201 = (v8190 - v8149);
                                    v8202 = (v8198 + 4294967294u);
                                    float v8203 = -(v8199);
                                    float v8204 = mad(v8177, 0.5f, v8203);
                                    float v8205 = -(v8200);
                                    float v8206 = mad(v8175, 0.5f, v8205);
                                    float v8207 = -(v8201);
                                    float v8208 = mad(v8176, 0.5f, v8207);
                                    v8209 = rcp(v8204);
                                    v8210 = rcp(v8206);
                                    v8211 = rcp(v8208);
                                    v8213 = 0u;
                                    v8214 = v1248;
                                    v8215 = v8168;
                                    v8216 = v8108;
                                    [loop]
                                    for (;;)
                                    {
                                        bool v8217 = (v1233 > v8215);
                                        bool v8218 = (v8202 != v8215);
                                        bool v8219 = (v8218 & v8217);
                                        bool v8220 = (v8219 != true);
                                        if (v8220)
                                        {
                                            v8316 = v8214;
                                            v8317 = 0u;
                                            v8318 = v8216;
                                        }
                                        else
                                        {
                                            uint v8222 = (v8215 * 24u);
                                            uint v8223 = (v27 >> (24u & 31u));
                                            uint v8224 = (v8223 & 12u);
                                            uint v8225 = (2147483584u - v8224);
                                            uint v8226 = min(v8222, v8225);
                                            uint v8227 = (v8226 + v8224);
                                            float4 v8228 = float4(t2.Load<float3>(v8227), 0.0f);
                                            float v8229 = v8228.x;
                                            float v8230 = v8228.y;
                                            float v8231 = v8228.z;
                                            uint v8232 = (v8222 + 12u);
                                            uint v8233 = min(v8232, v8225);
                                            uint v8234 = (v8233 + v8224);
                                            float4 v8235 = float4(t2.Load<float3>(v8234), 0.0f);
                                            float v8236 = v8235.x;
                                            v8237 = v8235.y;
                                            v8238 = v8235.z;
                                            v8239 = (v8229 - v8179);
                                            v8240 = (v8230 - v8183);
                                            v8241 = (v8231 - v8181);
                                            v8242 = (v8238 + v8181);
                                            v8243 = (v8237 + v8183);
                                            bool v8244 = (v8199 > v8239);
                                            bool v8245 = (v8201 > v8240);
                                            bool v8246 = (v8200 > v8241);
                                            v8247 = (v8236 + v8179);
                                            bool v8248 = (v8245 & v8244);
                                            v8249 = (v8246 & v8248);
                                            bool v8250 = (v8249 != true);
                                            if (v8250)
                                            {
                                                uint v8259 = asuint(v8237);
                                                v8261 = v8214;
                                                v8262 = v8259;
                                            }
                                            else
                                            {
                                                bool v8252 = (v8199 >= v8247);
                                                bool v8253 = (v8201 >= v8243);
                                                bool v8254 = (v8200 >= v8242);
                                                bool v8255 = (v8253 | v8252);
                                                bool v8256 = (v8254 | v8255);
                                                uint v8257 = (v8256 ? 1u : 0u);
                                                v8261 = 4294967295u;
                                                v8262 = v8257;
                                            }
                                            uint v8263 = (v8249 ? v8262 : 1u);
                                            bool v8264 = (0u != v8263);
                                            if (v8264)
                                            {
                                                float v8268 = (v8239 - v8199);
                                                float v8269 = (v8240 - v8201);
                                                float v8270 = (v8241 - v8200);
                                                float v8271 = (v8247 - v8199);
                                                float v8272 = (v8243 - v8201);
                                                float v8273 = (v8242 - v8200);
                                                float v8274 = (v8268 * v8209);
                                                bool v8275 = (v8268 == 0.0f);
                                                float v8276 = (v8275 ? 0.0f : v8274);
                                                float v8277 = (v8269 * v8211);
                                                bool v8278 = (v8269 == 0.0f);
                                                float v8279 = (v8278 ? 0.0f : v8277);
                                                float v8280 = (v8271 * v8209);
                                                bool v8281 = (v8271 == 0.0f);
                                                float v8282 = (v8281 ? 0.0f : v8280);
                                                float v8283 = (v8272 * v8211);
                                                bool v8284 = (v8272 == 0.0f);
                                                float v8285 = (v8284 ? 0.0f : v8283);
                                                float v8286 = (v8270 * v8210);
                                                bool v8287 = (v8270 == 0.0f);
                                                float v8288 = (v8287 ? 0.0f : v8286);
                                                float v8289 = (v8273 * v8210);
                                                bool v8290 = (v8273 == 0.0f);
                                                float v8291 = (v8290 ? 0.0f : v8289);
                                                float v8292 = min(v8276, v8282);
                                                float v8293 = min(v8279, v8285);
                                                float v8294 = max(v8276, v8282);
                                                float v8295 = min(v8288, v8291);
                                                uint v8296 = asuint(v8295);
                                                float v8297 = max(v8279, v8285);
                                                float v8298 = max(v8288, v8291);
                                                float v8299 = max(v8292, v8293);
                                                float v8300 = max(v8299, v8295);
                                                float v8301 = min(v8294, v8297);
                                                float v8302 = min(v8301, v8298);
                                                bool v8303 = (1.0f > v8300);
                                                bool v8304 = (v8300 < v8302);
                                                bool v8305 = (0.0f < v8302);
                                                bool v8306 = (v8304 & v8303);
                                                bool v8307 = (v8305 & v8306);
                                                uint v8308 = (v8307 ? 4294967295u : 0u);
                                                v8310 = v8308;
                                                v8311 = v8296;
                                            }
                                            else
                                            {
                                                uint v8266 = asuint(v8238);
                                                v8310 = v8261;
                                                v8311 = v8266;
                                            }
                                            bool v8312 = (4294967295u == v8310);
                                            uint v8313 = (v8312 ? 1u : 0u);
                                            v8316 = v8310;
                                            v8317 = v8313;
                                            v8318 = v8311;
                                        }
                                        bool v8319 = (0u != v8317);
                                        uint v8320 = WaveActiveCountBits(v8319);
                                        bool v8321 = (v8320 != 0u);
                                        if (v8321)
                                        {
                                            v8332 = v8316;
                                            v8333 = 0u;
                                            v8334 = v8318;
                                            break;
                                        }
                                        else
                                        {
                                            v8323 = (32u + v8215);
                                            bool v8324 = (v8170 <= v8323);
                                            v8325 = (v8324 ? 4294967295u : v8317);
                                            if (v8324)
                                            {
                                                v8332 = v8316;
                                                v8333 = v8325;
                                                v8334 = v8318;
                                                break;
                                            }
                                            else
                                            {
                                                uint v8327 = (v8213 + 1u);
                                                bool v8328 = (v8327 < 4096u);
                                                if (v8328)
                                                {
                                                    v8213 = v8327;
                                                    v8214 = v8316;
                                                    v8215 = v8323;
                                                    v8216 = v8318;
                                                    continue;
                                                }
                                                else
                                                {
                                                    return;
                                                }
                                            }
                                        }
                                    }
                                }
                                else
                                {
                                    v8332 = v1248;
                                    v8333 = 4294967295u;
                                    v8334 = v8108;
                                }
                                v8338 = v8332;
                                v8339 = v8333;
                                v8340 = v8334;
                            }
                        }
                    }
                    else
                    {
                        v8338 = v1248;
                        v8339 = 4294967295u;
                        v8340 = v8108;
                    }
                    float v8341 = (v1223 ? asfloat(0x41700000u) : asfloat(0x437F0000u));
                    float v8342 = (v8104 + v8109);
                    v8343 = saturate(v8342);
                    float v8344 = mad(v8343, v8341, 0.5f);
                    float v8345 = (v8104 + v8105);
                    v8346 = saturate(v8345);
                    v8347 = (uint)(v8344);
                    uint v8348 = WaveReadLaneFirst(v8347);
                    bool v8349 = (v8348 == v8347);
                    bool v8350 = (v8349 != true);
                    uint v8351 = WaveActiveCountBits(v8350);
                    bool v8352 = (v8351 != 0u);
                    if (v8352)
                    {
                        v8372 = 0u;
                    }
                    else
                    {
                        uint v8354 = asuint(v8346);
                        uint v8355 = WaveReadLaneFirst(v8354);
                        float v8356 = asfloat(v8355);
                        bool v8357 = (v8356 == v8346);
                        bool v8358 = (v8357 != true);
                        uint v8359 = WaveActiveCountBits(v8358);
                        bool v8360 = (v8359 != 0u);
                        if (v8360)
                        {
                            v8372 = 0u;
                        }
                        else
                        {
                            float v8362 = (v1223 ? asfloat(0x41700000u) : asfloat(0x437F0000u));
                            float v8363 = mad(v8346, v8362, 0.5f);
                            uint v8364 = (uint)(v8363);
                            uint v8365 = WaveReadLaneFirst(v8347);
                            uint v8366 = WaveReadLaneFirst(v8364);
                            bool v8367 = (v8365 == v8366);
                            uint v8368 = (v8367 ? 4294967295u : 0u);
                            v8372 = v8368;
                        }
                    }
                    bool v8373 = (0u != v8107);
                    v8374 = WaveActiveSum(v8343);
                    float v8375 = (v8343 * v8343);
                    v8376 = WaveActiveSum(v8375);
                    uint4 v8377 = WaveActiveBallot(true);
                    v8378 = v8377.x;
                    uint4 v8379 = WaveActiveBallot(v8373);
                    v8380 = v8379.x;
                    if (v1174)
                    {
                        uint v8383 = countbits(v8378);
                        float4 v8384 = float4(u2.Load<float>((3u << 2u) + shift_u2), 0.0f, 0.0f, 0.0f);
                        float v8385 = v8384.x;
                        uint v8386 = (v8383 & 255u);
                        float v8387 = (float)(v8386);
                        uint v8388 = (v1263 << (3u & 31u));
                        uint v8389 = (v27 >> (18u & 31u));
                        uint v8390 = (v8389 & 12u);
                        uint v8391 = (v8388 + v8390);
                        float4 v8392 = float4(t5.Load<float2>(v8391), 0.0f, 0.0f);
                        float v8393 = v8392.x;
                        uint v8394 = asuint(v8393);
                        float v8395 = v8392.y;
                        uint v8396 = asuint(v8395);
                        bool v8397 = (4294967295u == v8372);
                        float v8398 = rcp(v8387);
                        float v8399 = (v8374 * v8398);
                        bool v8400 = (v8374 == 0.0f);
                        v8401 = (v8400 ? 0.0f : v8399);
                        float v8402 = (v8376 * v8398);
                        bool v8403 = (v8376 == 0.0f);
                        float v8404 = (v8403 ? 0.0f : v8402);
                        float v8405 = -(v8401);
                        float v8406 = mad(v8405, v8401, v8404);
                        uint v8407 = asuint(asint(v8394) >> (31u & 31u));
                        uint v8408 = asuint(asint(v8396) >> (31u & 31u));
                        uint v8409 = (v8407 >> (29u & 31u));
                        uint v8410 = (v8408 >> (29u & 31u));
                        uint v8411 = (v8394 + v8409);
                        uint v8412 = (v8396 + v8410);
                        uint v8413 = asuint(asint(v8411) >> (3u & 31u));
                        uint v8414 = asuint(asint(v8412) >> (3u & 31u));
                        v8415 = (v8413 + v6);
                        v8416 = (v8414 + v7);
                        bool v8417 = (v8385 >= v8406);
                        bool v8418 = (v8417 | v8397);
                        if (v8418)
                        {
                            v8497 = 0u;
                            v8498 = 4294967295u;
                        }
                        else
                        {
                            v8420 = countbits(v8380);
                            uint v8421 = WaveGetLaneIndex();
                            v8422 = (v1147 > v8420);
                            uint v8423 = (v8422 ? 0u : v8415);
                            uint v8424 = (v8422 ? 0u : v8416);
                            v8425 = WaveReadLaneFirst(v8423);
                            v8426 = WaveReadLaneFirst(v8424);
                            uint4 v8427 = WaveActiveBallot(true);
                            v8428 = v8427.x;
                            uint v8429 = firstbitlow(v8428);
                            bool v8430 = (v8429 == v8421);
                            if (v8430)
                            {
                                uint v8433 = countbits(v8428);
                                uint v8439 = 0u; u2.InterlockedAdd(0u + shift_u2, v8433, v8439);
                                v8441 = v8439;
                            }
                            else
                            {
                                v8441 = 0u;
                            }
                            uint v8442 = WaveReadLaneFirst(v8441);
                            uint v8443 = WavePrefixCountBits(true);
                            v8444 = (v8442 + v8443);
                            bool v8445 = (v1146 > v8444);
                            if (v8445)
                            {
                                bool v8448 = (v1147 <= v8420);
                                uint v8455 = 0u; u2.InterlockedMax(4u + shift_u2, v8444, v8455);
                                if (v8448)
                                {
                                    uint v8458 = WaveGetLaneIndex();
                                    uint4 v8459 = WaveActiveBallot(true);
                                    v8460 = v8459.x;
                                    uint v8461 = firstbitlow(v8460);
                                    bool v8462 = (v8461 == v8458);
                                    if (v8462)
                                    {
                                        uint v8465 = countbits(v8460);
                                        uint v8471 = 0u; u2.InterlockedAdd(16u + shift_u2, v8465, v8471);
                                        v8473 = v8471;
                                    }
                                    else
                                    {
                                        v8473 = 0u;
                                    }
                                    uint v8474 = (v8422 ? 0u : 33554432u);
                                    uint v8475 = (v8422 ? 0u : v1226);
                                    uint v8476 = (v8426 << (14u & 31u));
                                    uint v8477 = (v8425 & 16383u);
                                    uint v8478 = (v8476 & 16760832u);
                                    uint v8479 = WaveReadLaneFirst(v8473);
                                    uint v8480 = WavePrefixCountBits(true);
                                    uint v8481 = (v8478 | v8477);
                                    uint v8482 = (v8481 | v8474);
                                    uint v8483 = (v8479 + v8480);
                                    uint v8484 = (v8483 * 12u);
                                    uint v8485 = (v27 >> (14u & 31u));
                                    uint v8486 = (v8485 & 12u);
                                    uint v8487 = (2147483584u - v8486);
                                    uint v8488 = min(v8484, v8487);
                                    uint v8489 = (v8488 + v8486);
                                    u0.Store3(v8489, uint3(v8482, v8475, 0u));
                                    v8491 = 2147483648u;
                                }
                                else
                                {
                                    v8491 = 0u;
                                }
                                v8493 = v8491;
                                v8494 = v8444;
                            }
                            else
                            {
                                v8493 = 0u;
                                v8494 = 4294967295u;
                            }
                            v8497 = v8493;
                            v8498 = v8494;
                        }
                        float v8499 = (v1223 ? asfloat(0x41700000u) : asfloat(0x437F0000u));
                        bool v8500 = (4294967295u == v8498);
                        float v8501 = mad(v8401, v8499, 0.5f);
                        uint v8502 = (uint)(v8501);
                        uint v8503 = (256u + v8498);
                        v8504 = (v8500 ? v8502 : v8503);
                        g_lds = v8504;
                        float v8506 = asfloat(v8504);
                        u5[uint2(v8415, v8416)] = float4(v8506, v8506, v8506, v8506);
                        bool v8507 = (4294967295u == v8339);
                        if (!(v8507))
                        {
                            uint v8509 = WaveGetLaneIndex();
                            uint4 v8510 = WaveActiveBallot(true);
                            v8511 = v8510.x;
                            uint v8512 = firstbitlow(v8511);
                            bool v8513 = (v8512 == v8509);
                            if (v8513)
                            {
                                uint v8516 = countbits(v8511);
                                uint v8523 = 0u; u2.InterlockedAdd(20u + shift_u2, v8516, v8523);
                                v8525 = v8523;
                            }
                            else
                            {
                                v8525 = 0u;
                            }
                            uint v8526 = WaveReadLaneFirst(v8525);
                            uint v8527 = WavePrefixCountBits(true);
                            uint v8528 = (v1252 << (22u & 31u));
                            uint v8529 = (v1227 | v8528);
                            uint v8530 = (v8526 + v8527);
                            uint v8531 = (v8529 | v8497);
                            uint v8532 = (v8530 << (3u & 31u));
                            uint v8533 = (v27 >> (12u & 31u));
                            uint v8534 = (v8533 & 12u);
                            uint v8535 = (2147483584u - v8534);
                            uint v8536 = min(v8532, v8535);
                            uint v8537 = (v8536 + v8534);
                            u1.Store2(v8537, uint2(v8504, v8531));
                        }
                    }
                    GroupMemoryBarrier();
                    v8541 = g_lds;
                    bool v8542 = (256u > v8541);
                    if (v8542)
                    {
                        v8847 = v8338;
                        v8848 = v8340;
                    }
                    else
                    {
                        float v8544 = (float)(v1145);
                        uint v8545 = (0u - v1145);
                        uint v8546 = (4294967040u + v8541);
                        v8547 = (0u == v79);
                        float v8548 = rcp(v8544);
                        float v8549 = (asfloat(0x4F7FFFFEu) * v8548);
                        uint v8550 = (uint)(v8549);
                        uint v8551 = (v8545 * v8550);
                        uint v8552 = UMulHi(v8550, v8551);
                        uint v8553 = v8552;
                        uint v8554 = (v8550 + v8553);
                        uint v8555 = UMulHi(v8546, v8554);
                        uint v8556 = v8555;
                        uint v8557 = (v8556 * v1145);
                        uint v8558 = (1u + v8556);
                        uint v8559 = (v8546 - v8557);
                        bool v8560 = (v1145 <= v8559);
                        uint v8561 = (v8560 ? v8558 : v8556);
                        uint v8562 = WaveReadLaneFirst(v8561);
                        uint v8563 = (v8559 - v1145);
                        uint v8564 = (v8562 + 1u);
                        uint v8565 = (v8560 ? v8563 : v8559);
                        uint v8566 = WaveReadLaneFirst(v8565);
                        bool v8567 = (v1145 <= v8566);
                        uint v8568 = (v8567 ? v8564 : v8562);
                        uint v8569 = (v8568 * v1145);
                        v8570 = (v8568 << (3u & 31u));
                        uint v8571 = (v8546 - v8569);
                        v8572 = (v8571 * v339);
                        if (v1231)
                        {
                            uint v8827 = (v13 << (1u & 31u));
                            float v8828 = mad(asfloat(0x437F0000u), v8346, 0.5f);
                            uint v8829 = QuadReadAcrossDiagonal(v8347);
                            uint v8830 = QuadReadAcrossX(v8347);
                            uint v8831 = QuadReadAcrossY(v8347);
                            uint v8832 = (uint)(v8828);
                            uint v8833 = (v1212 ? v8831 : v8830);
                            uint v8834 = (v8572 + v8827);
                            uint v8835 = (v8570 + v14);
                            uint v8836 = (v1215 ? v8829 : v8833);
                            uint v8837 = (v8834 | v79);
                            uint v8838 = (v1218 ? v8836 : v8832);
                            uint v8839 = (1u ^ v8837);
                            uint v8840 = (v8547 ? v8838 : v8347);
                            uint v8841 = (v8547 ? v8347 : v8838);
                            float v8842 = asfloat(v8841);
                            u3[uint2(v8837, v8835)] = float4(v8842, v8842, v8842, v8842);
                            u4[uint2(v8837, v8835)] = float4(v8842, v8842, v8842, v8842);
                            float v8843 = asfloat(v8840);
                            u3[uint2(v8839, v8835)] = float4(v8843, v8843, v8843, v8843);
                            u4[uint2(v8839, v8835)] = float4(v8843, v8843, v8843, v8843);
                        }
                        else
                        {
                            uint v8574 = (4294967295u + v13);
                            uint v8575 = (4294967295u + v14);
                            uint v8576 = asuint(v1192);
                            uint v8577 = asuint(min(asint(v8575), 0));
                            uint v8578 = asuint(max(asint(v8575), 0));
                            uint v8579 = asuint(min(asint(v8578), 8));
                            uint v8580 = asuint(max(asint(v8577), asint(v8579)));
                            float v8581 = abs(v372);
                            float v8582 = rcp(v8581);
                            uint v8583 = asuint(min(asint(v8574), 0));
                            uint v8584 = asuint(max(asint(v8574), 0));
                            uint v8585 = asuint(min(asint(v8584), 4));
                            v8586 = asuint(max(asint(v8583), asint(v8585)));
                            float v8587 = mad(asfloat(0x41700000u), v8346, 0.5f);
                            v8588 = (v8580 << (2u & 31u));
                            v8589 = (2147483647u & v8576);
                            v8590 = (uint)(v8587);
                            uint v8591 = (v8588 + v8586);
                            float v8592 = abs(v1192);
                            float v8593 = -(v8592);
                            float v8594 = mad(v8593, v8582, 1.0f);
                            uint v8595 = asuint(v8594);
                            uint v8596 = (v8591 & 31u);
                            uint v8597 = (1u << (v8596 & 31u));
                            v8598 = (2147483647u & v8595);
                            uint4 v8599 = WaveActiveBallot(true);
                            v8600 = v8599.x;
                            uint v8601 = (v8600 & v8597);
                            bool v8602 = (0u != v8601);
                            if (v8602)
                            {
                                uint v8605 = (v8588 + v8586);
                                uint v8606 = (v8605 & 31u);
                                uint v8607 = WaveReadLaneAt(v373, v8606);
                                uint v8608 = WaveReadLaneAt(v8347, v8606);
                                float v8609 = asfloat(v8607);
                                float v8610 = abs(v8609);
                                float v8611 = rcp(v8610);
                                float v8612 = asfloat(v8589);
                                float v8613 = -(v8612);
                                float v8614 = mad(v8613, v8611, 1.0f);
                                float v8615 = abs(v8614);
                                float v8616 = asfloat(v8598);
                                bool v8617 = (v8615 < v8616);
                                float v8618 = min(v8615, v8616);
                                uint v8619 = asuint(v8618);
                                uint v8620 = (v8617 ? v8608 : v8590);
                                v8622 = v8620;
                                v8623 = v8619;
                            }
                            else
                            {
                                v8622 = v8590;
                                v8623 = v8598;
                            }
                            uint v8624 = asuint(min(asint(v14), 0));
                            uint v8625 = asuint(max(asint(v14), 0));
                            uint v8626 = asuint(min(asint(v8625), 8));
                            uint v8627 = asuint(max(asint(v8624), asint(v8626)));
                            v8628 = (v8627 << (2u & 31u));
                            uint v8629 = (v8628 + v8586);
                            uint v8630 = (v8629 & 31u);
                            uint v8631 = (1u << (v8630 & 31u));
                            uint v8632 = (v8600 & v8631);
                            bool v8633 = (0u != v8632);
                            if (v8633)
                            {
                                uint v8636 = (v8628 + v8586);
                                uint v8637 = (v8636 & 31u);
                                uint v8638 = WaveReadLaneAt(v373, v8637);
                                uint v8639 = WaveReadLaneAt(v8347, v8637);
                                float v8640 = asfloat(v8638);
                                float v8641 = abs(v8640);
                                float v8642 = rcp(v8641);
                                float v8643 = asfloat(v8589);
                                float v8644 = -(v8643);
                                float v8645 = mad(v8644, v8642, 1.0f);
                                float v8646 = abs(v8645);
                                float v8647 = asfloat(v8623);
                                bool v8648 = (v8646 < v8647);
                                float v8649 = min(v8646, v8647);
                                uint v8650 = asuint(v8649);
                                uint v8651 = (v8648 ? v8639 : v8622);
                                v8653 = v8651;
                                v8654 = v8650;
                            }
                            else
                            {
                                v8653 = v8622;
                                v8654 = v8623;
                            }
                            uint v8655 = (1u + v14);
                            uint v8656 = asuint(min(asint(v8655), 0));
                            uint v8657 = asuint(max(asint(v8655), 0));
                            uint v8658 = asuint(min(asint(v8657), 8));
                            uint v8659 = asuint(max(asint(v8656), asint(v8658)));
                            v8660 = (v8659 << (2u & 31u));
                            v8661 = (v8660 + v8586);
                            uint v8662 = (v8661 & 31u);
                            uint v8663 = (1u << (v8662 & 31u));
                            uint v8664 = (v8600 & v8663);
                            bool v8665 = (0u != v8664);
                            if (v8665)
                            {
                                uint v8668 = (v8661 & 31u);
                                uint v8669 = WaveReadLaneAt(v373, v8668);
                                uint v8670 = WaveReadLaneAt(v8347, v8668);
                                float v8671 = asfloat(v8669);
                                float v8672 = abs(v8671);
                                float v8673 = rcp(v8672);
                                float v8674 = asfloat(v8589);
                                float v8675 = -(v8674);
                                float v8676 = mad(v8675, v8673, 1.0f);
                                float v8677 = abs(v8676);
                                float v8678 = asfloat(v8654);
                                bool v8679 = (v8677 < v8678);
                                float v8680 = min(v8677, v8678);
                                uint v8681 = asuint(v8680);
                                uint v8682 = (v8679 ? v8670 : v8653);
                                v8684 = v8682;
                                v8685 = v8681;
                            }
                            else
                            {
                                v8684 = v8653;
                                v8685 = v8654;
                            }
                            uint v8686 = asuint(min(asint(v13), 0));
                            uint v8687 = asuint(max(asint(v13), 0));
                            uint v8688 = asuint(min(asint(v8687), 4));
                            v8689 = asuint(max(asint(v8686), asint(v8688)));
                            uint v8690 = (v8588 + v8689);
                            uint v8691 = (v8690 & 31u);
                            uint v8692 = (1u << (v8691 & 31u));
                            uint v8693 = (v8600 & v8692);
                            bool v8694 = (0u != v8693);
                            if (v8694)
                            {
                                uint v8697 = (v8588 + v8689);
                                uint v8698 = (v8697 & 31u);
                                uint v8699 = WaveReadLaneAt(v373, v8698);
                                uint v8700 = WaveReadLaneAt(v8347, v8698);
                                float v8701 = asfloat(v8699);
                                float v8702 = abs(v8701);
                                float v8703 = rcp(v8702);
                                float v8704 = asfloat(v8589);
                                float v8705 = -(v8704);
                                float v8706 = mad(v8705, v8703, 1.0f);
                                float v8707 = abs(v8706);
                                float v8708 = asfloat(v8685);
                                bool v8709 = (v8707 < v8708);
                                float v8710 = min(v8707, v8708);
                                uint v8711 = asuint(v8710);
                                uint v8712 = (v8709 ? v8700 : v8684);
                                v8714 = v8712;
                                v8715 = v8711;
                            }
                            else
                            {
                                v8714 = v8684;
                                v8715 = v8685;
                            }
                            v8716 = (v8660 + v8689);
                            uint v8717 = (v8716 & 31u);
                            uint v8718 = (1u << (v8717 & 31u));
                            uint v8719 = (v8600 & v8718);
                            bool v8720 = (0u != v8719);
                            if (v8720)
                            {
                                uint v8723 = (v8716 & 31u);
                                uint v8724 = WaveReadLaneAt(v373, v8723);
                                uint v8725 = WaveReadLaneAt(v8347, v8723);
                                float v8726 = asfloat(v8724);
                                float v8727 = abs(v8726);
                                float v8728 = rcp(v8727);
                                float v8729 = asfloat(v8589);
                                float v8730 = -(v8729);
                                float v8731 = mad(v8730, v8728, 1.0f);
                                float v8732 = abs(v8731);
                                float v8733 = asfloat(v8715);
                                bool v8734 = (v8732 < v8733);
                                float v8735 = min(v8732, v8733);
                                uint v8736 = asuint(v8735);
                                uint v8737 = (v8734 ? v8725 : v8714);
                                v8739 = v8737;
                                v8740 = v8736;
                            }
                            else
                            {
                                v8739 = v8714;
                                v8740 = v8715;
                            }
                            uint v8741 = (1u + v13);
                            uint v8742 = asuint(min(asint(v8741), 0));
                            uint v8743 = asuint(max(asint(v8741), 0));
                            uint v8744 = asuint(min(asint(v8743), 4));
                            v8745 = asuint(max(asint(v8742), asint(v8744)));
                            v8746 = (v8588 + v8745);
                            uint v8747 = (v8746 & 31u);
                            uint v8748 = (1u << (v8747 & 31u));
                            uint v8749 = (v8600 & v8748);
                            bool v8750 = (0u != v8749);
                            if (v8750)
                            {
                                uint v8753 = (v8746 & 31u);
                                uint v8754 = WaveReadLaneAt(v373, v8753);
                                uint v8755 = WaveReadLaneAt(v8347, v8753);
                                float v8756 = asfloat(v8754);
                                float v8757 = abs(v8756);
                                float v8758 = rcp(v8757);
                                float v8759 = asfloat(v8589);
                                float v8760 = -(v8759);
                                float v8761 = mad(v8760, v8758, 1.0f);
                                float v8762 = abs(v8761);
                                float v8763 = asfloat(v8740);
                                bool v8764 = (v8762 < v8763);
                                float v8765 = min(v8762, v8763);
                                uint v8766 = asuint(v8765);
                                uint v8767 = (v8764 ? v8755 : v8739);
                                v8769 = v8767;
                                v8770 = v8766;
                            }
                            else
                            {
                                v8769 = v8739;
                                v8770 = v8740;
                            }
                            v8771 = (v8628 + v8745);
                            uint v8772 = (v8771 & 31u);
                            uint v8773 = (1u << (v8772 & 31u));
                            uint v8774 = (v8600 & v8773);
                            bool v8775 = (0u != v8774);
                            if (v8775)
                            {
                                uint v8778 = (v8771 & 31u);
                                uint v8779 = WaveReadLaneAt(v373, v8778);
                                uint v8780 = WaveReadLaneAt(v8347, v8778);
                                float v8781 = asfloat(v8779);
                                float v8782 = abs(v8781);
                                float v8783 = rcp(v8782);
                                float v8784 = asfloat(v8589);
                                float v8785 = -(v8784);
                                float v8786 = mad(v8785, v8783, 1.0f);
                                float v8787 = abs(v8786);
                                float v8788 = asfloat(v8770);
                                bool v8789 = (v8787 < v8788);
                                float v8790 = min(v8787, v8788);
                                uint v8791 = asuint(v8790);
                                uint v8792 = (v8789 ? v8780 : v8769);
                                v8794 = v8792;
                                v8795 = v8791;
                            }
                            else
                            {
                                v8794 = v8769;
                                v8795 = v8770;
                            }
                            v8796 = (v8660 + v8745);
                            uint v8797 = (v8796 & 31u);
                            uint v8798 = (1u << (v8797 & 31u));
                            uint v8799 = (v8600 & v8798);
                            bool v8800 = (0u != v8799);
                            if (v8800)
                            {
                                uint v8803 = (v8796 & 31u);
                                uint v8804 = WaveReadLaneAt(v373, v8803);
                                uint v8805 = WaveReadLaneAt(v8347, v8803);
                                float v8806 = asfloat(v8804);
                                float v8807 = abs(v8806);
                                float v8808 = rcp(v8807);
                                float v8809 = asfloat(v8589);
                                float v8810 = -(v8809);
                                float v8811 = mad(v8810, v8808, 1.0f);
                                float v8812 = abs(v8811);
                                float v8813 = asfloat(v8795);
                                bool v8814 = (v8812 < v8813);
                                uint v8815 = (v8814 ? v8805 : v8794);
                                v8817 = v8815;
                            }
                            else
                            {
                                v8817 = v8794;
                            }
                            uint v8818 = (v8347 << (4u & 31u));
                            uint v8819 = (v8818 | v8817);
                            uint v8820 = (v8817 << (4u & 31u));
                            uint v8821 = (v8820 | v8347);
                            uint v8822 = (v8572 + v13);
                            uint v8823 = (v8570 + v14);
                            uint v8824 = (v8547 ? v8821 : v8819);
                            float v8825 = asfloat(v8824);
                            u3[uint2(v8822, v8823)] = float4(v8825, v8825, v8825, v8825);
                            u4[uint2(v8822, v8823)] = float4(v8825, v8825, v8825, v8825);
                        }
                        v8847 = v8338;
                        v8848 = v8340;
                    }
                }
                else
                {
                    v8847 = v1248;
                    v8848 = v1249;
                }
                uint v8849 = (v1251 & 31u);
                uint v8850 = (1u << (v8849 & 31u));
                v8851 = (v8850 ^ v1247);
                bool v8852 = (v1247 == v8850);
                if (v8852)
                {
                    break;
                }
                else
                {
                    uint v8854 = (v1246 + 1u);
                    bool v8855 = (v8854 < 4096u);
                    if (v8855)
                    {
                        v1246 = v8854;
                        v1247 = v8851;
                        v1248 = v8847;
                        v1249 = v8848;
                        continue;
                    }
                    else
                    {
                        return;
                    }
                }
            }
            v8859 = v8847;
            v8860 = v8848;
        }
        bool v8861 = (v1236 == v1085);
        if (v8861)
        {
            return;
        }
        else
        {
            uint v8863 = (v1235 + 1u);
            bool v8864 = (v8863 < 4096u);
            if (v8864)
            {
                v1235 = v8863;
                v1236 = v1239;
                v1237 = v8859;
                v1238 = v8860;
                continue;
            }
            else
            {
                return;
            }
        }
    }
}
