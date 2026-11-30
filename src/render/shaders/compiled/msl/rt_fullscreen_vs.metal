#pragma clang diagnostic ignored "-Wmissing-prototypes"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct FullOut
{
    float4 pos;
};

struct RtFrame
{
    float4 pixelToWorld[4];
    float4 worldToPrev[4];
    float4 camera;
    float4 prevCamera;
    float4 sunDir;
    float4 sunColour;
    float4 ambient;
    uint4 sizes;
    uint4 params;
    float4 tune;
    float4 tune2;
};

struct BvhNode
{
    float3 bmin;
    uint a;
    float3 bmax;
    uint b;
};

struct g_nodes
{
    BvhNode _data[1];
};

struct BvhTri
{
    float4 v0;
    float4 e1;
    float4 e2;
};

struct g_tris
{
    BvhTri _data[1];
};

struct Instance
{
    float4 toObject[3];
    uint root;
    uint pad0;
    uint pad1;
    uint pad2;
};

struct g_insts
{
    Instance _data[1];
};

struct vcs_main_out
{
    float4 gl_Position [[position]];
};

static inline __attribute__((always_inline))
FullOut _main(thread const uint& id)
{
    float2 uv = float2(float((id << uint(1)) & 2u), float(id & 2u));
    FullOut o;
    o.pos = float4((uv * float2(2.0, -2.0)) + float2(-1.0, 1.0), 0.0, 1.0);
    return o;
}

vertex vcs_main_out vcs_main(uint gl_VertexIndex [[vertex_id]])
{
    vcs_main_out out = {};
    uint id = gl_VertexIndex;
    uint param = id;
    out.gl_Position = _main(param).pos;
    return out;
}

