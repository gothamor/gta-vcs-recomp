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

struct g_exposure
{
    uint _data[1];
};

struct RtMask
{
    uint4 maskParams;
    uint4 maskRef;
};

constant spvUnsafeArray<float, 3> _289 = spvUnsafeArray<float, 3>({ 0.375, 0.25, 0.0625 });

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& e)
{
    float3 n = float3(e, (1.0 - abs(e.x)) - abs(e.y));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _58 = n;
        float2 _64 = (float2(1.0) - abs(_58.yx)) * s;
        n.x = _64.x;
        n.y = _64.y;
    }
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
void _main(thread const uint3& id, constant RtFrame& _83, texture2d<float> g_current, texture2d<float> g_inLocal, texture2d<float> g_inBounce, texture2d<float, access::write> g_outBase, texture2d<float, access::write> g_outLocal, texture2d<float, access::write> g_outBounce)
{
    if ((id.x >= _83.sizes.z) || (id.y >= _83.sizes.w))
    {
        return;
    }
    float4 c = g_current.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    float4 cl = g_inLocal.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    float4 cb = g_inBounce.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    if (c.z <= 0.0)
    {
        g_outBase.write(c, uint2(id.xy));
        g_outLocal.write(cl, uint2(id.xy));
        g_outBounce.write(cb, uint2(id.xy));
        return;
    }
    int _step = int(_83.tune2.z);
    bool all3 = _83.tune2.z <= _83.tune4.x;
    float2 param = float2(cl.w, cb.w);
    float3 nc = octDecode(param);
    float2 sum = float2(0.0);
    float3 sumL = float3(0.0);
    float3 sumB = float3(0.0);
    float weights = 0.0;
    float weightsN = 0.0;
    for (int y = -2; y <= 2; y++)
    {
        for (int x = -2; x <= 2; x++)
        {
            int3 q = int3(clamp(int2(id.xy) + (int2(x, y) * int2(_step)), int2(0), int2(_83.sizes.zw) - int2(1)), 0);
            float4 s = g_current.read(uint2(q.xy), q.z);
            if (s.z <= 0.0)
            {
                continue;
            }
            float4 sl = g_inLocal.read(uint2(q.xy), q.z);
            float4 sb = g_inBounce.read(uint2(q.xy), q.z);
            float w = (_289[abs(x)] * _289[abs(y)]) * exp((-abs(s.z - c.z)) / ((0.0199999995529651641845703125 * c.z) + 0.0500000007450580596923828125));
            float2 param_1 = float2(sl.w, sb.w);
            float wn = w * powr(fast::clamp(dot(nc, octDecode(param_1)), 0.0, 1.0), 8.0);
            sum += (s.xy * w);
            weights += w;
            sumL += (sl.xyz * wn);
            sumB += (sb.xyz * wn);
            weightsN += wn;
        }
    }
    bool okN = weightsN > 9.9999999747524270787835121154785e-07;
    float4 storeTemp = float4((all3 && (weights > 0.0)) ? (sum / float2(weights)) : c.xy, c.z, c.w);
    g_outBase.write(storeTemp, uint2(id.xy));
    float4 storeTemp_1 = float4((all3 && okN) ? (sumL / float3(weightsN)) : cl.xyz, cl.w);
    g_outLocal.write(storeTemp_1, uint2(id.xy));
    float4 storeTemp_2 = float4(okN ? (sumB / float3(weightsN)) : cb.xyz, cb.w);
    g_outBounce.write(storeTemp_2, uint2(id.xy));
}

kernel void vcs_main(constant RtFrame& _83 [[buffer(0)]], texture2d<float> g_current [[texture(5)]], texture2d<float> g_inLocal [[texture(6)]], texture2d<float> g_inBounce [[texture(7)]], texture2d<float, access::write> g_outBase [[texture(16)]], texture2d<float, access::write> g_outLocal [[texture(17)]], texture2d<float, access::write> g_outBounce [[texture(18)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    threadgroup spvUnsafeArray<uint, 2> gs_exposure;
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, _83, g_current, g_inLocal, g_inBounce, g_outBase, g_outLocal, g_outBounce);
}

