#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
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

constant spvUnsafeArray<float, 3> _161 = spvUnsafeArray<float, 3>({ 0.375, 0.25, 0.0625 });

static inline __attribute__((always_inline))
void _main(thread const uint3& id, constant RtFrame& _25, texture2d<float> g_current, texture2d<float, access::write> g_filtered)
{
    if ((id.x >= _25.sizes.z) || (id.y >= _25.sizes.w))
    {
        return;
    }
    float4 c = g_current.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    if (c.z <= 0.0)
    {
        g_filtered.write(c, uint2(id.xy));
        return;
    }
    int _step = int(_25.tune2.z);
    float2 sum = float2(0.0);
    float weights = 0.0;
    for (int y = -2; y <= 2; y++)
    {
        for (int x = -2; x <= 2; x++)
        {
            int2 q = clamp(int2(id.xy) + (int2(x, y) * int2(_step)), int2(0), int2(_25.sizes.zw) - int2(1));
            float4 s = g_current.read(uint2(int3(q, 0).xy), int3(q, 0).z);
            if (s.z <= 0.0)
            {
                continue;
            }
            float w = (_161[abs(x)] * _161[abs(y)]) * exp((-abs(s.z - c.z)) / ((0.0199999995529651641845703125 * c.z) + 0.0500000007450580596923828125));
            sum += (s.xy * w);
            weights += w;
        }
    }
    float4 storeTemp = float4((weights > 0.0) ? (sum / float2(weights)) : c.xy, c.z, c.w);
    g_filtered.write(storeTemp, uint2(id.xy));
}

kernel void vcs_main(constant RtFrame& _25 [[buffer(0)]], texture2d<float> g_current [[texture(5)]], texture2d<float, access::write> g_filtered [[texture(18)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, _25, g_current, g_filtered);
}

