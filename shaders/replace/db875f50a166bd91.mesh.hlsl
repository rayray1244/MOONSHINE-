// db875f50a166bd91, mesh: MS_VS_CascadeShadows_draw_f6ce4799
// Cascade shadow map mesh shader (quantized 24-24-16 static meshlets -> SV_Position).
//
// Interface (100% promoted; drops unused t255 SLOT_STRIDES):
//   - b0, space0: UserData (ud[0].x = shift 0 -> USER_PROMOTED_SRV_SHIFTS,
//     ud[3].x = meshletParam (dw 12), 16 DW)
//     Uses #2811 opaque row-zero guard (works on NVIDIA and non-NVIDIA).
//   - b128, space1: promoted root CBV (.cbvs, 2 DW): camera cascade view-proj (rows 22..25)
//   - t2,   space1: non-promoted root raw SRV (2 DW): vertex buffer / quantization header
//   - t128, space1: promoted root raw SRV (.srvs, 2 DW): 4x3 world transform matrix (64 B)
//   - t0,   space2: promoted table raw SRV (.tsrvs, 1 DW): meshlet stream, shift in bits [31:30]
//   - ResourceDescriptorHeap[slot]: indirect meshlet index buffer (Buffer<float4>)
//   - Total root signature: 23 DW <= 28 DW (saves 2 DW by dropping unused t255).
//
// Key lossless optimizations vs translated GFX10->DXIL (NumThreads=(32,1,1), 4x loop):
//   1. Calls exact SetMeshOutputCounts(vertCount, primCount) instead of fixed (128, 128) + 128 dummy tris.
//   2. Hoists ALL meshlet-uniform state (meshletIdx, indirect BufferLoad, meshHeader, mDesc,
//      t_vb header/quant bounds, 4x3 world matrix, and 4x4 VP matrix) ONCE outside the vertex/prim loops
//      instead of re-fetching every single one 4 times per meshlet!
//   3. Separates primitive index emission from vertex shading to cut live VGPR pressure.
//   4. Preserves exact SV_Position transform order (fmul -> FMad -> FMad -> fadd) for bit-exact shadows.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

cbuffer CamCb : register(b128, space1)
{
    float4 camCb[26];
};

ByteAddressBuffer t_vb       : register(t2,   space1);
ByteAddressBuffer xformBuf   : register(t128, space1); // (1, 1) 64 B, shift [1:0]
ByteAddressBuffer meshletBuf : register(t0,   space2); // (1, 0) raw,  shift [31:30]

static const uint RAW_MAX_OFFSET = 2147483584u;

struct VertexOut
{
    float4 pos : SV_Position;
};

[OutputTopology("triangle")]
[numthreads(32, 1, 1)]
void main(
    uint tid : SV_GroupIndex,
    uint3 groupId : SV_GroupID,
    out vertices VertexOut verts[128],
    out indices uint3 tris[128])
{
    // #2811: opaque 0 row offset for b0 UserData root constants (works on NVIDIA and non-NVIDIA).
    uint zeroRow      = WaveReadLaneFirst(groupId.x) >> 31u;
    uint shiftWord    = WaveReadLaneFirst(ud[0u + zeroRow].x);
    uint meshletParam = WaveReadLaneFirst(ud[3u + zeroRow].x); // dw 12

    uint sh0 = (shiftWord >> 28u) & 12u;
    uint gid = groupId.x & 0x01ffffffu;

    uint2 meshHeader = meshletBuf.Load2(sh0);

    uint meshletIdx;
    [branch]
    if ((meshletParam & 0x10000000u) != 0u)
    {
        uint listSlot = meshletParam & 1023u;
        uint listIdx  = ((meshletParam >> 6u) & 2097136u) + gid;
        Buffer<float4> indBuf = ResourceDescriptorHeap[listSlot];
        meshletIdx = WaveReadLaneFirst(asuint(indBuf.Load(listIdx).x)) & 65535u;
    }
    else
    {
        uint meshletCount = meshHeader.x & 131071u;
        meshletIdx = (gid < meshletCount) ? gid : 0u;
    }

    uint2 mDesc     = meshletBuf.Load2(((meshletIdx << 4u) | 12u) + sh0);
    uint  vertCount = (mDesc.x & 127u) + 1u;
    uint  primCount = ((mDesc.x >> 7u) & 127u) + 1u;
    uint  dataBase  = ((meshHeader.x << 4u) & 2097136u) | 12u;

    SetMeshOutputCounts(vertCount, primCount);

    // Emit triangle indices first to keep vertex/matrix registers out of the primitive loop.
    uint triStart = ((mDesc.x << 1u) & 65536u) | (mDesc.y >> 16u);
    for (uint p = tid; p < primCount; p += 32u)
    {
        uint triOff    = dataBase + ((triStart + p) << 2u) + sh0;
        uint packedTri = meshletBuf.Load(triOff);
        uint3 tri      = uint3(packedTri & 127u, (packedTri >> 7u) & 127u, (packedTri >> 14u) & 127u);
        bool oob       = (tri.x >= vertCount) || (tri.y >= vertCount) || (tri.z >= vertCount);
        tris[p]        = oob ? uint3(0u, 0u, 0u) : tri;
    }

    // Hoist uniform vertex-buffer metadata, 4x3 world transform, and cascade VP matrix ONCE per meshlet.
    uint   vbDesc0        = t_vb.Load(0u);
    uint   vbStride       = (vbDesc0 >> 3u) & 60u;
    uint   vbBase         = (vbDesc0 >> 7u) & 33554428u;
    uint4  qMinRaw        = t_vb.Load4(96u);
    float3 qMin           = asfloat(qMinRaw.xyz);
    uint   swizMode       = qMinRaw.w;
    float3 qScl           = asfloat(t_vb.Load3(112u));

    uint   sh128          = (shiftWord & 3u) << 2u;
    float3 m0             = asfloat(xformBuf.Load3(sh128));
    float3 m1             = asfloat(xformBuf.Load3(16u + sh128));
    float3 m2             = asfloat(xformBuf.Load3(32u + sh128));
    float3 m3             = asfloat(xformBuf.Load3(48u + sh128));

    float4 vp0            = camCb[22];
    float4 vp1            = camCb[23];
    float4 vp2            = camCb[24];
    float4 vp3            = camCb[25];

    uint   vertStart      = ((mDesc.x << 2u) & 65536u) | (mDesc.y & 65535u);
    uint   vertStreamBase = dataBase + (meshHeader.y << 2u) + (vertStart << 1u);

    // Opaque 1.0f prevents DXC from fusing `m3 + wp` / `vp3 + cp` into the preceding FMad,
    // keeping bit-exact parity with the original fmul -> FMad -> FMad -> fadd sequence.
    float one     = asfloat(0x3f800000u | zeroRow);
    bool  isSwiz0 = (swizMode == 0u);
    bool  isSwiz1 = (swizMode == 1u);

    for (uint v = tid; v < vertCount; v += 32u)
    {
        uint  idxByte = vertStreamBase + (v << 1u);
        uint  idxWord = meshletBuf.Load(min((idxByte & 0x7ffffffcu) + sh0, RAW_MAX_OFFSET));
        uint  vIdx    = ((idxByte & 2u) != 0u) ? (idxWord >> 16u) : (idxWord & 65535u);

        uint2 posRaw  = t_vb.Load2(mad(vbStride, vIdx, vbBase));
        uint  ux      = posRaw.x >> 8u;
        uint  uy      = (posRaw.x & 255u) | ((posRaw.y & 65535u) << 8u);
        uint  uz      = posRaw.y >> 16u;

        float decX    = mad(float(ux), qScl.x, qMin.x);
        float decY    = mad(float(uy), qScl.y, qMin.y);
        float decZ    = mad(float(uz), qScl.z, qMin.z);

        float3 localP = select(isSwiz0, float3(decZ, decY, decX),
                        select(isSwiz1, float3(decY, decZ, decX),
                                        float3(decX, decY, decZ)));

        // Exact worldPos = m3 + mad(m2, localP.z, mad(m1, localP.y, m0 * localP.x))
        float3 wp = mad(m2, localP.z, mad(m1, localP.y, m0 * localP.x));
        wp        = mad(wp, one, m3);

        // Exact clipPos = vp3 + mad(vp2, wp.z, mad(vp1, wp.y, vp0 * wp.x))
        float4 cp = mad(vp2, wp.z, mad(vp1, wp.y, vp0 * wp.x));
        verts[v].pos = mad(cp, one, vp3);
    }
}
