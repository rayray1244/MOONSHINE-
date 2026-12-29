// 577248728544d74b, compute: CS_ApplyCombinedDeferred_1e5750b4
// Full-screen volumetric fog / atmosphere deferred apply with blue-noise jittered
// 4-tap bilateral upsample, 9-tap ring fallback, 3D froxel fallback, sky planet-sphere
// distance clamp, water-surface depth gate, and interior volume fade-out.
//
// Interface (100% promoted, ZERO t252 / t245 / t253 / ResourceDescriptorHeap, 22 root dwords):
// - b0, space0: UserData (8 dwords = uint4[2]):
//     ud[1].z = USER_PROMOTED_SRV_SHIFTS (shift 6):
//               bits [1:0]=t128, [3:2]=t129, [5:4]=t130, [7:6]=t131,
//               bits [31:30]=t0 (space2 raw), [29:28]=t1 (space2 raw)
// - b128, b129, space1: 2 native root CBVs (.cbvs)
// - t128..t131, space1: 4 native root raw SRVs (.srvs)
// - t0..t12, space2: 13 descriptor-table SRVs in 1-DWORD promoted_bundle (.tsrvs)
// - u0, space2: 1 descriptor-table UAV (.tuavs)
// - s0, s1, space0: 2 immediate static samplers (s0=0x18500000 gather, s1=0x14000000 sample)
//
// Lossless optimizations vs translated Wave64->Wave32 DXIL:
// - Native [WaveSize(32)] [numthreads(8, 8, 1)]: eliminates the per-threadgroup LDS counter,
//   GroupMemoryBarrierWithGroupSync(), and InterlockedAdd wave-id emulation (129,600 barriers/frame at 4K).
// - Eliminates all 145 QuadReadLaneAt shuffles & 43 SampleGrad calls on 1-mip screen-space volumetric
//   targets (uses SampleLevel(..., 0.0f) with point-clamp s1).
// - Adds WaveActiveAllTrue(all(ok4)) coherent fast path (~95%+ of 4K waves): issues all 8 bilateral
//   texture fetches back-to-back in a single latency-hidden flight with zero per-tap branches.
// - Promotes entry (0, 23) as Texture2D<uint4> (t7 space2), eliminating t252, t245, and
//   CreateHandleFromHeap, and consolidating all 13 space2 SRVs into a single 1-DWORD bundle
//   (22 root DW vs 36 root DW).
// - Deduplicates the 2x identical above-water / below-water volumetric upsample + atmosphere +
//   interior fade bodies (~450 GFX10 insts each) into a single unified path after the water depth gate.
// - Collapses the 3x-unrolled 9-tap fallback ring loop into a single compact loop using the exact
//   9-entry console offset table.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

cbuffer CbVol : register(b128, space1)
{
    uint4 cb0[185];
};

cbuffer CbCam : register(b129, space1)
{
    uint4 cb1[13];
};

ByteAddressBuffer camBuf   : register(t128, space1); // slot 1 entry 0  (84 B)
ByteAddressBuffer expBuf   : register(t129, space1); // slot 0 entry 6  (16 B)
ByteAddressBuffer froxBuf  : register(t130, space1); // slot 0 entry 8  (600 B)
ByteAddressBuffer frameBuf : register(t131, space1); // slot 0 entry 9  (1524 B)

ByteAddressBuffer      roomFlagsBuf       : register(t0,  space2); // slot 0 entry 1  (stride 32)
ByteAddressBuffer      entRoomBuf         : register(t1,  space2); // slot 0 entry 16 (stride 48)
Texture2D<float4>      depthTex           : register(t2,  space2); // slot 1 entry 1
Texture2D<float4>      inscatterTex       : register(t3,  space2); // slot 1 entry 2
Texture2D<float4>      transmittanceTex   : register(t4,  space2); // slot 1 entry 3
Texture2D<float4>      volDepthTex        : register(t5,  space2); // slot 1 entry 4
Texture2D<float4>      waterDepthTex      : register(t6,  space2); // slot 1 entry 5
Texture2D<uint4>       interiorMaskTex    : register(t7,  space2); // slot 0 entry 23
Texture3D<float4>      froxelTransTex     : register(t8,  space2); // slot 0 entry 38
Texture2D<float4>      gbufEntityTex      : register(t9,  space2); // slot 0 entry 69
Texture2D<uint4>       waterMaskTex       : register(t10, space2); // slot 0 entry 71
Texture2DArray<float4> blueNoiseTex       : register(t11, space2); // slot 0 entry 75
Texture3D<float4>      froxelInscatterTex : register(t12, space2); // slot 0 entry 78

RWTexture2D<float4> outSceneTex : register(u0, space2); // slot 1 entry 6

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

static const uint  RAW_MAX_OFFSET = 2147483584u;
static const float LUMA_R         = 0.212500006f;  // 0x3e59999a
static const float LUMA_G         = 0.715399981f;  // 0x3f372474
static const float LUMA_B         = 0.0720999986f; // 0x3d93a92a

// Exact doubled 9-entry constant table from native code +0x17a8.
static const float2 FALLBACK_OFFS[9] = {
    float2(-1.0f,  1.0f),
    float2( 1.0f,  1.0f),
    float2( 1.0f, -1.0f),
    float2(-1.0f, -1.0f),
    float2(-1.0f,  0.0f),
    float2( 0.0f,  1.0f),
    float2( 1.0f,  0.0f),
    float2( 0.0f, -1.0f),
    float2( 0.0f,  0.0f)
};

uint srv_bias(uint idx)
{
    return ((ud[1].z >> (idx << 1u)) & 3u) << 2u;
}

uint tsrv_bias(uint treg)
{
    return ((ud[1].z >> (30u - (treg << 1u))) & 3u) << 2u;
}

// Matches GFX10 v_mul_legacy_f32(a, b) where b may be inf/NaN (from rcp/log2): 0 * inf/NaN -> 0.
float legacy_mul(float a, float b)
{
    return select(a == 0.0f, 0.0f, a * b);
}

[WaveSize(32)]
[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID)
{
    const uint2 pix = dtid.xy;

    const uint camBias   = srv_bias(0u);
    const uint expBias   = srv_bias(1u);
    const uint froxBias  = srv_bias(2u);
    const uint frameBias = srv_bias(3u);

    const uint2  maskMax      = frameBuf.Load2(frameBias + 0x384u) - 1u;
    const uint2  maskCoord    = min(uint2(pix.x, pix.y >> 4u), maskMax);
    const uint   bitMask      = 1u << (pix.y & 15u);

    const float  depth        = depthTex.Load(int3(pix, 0)).x;
    const uint   waterMask    = waterMaskTex.Load(int3(maskCoord, 0)).x;
    const float2 depthProj    = asfloat(cb0[26].zw);
    const float2 invScreenRes = asfloat(camBuf.Load2(camBias + 0x4cu));

    const float2 uv           = (float2(pix) + 0.5f) * invScreenRes;
    const float  linearZ      = depthProj.x * rcp((depthProj.y + 1.0f) - depth);
    const bool   isSky        = (0.0f >= depth);
    const uint   waterHit     = waterMask & bitMask;

    bool doApply = (waterHit == 0u);
    if (!doApply)
    {
        float2 waterProj  = asfloat(camBuf.Load2(camBias + 8u));
        float  waterDepth = waterDepthTex.Load(int3(pix, 0)).x;
        float  waterLinZ  = waterProj.x * rcp((waterProj.y + 1.0f) - waterDepth);
        doApply = !(waterLinZ > linearZ);
    }

    float3 inscatter = float3(0.0f, 0.0f, 0.0f);
    float3 trans     = float3(1.0f, 1.0f, 1.0f);

    if (doApply)
    {
        // 1. Blue-noise jittered bilateral filter footprint.
        const uint   framePhase = frameBuf.Load(frameBias + 0x5f0u) & 15u;
        const float2 invVolRes  = asfloat(cb0[27].xy);
        const float2 j01        = asfloat(cb0[79].xy);
        const float3 j234       = asfloat(cb0[80].xyz);

        const uint2  bnCoord    = pix & 63u;
        const float4 gathA      = transmittanceTex.GatherAlpha(s0, uv);
        const float  bnX        = blueNoiseTex.Load(int4(bnCoord.x, bnCoord.y, 0, 0)).x;
        const float  bnY        = blueNoiseTex.Load(int4(bnCoord.y, bnCoord.x, 0, 0)).x;

        const float4 scaledA    = mad(3.0f, gathA, 1.0f);
        const float  maxA       = max(max(scaledA.x, scaledA.y), max(scaledA.z, scaledA.w));
        const float  edgeW      = mad(-0.333333343f, min(3.0f, maxA - 1.0f), 1.0f);

        const float  tDist      = saturate(mad(linearZ, j234.y, j234.z));
        const float  jSpan      = mad(j234.x - j01.y, tDist, j01.y - j01.x);
        const float  jScale     = mad(jSpan, edgeW, j01.x);

        const float  phi        = (float)framePhase;
        const float  rX         = frac(mad(0.618033989f, phi, bnX));
        const float  rY         = frac(mad(0.618033989f, phi, bnY));
        const float2 jitterStep = invVolRes * (float2(rX, rY) * jScale);

        // 2. Sky planet-sphere intersection distance clamp.
        float refDepth = linearZ;
        if (isSky)
        {
            const float  R    = asfloat(cb0[145].w);
            const float  camH = asfloat(cb1[12].z);
            const float  ndcX = mad(uv.x,  2.0f, -1.0f);
            const float  ndcY = mad(uv.y, -2.0f,  1.0f);

            refDepth          = R + R;
            const float  h    = (max(camH, 0.0f) + (R + 1.0f)) - camH;
            const float  c    = mad(h, h, -(R * R));

            const float3 rx   = asfloat(camBuf.Load3(camBias + 0x10u));
            const float3 rz   = asfloat(camBuf.Load3(camBias + 0x1cu));
            const float3 ry   = asfloat(camBuf.Load3(camBias + 0x28u));

            const float  rayX = mad(rx.x, ndcX, mad(ndcY, rx.y, rx.z));
            const float  rayY = mad(ry.x, ndcX, mad(ndcY, ry.y, ry.z));
            const float  rayZ = mad(rz.x, ndcX, mad(ndcY, rz.y, rz.z));

            const float  b    = mad(h, rayY, h * rayY);
            const float  a    = mad(rayY, rayY, mad(rayX, rayX, rayZ * rayZ));
            const float  disc = mad(b, b, (-4.0f * a) * c);

            float t0 = -1.0f;
            float t1 = -1.0f;
            if ((abs(a) > 0.0f) && (disc >= 0.0f))
            {
                float sq    = sqrt(disc);
                float inv2a = rcp(a + a);
                t0          = legacy_mul(-b - sq, inv2a);
                t1          = legacy_mul(sq - b,  inv2a);
            }
            if (!((0.0f > t0) && (0.0f > t1)))
            {
                refDepth = min(refDepth, min(t0, t1));
            }
        }

        // 3. 4-tap bilateral volumetric depth test.
        const float uLo = mad(-0.5f, jitterStep.x, uv.x);
        const float uHi = mad( 0.5f, jitterStep.x, uv.x);
        const float vLo = mad(-0.5f, jitterStep.y, uv.y);
        const float vHi = mad( 0.5f, jitterStep.y, uv.y);

        const float2 tc0 = float2(uLo, vHi);
        const float2 tc1 = float2(uHi, vHi);
        const float2 tc2 = float2(uHi, vLo);
        const float2 tc3 = float2(uLo, vLo);

        const float  farClip = asfloat(camBuf.Load(camBias + 0x38u));
        const float4 d4      = float4(
            volDepthTex.SampleLevel(s1, tc0, 0.0f).x,
            volDepthTex.SampleLevel(s1, tc1, 0.0f).x,
            volDepthTex.SampleLevel(s1, tc2, 0.0f).x,
            volDepthTex.SampleLevel(s1, tc3, 0.0f).x);

        float4 diff = abs(d4 - refDepth);
        if (farClip < refDepth)
        {
            diff = select(farClip >= d4, diff, 0.0f);
        }

        const float4 relErr = diff * rcp(max(1e-5f, d4));
        const bool4  ok4    = (0.25f > relErr);

        float3 volInscatter;
        float3 volTrans;

        if (WaveActiveAllTrue(all(ok4)))
        {
            // Fast coherent path (~95%+ of 4K waves): issue all 8 fetches back-to-back with zero branches.
            float3 i0 = inscatterTex.SampleLevel(s1, tc0, 0.0f).xyz;
            float3 t0 = transmittanceTex.SampleLevel(s1, tc0, 0.0f).xyz;
            float3 i1 = inscatterTex.SampleLevel(s1, tc1, 0.0f).xyz;
            float3 t1 = transmittanceTex.SampleLevel(s1, tc1, 0.0f).xyz;
            float3 i2 = inscatterTex.SampleLevel(s1, tc2, 0.0f).xyz;
            float3 t2 = transmittanceTex.SampleLevel(s1, tc2, 0.0f).xyz;
            float3 i3 = inscatterTex.SampleLevel(s1, tc3, 0.0f).xyz;
            float3 t3 = transmittanceTex.SampleLevel(s1, tc3, 0.0f).xyz;

            volInscatter = (((i0 + i1) + i2) + i3) * 0.25f;
            volTrans     = (((t0 + t1) + t2) + t3) * 0.25f;
        }
        else if (any(ok4))
        {
            float3 sumIns = float3(0.0f, 0.0f, 0.0f);
            float3 sumTr  = float3(0.0f, 0.0f, 0.0f);
            float  cnt    = 0.0f;

            if (ok4.x)
            {
                cnt    = 1.0f;
                sumIns = inscatterTex.SampleLevel(s1, tc0, 0.0f).xyz;
                sumTr  = transmittanceTex.SampleLevel(s1, tc0, 0.0f).xyz;
            }
            if (ok4.y)
            {
                cnt    += 1.0f;
                sumIns += inscatterTex.SampleLevel(s1, tc1, 0.0f).xyz;
                sumTr  += transmittanceTex.SampleLevel(s1, tc1, 0.0f).xyz;
            }
            if (ok4.z)
            {
                cnt    += 1.0f;
                sumIns += inscatterTex.SampleLevel(s1, tc2, 0.0f).xyz;
                sumTr  += transmittanceTex.SampleLevel(s1, tc2, 0.0f).xyz;
            }
            if (ok4.w)
            {
                cnt    += 1.0f;
                sumIns += inscatterTex.SampleLevel(s1, tc3, 0.0f).xyz;
                sumTr  += transmittanceTex.SampleLevel(s1, tc3, 0.0f).xyz;
            }

            const float invCnt = rcp(cnt);
            volInscatter       = sumIns * invCnt;
            volTrans           = sumTr  * invCnt;
        }
        else
        {
            // 4. 9-tap fallback search ring (stops early at 4 valid taps).
            float3 sumIns = float3(0.0f, 0.0f, 0.0f);
            float3 sumTr  = float3(0.0f, 0.0f, 0.0f);
            float  cnt    = 0.0f;

            [loop]
            for (uint i = 0u; i < 9u; ++i)
            {
                float2 tc = mad(invVolRes, FALLBACK_OFFS[i], uv);
                float  d  = volDepthTex.SampleLevel(s1, tc, 0.0f).x;
                float  e  = abs(d - refDepth) * rcp(max(1e-5f, d));
                if (0.25f > e)
                {
                    cnt    += 1.0f;
                    sumIns += inscatterTex.SampleLevel(s1, tc, 0.0f).xyz;
                    sumTr  += transmittanceTex.SampleLevel(s1, tc, 0.0f).xyz;
                    if (cnt == 4.0f)
                    {
                        break;
                    }
                }
            }

            if (cnt > 0.0f)
            {
                const float invCnt = rcp(cnt);
                volInscatter       = sumIns * invCnt;
                volTrans           = sumTr  * invCnt;
            }
            else
            {
                // 5. 3D froxel volume fallback.
                const float  expInv   = asfloat(expBuf.Load(expBias + 4u));
                const float  froxMaxZ = asfloat(froxBuf.Load(froxBias + 0x240u));
                const float2 froxLog  = asfloat(froxBuf.Load2(froxBias + 0x250u));

                const float  zNorm    = saturate(legacy_mul(refDepth, rcp(froxMaxZ)));
                const float  zCoord   = legacy_mul(froxLog.x, log2(mad(zNorm, froxLog.y, 1.0f)));
                const float3 uvw      = float3(uv, zCoord);

                volInscatter          = froxelInscatterTex.SampleLevel(s1, uvw, 0.0f).xyz * expInv;
                volTrans              = froxelTransTex.SampleLevel(s1, uvw, 0.0f).xyz;
            }
        }

        // 6. Exposure scaling of inscatter.
        const float2 expPair = asfloat(expBuf.Load2(expBias));
        inscatter            = (volInscatter * expPair.x) * expPair.y;
        trans                = volTrans;

        // 7. Interior volume fog fade-out (non-sky pixels only).
        if (!isSky)
        {
            const float4 intParams = asfloat(cb0[184]);
            if (intParams.x > 0.0f)
            {
                const float2 entZW = gbufEntityTex.Load(int3(pix, 0)).zw;
                const uint   entId = ((uint)(255.0f * entZW.y) << 8u)
                                   | (uint)(255.0f * entZW.x);
                if (entId != 0xFFFFu)
                {
                    const uint b1Bias    = tsrv_bias(1u);
                    const uint b1Off     = min(entId * 48u + 12u, RAW_MAX_OFFSET - b1Bias) + b1Bias;
                    const uint roomIdx   = entRoomBuf.Load(b1Off) >> 16u;

                    const uint b0Bias    = tsrv_bias(0u);
                    const uint roomFlags = roomFlagsBuf.Load((roomIdx << 5u) + 4u + b0Bias);

                    if ((roomFlags & 0x8004u) == 4u)
                    {
                        const uint intMask = interiorMaskTex.Load(int3(maskCoord, 0)).x;
                        const bool intHit  = (intMask & bitMask) != 0u;
                        if (intHit == (waterHit != 0u))
                        {
                            const float zSpan = max(0.000100000005f, intParams.w - intParams.z);
                            const float zT    = saturate((linearZ - intParams.z) * rcp(zSpan));
                            const float fadeK = mad(intParams.y - 1.0f, zT, 1.0f);
                            const float keepK = mad(-fadeK, intParams.x, 1.0f);
                            const float addK  = intParams.x * fadeK;

                            inscatter         = inscatter * keepK;
                            trans             = mad(addK, 1.0f - trans, trans);
                        }
                    }
                }
            }
        }
    }

    // 8. Final read-modify-write blend into scene color UAV.
    const float4 scene    = outSceneTex[pix];
    const float  maxTrans = max(trans.x, max(trans.y, trans.z));
    const float  insLuma  = mad(LUMA_B, inscatter.z, mad(LUMA_R, inscatter.x, LUMA_G * inscatter.y));

    outSceneTex[pix] = float4(
        mad(scene.xyz, trans, inscatter),
        mad(scene.w, maxTrans, insLuma));
}
