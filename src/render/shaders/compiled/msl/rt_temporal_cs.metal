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

static inline __attribute__((always_inline))
int2 tracedPixel(thread const uint2& t, constant RtFrame& _69)
{
    uint s = _69.params.y;
    if (s <= 1u)
    {
        return int2(t);
    }
    uint k = (_69.params.x + (t.x + (t.y * 3u))) % (s * s);
    return int2((t * uint2(s)) + uint2(k % s, k / s));
}

static inline __attribute__((always_inline))
float sceneDepth(thread const int2& p, texture2d<float> g_depth)
{
    return g_depth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x;
}

static inline __attribute__((always_inline))
float3 worldAt(thread const float2& px, thread const float& depth, constant RtFrame& _69)
{
    float4 h = (((_69.pixelToWorld[0] * px.x) + (_69.pixelToWorld[1] * px.y)) + (_69.pixelToWorld[2] * depth)) + _69.pixelToWorld[3];
    return h.xyz / float3(h.w);
}

static inline __attribute__((always_inline))
void _main(thread const uint3& id, texture2d<float> g_depth, constant RtFrame& _69, texture2d<float> g_current, texture2d<float> g_currentLocal, texture2d<float> g_currentBounce, texture2d<float, access::write> g_accum, texture2d<float, access::write> g_accumLocal, texture2d<float, access::write> g_accumBounce, texture2d<float> g_history, texture2d<float> g_historyLocal, texture2d<float> g_historyBounce)
{
    if ((id.x >= _69.sizes.z) || (id.y >= _69.sizes.w))
    {
        return;
    }
    float4 cur = g_current.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    float4 local = g_currentLocal.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    float4 bounce = g_currentBounce.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    if (cur.w <= 0.0)
    {
        float4 storeTemp = float4(1.0, 1.0, 0.0, 0.0);
        g_accum.write(storeTemp, uint2(id.xy));
        g_accumLocal.write(local, uint2(id.xy));
        float4 storeTemp_1 = float4(fast::max(bounce.xyz, float3(0.0)), bounce.w);
        g_accumBounce.write(storeTemp_1, uint2(id.xy));
        return;
    }
    uint2 param = id.xy;
    int2 p = min(tracedPixel(param, _69), (int2(_69.sizes.xy) - int2(1)));
    int2 param_1 = p;
    float2 param_2 = float2(p) + float2(0.5);
    float param_3 = sceneDepth(param_1, g_depth);
    float3 w = worldAt(param_2, param_3, _69);
    float4 prev = (((_69.worldToPrev[0] * w.x) + (_69.worldToPrev[1] * w.y)) + (_69.worldToPrev[2] * w.z)) + _69.worldToPrev[3];
    float4 acc = float4(cur.xy, cur.z, 1.0);
    if (prev.w > 0.0)
    {
        float2 prevPx = prev.xy / float2(prev.w);
        float2 prevT = prevPx / float2(float(_69.params.y));
        if (all(prevT >= float2(0.0)) && all(prevT < float2(_69.sizes.zw)))
        {
            int3 q = int3(int2(prevT), 0);
            float4 h = g_history.read(uint2(q.xy), q.z);
            float expect = distance(w, _69.prevCamera.xyz);
            if ((h.w > 0.0) && (abs(h.z - expect) < ((0.02999999932944774627685546875 * expect) + 0.0500000007450580596923828125)))
            {
                float2 n = fast::min(h.ww + float2(1.0), _69.tune2.xy);
                float2 _396 = mix(h.xy, cur.xy, float2(1.0) / n);
                acc.x = _396.x;
                acc.y = _396.y;
                acc.w = fast::min(h.w + 1.0, fast::max(fast::max(_69.tune2.x, _69.tune2.y), fast::max(_69.tune3.z, _69.tune3.w)));
                float4 _427 = local;
                float3 _437 = mix(g_historyLocal.read(uint2(q.xy), q.z).xyz, _427.xyz, float3(1.0 / fast::min(h.w + 1.0, _69.tune3.z)));
                local.x = _437.x;
                local.y = _437.y;
                local.z = _437.z;
                float3 hb = g_historyBounce.read(uint2(q.xy), q.z).xyz;
                float perSample = float(max(((_69.lightInfo.w & 255u) * (_69.lightInfo.w & 255u)), 1u));
                float _466 = bounce.x;
                float4 _469 = bounce;
                float3 _484 = (_466 >= 0.0) ? mix(hb, _469.xyz, float3(1.0 / fast::min(floor(h.w / perSample) + 1.0, _69.tune3.w))) : hb;
                bounce.x = _484.x;
                bounce.y = _484.y;
                bounce.z = _484.z;
            }
        }
    }
    if (bounce.x < 0.0)
    {
        bounce.x = 0.0;
        bounce.y = 0.0;
        bounce.z = 0.0;
    }
    acc.z = cur.z;
    g_accum.write(acc, uint2(id.xy));
    g_accumLocal.write(local, uint2(id.xy));
    g_accumBounce.write(bounce, uint2(id.xy));
}

kernel void vcs_main(constant RtFrame& _69 [[buffer(0)]], texture2d<float> g_depth [[texture(0)]], texture2d<float> g_currentLocal [[texture(1)]], texture2d<float> g_historyLocal [[texture(2)]], texture2d<float> g_currentBounce [[texture(3)]], texture2d<float> g_historyBounce [[texture(4)]], texture2d<float> g_current [[texture(5)]], texture2d<float> g_history [[texture(6)]], texture2d<float, access::write> g_accum [[texture(16)]], texture2d<float, access::write> g_accumLocal [[texture(17)]], texture2d<float, access::write> g_accumBounce [[texture(18)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    threadgroup spvUnsafeArray<uint, 2> gs_exposure;
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, g_depth, _69, g_current, g_currentLocal, g_currentBounce, g_accum, g_accumLocal, g_accumBounce, g_history, g_historyLocal, g_historyBounce);
}

