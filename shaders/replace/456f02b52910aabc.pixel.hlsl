// 456f02b52910aabc, pixel: PS_CompositeIndirectDrawBlend_b2bfd10d
// Depth-of-field CoC evaluation + blue-noise-jittered 4-tap B-spline bicubic blend.
//
// Interface (100% promoted; 4 contiguous .tsrvs bundled into 1 DW):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS, 12 DW)
//     Uses #2811 opaque row-zero guard (works on NVIDIA and non-NVIDIA).
//   - b128..b129, space1: promoted root CBVs (.cbvs, 4 DW): b128=(1,6), b129=(1,7)
//   - t128..t129, space1: promoted root raw SRVs (.srvs, 4 DW): t128=(0,6,1524B), t129=(1,0,20B)
//   - t0..t3,     space2: 4 contiguous descriptor-table SRVs in 1-DW promoted_bundle (.tsrvs, 1 DW)
//   - s0..s2,     space0: 3 static immediate samplers (0 DW)
//   - Total root signature: 21 DW <= 35 DW (saves 3 DW via promoted_bundle).
//
// Key lossless optimizations vs translated GFX10->DXIL:
//   1. Bundles t0..t3 into 1-DW promoted_bundle (down from 4 separate descriptor tables).
//   2. Hoists draw-uniform DOF parameters, far-CoC, and frame index into wave-uniform values (UR).
//   3. Vectorizes 2D B-spline bicubic weight/tap calculation with exact operation order and
//      keeps the early-out for sharp (blendA <= 0) pixels before any jitter or blur fetches.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[1];
};

cbuffer CbDof : register(b128, space1)
{
    uint4 cb128[16];
};

cbuffer CbTex : register(b129, space1)
{
    uint4 cb129[3];
};

ByteAddressBuffer bufFrame : register(t128, space1); // (0, 6) 1524 B, shift [1:0]
ByteAddressBuffer bufDof   : register(t129, space1); // (1, 0)   20 B, shift [3:2]

Texture2D<float4> texBlur      : register(t0, space2); // (1, 2)
Texture2D<float4> texCoc       : register(t1, space2); // (1, 3)
Texture2D<float4> texDepth     : register(t2, space2); // (1, 5)
Buffer<float4>    bufBlueNoise : register(t3, space2); // (0, 8)

SamplerState sLinearMipPt : register(s0, space0); // filter=20, clamp
SamplerState sPointClamp  : register(s1, space0); // filter=0,  clamp
SamplerState sLinearClamp : register(s2, space0); // filter=21, clamp

static const float K_SIXTH = asfloat(0x3e2aaaabu); // 1.0 / 6.0

float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

struct PSInput
{
    noperspective float4 pos : SV_Position; // reg 0 xyzw
    linear float2        uv  : TEXCOORD0;   // reg 1 xy
};

float4 main(PSInput i) : SV_Target0
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow   = WaveReadLaneFirst(asuint(i.pos.w)) >> 31u;
    uint shiftWord = WaveReadLaneFirst(ud[0u + zeroRow].x);

    float cocSample = texCoc.SampleLevel(sLinearMipPt, i.uv, 0.0f).x;
    float cocMinus1 = cocSample - 1.0f;

    uint   sh129 = shiftWord & 12u;
    float3 dofP  = WaveReadLaneFirst(asfloat(bufDof.Load3(4u + sh129)));
    float  cb10z = asfloat(cb128[10].z);

    float cocVal = 0.0f;
    if (!(dofP.x >= dofP.z))
    {
        float cb0z = asfloat(cb128[0].z);
        uint  mode = cb128[14].z;

        float linZ = 0.0f;
        if (cb0z != 0.0f)
        {
            float rawD = texDepth.SampleLevel(sPointClamp, i.uv, 0.0f).x;
            float cb0w = asfloat(cb128[0].w);
            linZ = cb0z * rcp(cb0w + (1.0f - rawD));
        }

        if (mode != 0u)
        {
            float4 r5 = asfloat(cb128[5]);
            if (r5.y > linZ)
            {
                float t = saturate(legacy_mul(linZ - r5.x, rcp(r5.y - r5.x)));
                float s = mad(t * t, mad(-2.0f, t, 3.0f), -1.0f);
                cocVal  = asfloat(cb128[9].x) * s;
            }
            else if (r5.z < linZ)
            {
                float t = saturate(legacy_mul(linZ - r5.z, rcp(r5.w - r5.z)));
                cocVal  = (asfloat(cb128[9].y) * (t * t)) * mad(-2.0f, t, 3.0f);
            }
        }
        else
        {
            float zMm     = 1000.0f * linZ;
            float num     = mad(1000.0f, linZ, -dofP.z);
            float r0      = legacy_mul(num, rcp(zMm));
            float r1      = legacy_mul(dofP.x, rcp(dofP.z - dofP.x));
            float raw     = ((dofP.y * cb10z) * r0) * r1;
            float clamped = min(max(raw, -1.0f), 1.0f);
            float physCoc = asfloat(cb128[11].y) * ((asfloat(cb128[13].w) * clamped) * 0.5f);

            float2 c9 = asfloat(cb128[9].xy);
            if (c9.x <= 0.0f && c9.y <= 0.0f)
            {
                cocVal = physCoc;
            }
            else
            {
                float4 r5 = asfloat(cb128[5]);
                if (r5.y > linZ)
                {
                    float t = saturate(legacy_mul(linZ - r5.x, rcp(r5.y - r5.x)));
                    float s = mad(t * t, mad(-2.0f, t, 3.0f), -1.0f);
                    cocVal  = min(physCoc, c9.x * s);
                }
                else
                {
                    cocVal = physCoc;
                    if (r5.z < linZ)
                    {
                        float t = saturate(legacy_mul(linZ - r5.z, rcp(r5.w - r5.z)));
                        cocVal  = max(physCoc, (c9.y * (t * t)) * mad(-2.0f, t, 3.0f));
                    }
                }
            }
        }

        cocVal = min(max(cocVal, -23.0f), 23.0f);
    }

    float m      = abs(min(cocMinus1, abs(cocVal)));
    float s0     = saturate(m - 0.5f);
    float blendA = saturate(s0 + s0);
    if (!(0.0f < blendA))
    {
        return float4(0.0f, 0.0f, 0.0f, blendA);
    }

    // Far-CoC jitter amplitude (wave-uniform).
    float farCoc = 0.0f;
    if (dofP.x < dofP.z)
    {
        if (cb128[14].z != 0u)
        {
            farCoc = asfloat(cb128[9].y);
        }
        else
        {
            float r = legacy_mul(dofP.x * dofP.y, rcp(dofP.z - dofP.x));
            float c = min(max(cb10z * r, -1.0f), 1.0f);
            farCoc  = asfloat(cb128[11].y) * ((asfloat(cb128[13].w) * c) * 0.5f);
        }
        farCoc = min(max(farCoc, -23.0f), 23.0f);
    }

    float4 r0      = asfloat(cb129[0]); // xy = invSize, zw = size
    float2 r1zw    = asfloat(cb129[1].zw);
    uint2  r2zw    = cb129[2].zw;

    float  jitterW  = saturate(asfloat(0x3d888889u) * (abs(farCoc) - 8.0f));
    uint   sh128    = (shiftWord & 3u) << 2u;
    uint   frameIdx = WaveReadLaneFirst(bufFrame.Load(1520u + sh128));

    int    ix     = int(float(r2zw.x) * i.uv.x);
    int    iy     = int(float(r2zw.y) * i.uv.y);
    uint   bnIdx  = (uint(ix) & 127u) | ((uint(iy) << 7u) & 16256u) | ((frameIdx << 14u) & 114688u);
    uint   bnWord = asuint(bufBlueNoise.Load(bnIdx).x);

    float2 jScale = r1zw * (asfloat(cb128[15].w) * jitterW);
    float2 bn     = float2(float(bnWord & 255u), float((bnWord >> 8u) & 255u));
    float2 bnOff  = mad(0.00390625f, bn + 0.5f, -0.5f);
    float2 jUV    = mad(jScale, bnOff, i.uv);

    // 4-tap B-spline bicubic filter.
    float2 tc      = mad(jUV, r0.zw, -0.5f);
    float2 tcFloor = floor(tc);
    float2 f       = mad(r0.zw, jUV, -0.5f - tcFloor);
    float2 omf     = 1.0f - f;
    float2 f2      = f * f;
    float2 omf2    = omf * omf;
    float2 f3      = f2 * f;
    float2 omf3    = omf2 * omf;

    float2 p1  = mad(3.0f, f3, mad(-6.0f, f2, 4.0f));
    float2 w01 = K_SIXTH * mad(omf2, omf, p1);
    float2 w23 = mad(-K_SIXTH, p1, mad(-K_SIXTH, omf3, 1.0f));

    float2 u01 = r0.xy * mad(K_SIXTH * p1, rcp(w01), tcFloor - 0.5f);
    float2 u23 = r0.xy * mad(K_SIXTH * f3, rcp(w23), tcFloor + 1.5f);

    float3 s00 = texBlur.SampleLevel(sLinearClamp, float2(u01.x, u01.y), 0.0f).xyz;
    float3 s01 = texBlur.SampleLevel(sLinearClamp, float2(u01.x, u23.y), 0.0f).xyz;
    float3 s10 = texBlur.SampleLevel(sLinearClamp, float2(u23.x, u01.y), 0.0f).xyz;
    float3 s11 = texBlur.SampleLevel(sLinearClamp, float2(u23.x, u23.y), 0.0f).xyz;

    float3 row0 = mad(s10, w23.x, s00 * w01.x);
    float3 row1 = mad(s11, w23.x, s01 * w01.x);
    float3 rgb  = mad(row1, w23.y, row0 * w01.y);
    return float4(rgb, blendA);
}
