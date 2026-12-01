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

struct RtMask
{
    uint4 maskParams;
    uint4 maskRef;
};

struct g_maskOut
{
    uint _data[1];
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
    uint4 lightInfo;
    float4 tune3;
    float4 tune4;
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
    uint4 uv;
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

struct Light
{
    float4 posRadius;
    float4 colour;
    float4 dir;
};

struct g_lights
{
    Light _data[1];
};

struct g_masks
{
    uint _data[1];
};

static inline __attribute__((always_inline))
void _main(thread const uint3& id, constant RtMask& _41, texture2d<float> g_maskTexture, device g_maskOut& g_maskOut_1)
{
    if (id.x >= 512u)
    {
        return;
    }
    uint y = id.x / 4u;
    uint x0 = (id.x % 4u) * 32u;
    int2 size = int2(max(_41.maskParams.yz, uint2(1u)));
    uint bits = 0u;
    for (uint b = 0u; b < 32u; b++)
    {
        int2 t = min(int2(((float2(float(x0 + b), float(y)) + float2(0.5)) / float2(128.0)) * float2(size)), (size - int2(1)));
        float a = floor((g_maskTexture.read(uint2(int3(t, 0).xy), int3(t, 0).z).w * 255.0) + 0.5);
        float r = float(_41.maskRef.x);
        bool solid = (_41.maskParams.w == 0u) ? (a >= r) : ((_41.maskParams.w == 1u) ? (a > r) : (a >= 64.0));
        if (solid)
        {
            bits |= (1u << b);
        }
    }
    g_maskOut_1._data[(_41.maskParams.x * 512u) + id.x] = bits;
}

kernel void vcs_main(constant RtMask& _41 [[buffer(1)]], device g_maskOut& g_maskOut_1 [[buffer(20)]], texture2d<float> g_maskTexture [[texture(0)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    threadgroup spvUnsafeArray<uint, 2> gs_exposure;
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, _41, g_maskTexture, g_maskOut_1);
}

