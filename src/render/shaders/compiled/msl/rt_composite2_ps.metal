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
    float4 _entryPointOutput [[color(0)]];
};

static inline __attribute__((always_inline))
float sceneDepth(thread const int2& p, texture2d<float> g_depth)
{
    return g_depth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x;
}

static inline __attribute__((always_inline))
float3 worldAt(thread const float2& px, thread const float& depth, constant RtFrame& _84)
{
    float4 h = (((_84.pixelToWorld[0] * px.x) + (_84.pixelToWorld[1] * px.y)) + (_84.pixelToWorld[2] * depth)) + _84.pixelToWorld[3];
    return h.xyz / float3(h.w);
}

static inline __attribute__((always_inline))
bool gbufferHolds(thread const int2& p, thread const float& depth, constant RtFrame& _84, texture2d<float> g_albedo, texture2d<float> g_gbDepth)
{
    return (g_albedo.read(uint2(int3(p, 0).xy), int3(p, 0).z).w > 0.25) && (abs(g_gbDepth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x - depth) <= _84.tune.w);
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& e)
{
    float3 n = float3(e, (1.0 - abs(e.x)) - abs(e.y));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _147 = n;
        float2 _153 = (float2(1.0) - abs(_147.yx)) * s;
        n.x = _153.x;
        n.y = _153.y;
    }
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 depthNormal(thread const int2& p, thread const float3& w, texture2d<float> g_depth, constant RtFrame& _84)
{
    int2 size = int2(_84.sizes.xy);
    int2 px = int2(min((p.x + 1), (size.x - 1)), p.y);
    int2 nx = int2(max((p.x - 1), 0), p.y);
    int2 py = int2(p.x, min((p.y + 1), (size.y - 1)));
    int2 ny = int2(p.x, max((p.y - 1), 0));
    int2 param = p;
    float d0 = sceneDepth(param, g_depth);
    int2 param_1 = px;
    float dpx = sceneDepth(param_1, g_depth);
    int2 param_2 = nx;
    float dnx = sceneDepth(param_2, g_depth);
    int2 param_3 = py;
    float dpy = sceneDepth(param_3, g_depth);
    int2 param_4 = ny;
    float dny = sceneDepth(param_4, g_depth);
    float2 param_5 = float2(px) + float2(0.5);
    float param_6 = dpx;
    float2 param_7 = float2(nx) + float2(0.5);
    float param_8 = dnx;
    float3 wx = (abs(dpx - d0) < abs(dnx - d0)) ? (worldAt(param_5, param_6, _84) - w) : (w - worldAt(param_7, param_8, _84));
    float2 param_9 = float2(py) + float2(0.5);
    float param_10 = dpy;
    float2 param_11 = float2(ny) + float2(0.5);
    float param_12 = dny;
    float3 wy = (abs(dpy - d0) < abs(dny - d0)) ? (worldAt(param_9, param_10, _84) - w) : (w - worldAt(param_11, param_12, _84));
    float3 n = cross(wy, wx);
    float l = length(n);
    n = (l > 9.9999999600419720025001879548654e-13) ? (n / float3(l)) : float3(0.0, 0.0, 1.0);
    if (dot(n, w - _84.camera.xyz) > 0.0)
    {
        n = -n;
    }
    return n;
}

static inline __attribute__((always_inline))
float2 upsample(thread const int2& p, thread const float& dist, constant RtFrame& _84, texture2d<float> g_light)
{
    float s = float(_84.params.y);
    float2 t = ((float2(p) + float2(0.5)) / float2(s)) - float2(0.5);
    int2 i = int2(floor(t));
    float2 f = t - floor(t);
    float2 sum = float2(0.0);
    float weights = 0.0;
    for (int k = 0; k < 4; k++)
    {
        int2 o = int2(k & 1, k >> 1);
        int2 q = clamp(i + o, int2(0), int2(_84.sizes.zw) - int2(1));
        float4 v = g_light.read(uint2(int3(q, 0).xy), int3(q, 0).z);
        if (v.z <= 0.0)
        {
            continue;
        }
        float bw = (((o.x != int(0u)) ? f.x : (1.0 - f.x)) * ((o.y != int(0u)) ? f.y : (1.0 - f.y))) + 0.001000000047497451305389404296875;
        float w = bw * exp((-abs(v.z - dist)) / ((0.0199999995529651641845703125 * dist) + 0.0500000007450580596923828125));
        sum += (v.xy * w);
        weights += w;
    }
    return (weights > 9.9999997473787516355514526367188e-05) ? (sum / float2(weights)) : float2(1.0);
}

static inline __attribute__((always_inline))
float4 _main(thread const FullOut& i, texture2d<float> g_depth, constant RtFrame& _84, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_light, texture2d<float> g_normal, texture2d<float> g_baked)
{
    int2 p = int2(i.pos.xy);
    int2 param = p;
    float d = sceneDepth(param, g_depth);
    if (d <= 0.0)
    {
        discard_fragment();
        return float4(0.0);
    }
    float2 param_1 = float2(p) + float2(0.5);
    float param_2 = d;
    float3 w = worldAt(param_1, param_2, _84);
    float dist = distance(w, _84.camera.xyz);
    float fade = fast::clamp((_84.camera.w - dist) / (0.1500000059604644775390625 * _84.camera.w), 0.0, 1.0);
    int2 param_3 = p;
    float param_4 = d;
    bool held = gbufferHolds(param_3, param_4, _84, g_albedo, g_gbDepth);
    float2 param_5 = float2(g_normal.read(uint2(int3(p, 0).xy), int3(p, 0).z).xy);
    int2 param_6 = p;
    float3 param_7 = w;
    float3 n = held ? octDecode(param_5) : depthNormal(param_6, param_7, g_depth, _84);
    int2 param_8 = p;
    float param_9 = dist;
    float2 vis = (fade > 0.0) ? upsample(param_8, param_9, _84, g_light) : float2(1.0);
    float sky = mix(1.0, vis.y, _84.tune.x);
    float nl = (_84.sunColour.w > 0.0) ? fast::clamp(dot(n, _84.sunDir.xyz), 0.0, 1.0) : 0.0;
    float3 S = _84.sunColour.xyz * nl;
    float3 A = _84.ambient.xyz;
    float3 ratio = ((A * sky) + (S * vis.x)) / fast::max(A + S, float3(1.0));
    float4 albedo = g_albedo.read(uint2(int3(p, 0).xy), int3(p, 0).z);
    float4 baked = g_baked.read(uint2(int3(p, 0).xy), int3(p, 0).z);
    bool full = ((_84.tune.z > 1.5) && held) && (albedo.w > 0.75);
    if (!full)
    {
        discard_fragment();
        return float4(0.0);
    }
    float3 B = baked.xyz * 255.0;
    float lit = dot(((A * sky) + (S * vis.x)) * 0.5, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625));
    float3 L = mix(B * (lit / fast::max(dot(B, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)), 4.0)), B, float3(_84.tune.y));
    float3 expected = fast::min((albedo.xyz * B) / float3(128.0), float3(1.0));
    float3 target = fast::min((albedo.xyz * L) / float3(128.0), float3(1.0));
    float3 delta = (target - expected) * (baked.w * fade);
    return float4(fast::max(-delta, float3(0.0)), 0.0);
}

fragment vcs_main_out vcs_main(constant RtFrame& _84 [[buffer(0)]], texture2d<float> g_depth [[texture(0)]], texture2d<float> g_albedo [[texture(1)]], texture2d<float> g_baked [[texture(2)]], texture2d<float> g_normal [[texture(3)]], texture2d<float> g_gbDepth [[texture(4)]], texture2d<float> g_light [[texture(5)]], float4 gl_FragCoord [[position]])
{
    vcs_main_out out = {};
    FullOut i;
    i.pos = gl_FragCoord;
    FullOut param = i;
    float4 _749 = _main(param, g_depth, _84, g_albedo, g_gbDepth, g_light, g_normal, g_baked);
    out._entryPointOutput = _749;
    return out;
}

