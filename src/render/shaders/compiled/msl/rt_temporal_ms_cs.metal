#pragma clang diagnostic ignored "-Wmissing-prototypes"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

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

static inline __attribute__((always_inline))
int2 tracedPixel(thread const uint2& t, constant RtFrame& _58)
{
    uint s = _58.params.y;
    if (s <= 1u)
    {
        return int2(t);
    }
    uint k = (_58.params.x + (t.x + (t.y * 3u))) % (s * s);
    return int2((t * uint2(s)) + uint2(k % s, k / s));
}

static inline __attribute__((always_inline))
float sceneDepth(thread const int2& p, texture2d_ms<float> g_depth)
{
    return g_depth.read(uint2(p), 0).x;
}

static inline __attribute__((always_inline))
float3 worldAt(thread const float2& px, thread const float& depth, constant RtFrame& _58)
{
    float4 h = (((_58.pixelToWorld[0] * px.x) + (_58.pixelToWorld[1] * px.y)) + (_58.pixelToWorld[2] * depth)) + _58.pixelToWorld[3];
    return h.xyz / float3(h.w);
}

static inline __attribute__((always_inline))
void _main(thread const uint3& id, texture2d_ms<float> g_depth, constant RtFrame& _58, texture2d<float> g_current, texture2d<float, access::write> g_accum, texture2d<float> g_history)
{
    if ((id.x >= _58.sizes.z) || (id.y >= _58.sizes.w))
    {
        return;
    }
    float4 cur = g_current.read(uint2(int3(int2(id.xy), 0).xy), int3(int2(id.xy), 0).z);
    if (cur.w <= 0.0)
    {
        float4 storeTemp = float4(1.0, 1.0, 0.0, 0.0);
        g_accum.write(storeTemp, uint2(id.xy));
        return;
    }
    uint2 param = id.xy;
    int2 p = min(tracedPixel(param, _58), (int2(_58.sizes.xy) - int2(1)));
    int2 param_1 = p;
    float2 param_2 = float2(p) + float2(0.5);
    float param_3 = sceneDepth(param_1, g_depth);
    float3 w = worldAt(param_2, param_3, _58);
    float4 prev = (((_58.worldToPrev[0] * w.x) + (_58.worldToPrev[1] * w.y)) + (_58.worldToPrev[2] * w.z)) + _58.worldToPrev[3];
    float4 acc = float4(cur.xy, cur.z, 1.0);
    if (prev.w > 0.0)
    {
        float2 prevPx = prev.xy / float2(prev.w);
        float2 prevT = prevPx / float2(float(_58.params.y));
        if (all(prevT >= float2(0.0)) && all(prevT < float2(_58.sizes.zw)))
        {
            float4 h = g_history.read(uint2(int3(int2(prevT), 0).xy), int3(int2(prevT), 0).z);
            float expect = distance(w, _58.prevCamera.xyz);
            if ((h.w > 0.0) && (abs(h.z - expect) < ((0.02999999932944774627685546875 * expect) + 0.0500000007450580596923828125)))
            {
                float2 n = fast::min(h.ww + float2(1.0), _58.tune2.xy);
                float2 _332 = mix(h.xy, cur.xy, float2(1.0) / n);
                acc.x = _332.x;
                acc.y = _332.y;
                acc.w = fast::min(h.w + 1.0, fast::max(_58.tune2.x, _58.tune2.y));
            }
        }
    }
    acc.z = cur.z;
    g_accum.write(acc, uint2(id.xy));
}

kernel void vcs_main(constant RtFrame& _58 [[buffer(0)]], texture2d_ms<float> g_depth [[texture(0)]], texture2d<float> g_current [[texture(5)]], texture2d<float> g_history [[texture(6)]], texture2d<float, access::write> g_accum [[texture(17)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, g_depth, _58, g_current, g_accum, g_history);
}

