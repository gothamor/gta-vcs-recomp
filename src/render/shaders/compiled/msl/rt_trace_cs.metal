#pragma clang diagnostic ignored "-Wunused-variable"
#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"

#include <metal_stdlib>
#include <simd/simd.h>
#include <metal_atomic>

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

struct BvhTri
{
    float4 v0;
    float4 e1;
    float4 e2;
};

struct Instance
{
    spvUnsafeArray<float4, 3> toObject;
    uint root;
    uint pad0;
    uint pad1;
    uint pad2;
};

struct Surface
{
    short valid;
    float3 pos;
    float3 nrm;
    float dist;
};

struct Light
{
    float4 posRadius;
    float4 colour;
    float4 dir;
};

struct BvhNode
{
    float3 bmin;
    uint a;
    float3 bmax;
    uint b;
};

struct BvhNode_1
{
    packed_float3 bmin;
    uint a;
    packed_float3 bmax;
    uint b;
};

struct g_nodes
{
    BvhNode_1 _data[1];
};

struct BvhTri_1
{
    float4 v0;
    float4 e1;
    float4 e2;
};

struct g_tris
{
    BvhTri_1 _data[1];
};

struct Instance_1
{
    float4 toObject[3];
    uint root;
    uint pad0;
    uint pad1;
    uint pad2;
};

struct g_insts
{
    Instance_1 _data[1];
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

struct Light_1
{
    float4 posRadius;
    float4 colour;
    float4 dir;
};

struct g_lights
{
    Light_1 _data[1];
};

struct g_exposure
{
    uint _data[1];
};

struct g_exposureIn
{
    uint _data[1];
};

static inline __attribute__((always_inline))
int2 tracedPixel(thread const uint2& t, constant RtFrame& _768)
{
    uint s = _768.params.y;
    if (s <= 1u)
    {
        return int2(t);
    }
    uint k = (_768.params.x + (t.x + (t.y * 3u))) % (s * s);
    return int2((t * uint2(s)) + uint2(k % s, k / s));
}

static inline __attribute__((always_inline))
float sceneDepth(thread const int2& p, texture2d<float> g_depth)
{
    return g_depth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x;
}

static inline __attribute__((always_inline))
float3 worldAt(thread const float2& px, thread const float& depth, constant RtFrame& _768)
{
    float4 h = (((_768.pixelToWorld[0] * px.x) + (_768.pixelToWorld[1] * px.y)) + (_768.pixelToWorld[2] * depth)) + _768.pixelToWorld[3];
    return h.xyz / float3(h.w);
}

static inline __attribute__((always_inline))
bool gbufferHolds(thread const int2& p, thread const float& depth, constant RtFrame& _768, texture2d<float> g_albedo, texture2d<float> g_gbDepth)
{
    return (g_albedo.read(uint2(int3(p, 0).xy), int3(p, 0).z).w > 0.25) && (abs(g_gbDepth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x - depth) <= _768.tune.w);
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& e)
{
    float3 n = float3(e, (1.0 - abs(e.x)) - abs(e.y));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _823 = n;
        float2 _829 = (float2(1.0) - abs(_823.yx)) * s;
        n.x = _829.x;
        n.y = _829.y;
    }
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 depthNormal(thread const int2& p, thread const float3& w, texture2d<float> g_depth, constant RtFrame& _768)
{
    int2 size = int2(_768.sizes.xy);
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
    float3 wx = (abs(dpx - d0) < abs(dnx - d0)) ? (worldAt(param_5, param_6, _768) - w) : (w - worldAt(param_7, param_8, _768));
    float2 param_9 = float2(py) + float2(0.5);
    float param_10 = dpy;
    float2 param_11 = float2(ny) + float2(0.5);
    float param_12 = dny;
    float3 wy = (abs(dpy - d0) < abs(dny - d0)) ? (worldAt(param_9, param_10, _768) - w) : (w - worldAt(param_11, param_12, _768));
    float3 n = cross(wy, wx);
    float l = length(n);
    n = (l > 9.9999999600419720025001879548654e-13) ? (n / float3(l)) : float3(0.0, 0.0, 1.0);
    if (dot(n, w - _768.camera.xyz) > 0.0)
    {
        n = -n;
    }
    return n;
}

static inline __attribute__((always_inline))
Surface surfaceAt(thread const int2& p, texture2d<float> g_depth, constant RtFrame& _768, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal)
{
    Surface s;
    s.valid = short(false);
    s.nrm = float3(0.0);
    s.pos = float3(0.0);
    s.dist = 0.0;
    int2 param = p;
    float d = sceneDepth(param, g_depth);
    if (d <= 0.0)
    {
        return s;
    }
    float2 param_1 = float2(p) + float2(0.5);
    float param_2 = d;
    s.pos = worldAt(param_1, param_2, _768);
    s.dist = distance(s.pos, _768.camera.xyz);
    float3 _finitetmp = s.pos;
    bool3 _1126 = not(isnan(_finitetmp));
    bool3 _1129 = not(isinf(_finitetmp));
    s.valid = short((s.dist < _768.camera.w) && all(bool3(_1126.x && _1129.x, _1126.y && _1129.y, _1126.z && _1129.z)));
    int2 param_3 = p;
    float param_4 = d;
    float2 param_5 = float2(g_normal.read(uint2(int3(p, 0).xy), int3(p, 0).z).xy);
    int2 param_6 = p;
    float3 param_7 = s.pos;
    s.nrm = gbufferHolds(param_3, param_4, _768, g_albedo, g_gbDepth) ? octDecode(param_5) : depthNormal(param_6, param_7, g_depth, _768);
    return s;
}

static inline __attribute__((always_inline))
void basis(thread const float3& n, thread float3& t, thread float3& b)
{
    float3 up = (abs(n.z) < 0.999000012874603271484375) ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    t = fast::normalize(cross(up, n));
    b = cross(n, t);
}

static inline __attribute__((always_inline))
uint pcg(thread const uint& v)
{
    uint state = (v * 747796405u) + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

static inline __attribute__((always_inline))
float2 rand2(thread const uint2& p, thread const uint& salt, constant RtFrame& _768)
{
    uint param = (_768.params.x * 8u) + salt;
    uint param_1 = p.y + pcg(param);
    uint param_2 = p.x + pcg(param_1);
    uint h = pcg(param_2);
    return float2(float(h & 65535u), float(h >> uint(16))) / float2(65536.0);
}

static inline __attribute__((always_inline))
float3 safeInv(thread const float3& d)
{
    return float3(1.0) / float3((abs(d.x) < 9.9999999600419720025001879548654e-13) ? ((d.x < 0.0) ? (-9.9999999600419720025001879548654e-13) : 9.9999999600419720025001879548654e-13) : d.x, (abs(d.y) < 9.9999999600419720025001879548654e-13) ? ((d.y < 0.0) ? (-9.9999999600419720025001879548654e-13) : 9.9999999600419720025001879548654e-13) : d.y, (abs(d.z) < 9.9999999600419720025001879548654e-13) ? ((d.z < 0.0) ? (-9.9999999600419720025001879548654e-13) : 9.9999999600419720025001879548654e-13) : d.z);
}

static inline __attribute__((always_inline))
bool slab(thread const float3& bmin, thread const float3& bmax, thread const float3& o, thread const float3& inv, thread const float& tmax)
{
    float3 a = (bmin - o) * inv;
    float3 b = (bmax - o) * inv;
    float3 lo = fast::min(a, b);
    float3 hi = fast::max(a, b);
    float t0 = fast::max(fast::max(lo.x, lo.y), fast::max(lo.z, 0.0));
    float t1 = fast::min(fast::min(hi.x, hi.y), fast::min(hi.z, tmax));
    return t0 <= t1;
}

static inline __attribute__((always_inline))
float3 objectPoint(thread const Instance& ins, thread const float3& p)
{
    float4 p1 = float4(p, 1.0);
    return float3(dot(ins.toObject[0], p1), dot(ins.toObject[1], p1), dot(ins.toObject[2], p1));
}

static inline __attribute__((always_inline))
float3 objectDir(thread const Instance& ins, thread const float3& d)
{
    float4 d0 = float4(d, 0.0);
    return float3(dot(ins.toObject[0], d0), dot(ins.toObject[1], d0), dot(ins.toObject[2], d0));
}

static inline __attribute__((always_inline))
float triT(thread const BvhTri& t, thread const float3& o, thread const float3& d)
{
    float3 p = cross(d, t.e2.xyz);
    float det = dot(t.e1.xyz, p);
    if (abs(det) < 9.9999999600419720025001879548654e-13)
    {
        return -1.0;
    }
    float inv = 1.0 / det;
    float3 s = o - t.v0.xyz;
    float u = dot(s, p) * inv;
    if ((u < 0.0) || (u > 1.0))
    {
        return -1.0;
    }
    float3 q = cross(s, t.e1.xyz);
    float v = dot(d, q) * inv;
    if ((v < 0.0) || ((u + v) > 1.0))
    {
        return -1.0;
    }
    return dot(t.e2.xyz, q) * inv;
}

static inline __attribute__((always_inline))
bool hitTri(thread const BvhTri& t, thread const float3& o, thread const float3& d, thread const float& tmax)
{
    BvhTri param = t;
    float3 param_1 = o;
    float3 param_2 = d;
    float h = triT(param, param_1, param_2);
    return (h > 9.9999997473787516355514526367188e-06) && (h < tmax);
}

static inline __attribute__((always_inline))
bool blasOccluded(thread const uint& root, thread const float3& o, thread const float3& d, thread const float& tmax, device g_nodes& g_nodes_1, device g_tris& g_tris_1)
{
    float3 param = d;
    float3 inv = safeInv(param);
    uint sp = 0u;
    uint node = root;
    spvUnsafeArray<uint, 32> stack;
    for (uint guard = 0u; guard < 4096u; guard++)
    {
        BvhNode _373;
        _373.bmin = float3(g_nodes_1._data[node].bmin);
        _373.a = g_nodes_1._data[node].a;
        _373.bmax = float3(g_nodes_1._data[node].bmax);
        _373.b = g_nodes_1._data[node].b;
        BvhNode n = _373;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _404 = n.a + i;
                BvhTri _409;
                _409.v0 = g_tris_1._data[_404].v0;
                _409.e1 = g_tris_1._data[_404].e1;
                _409.e2 = g_tris_1._data[_404].e2;
                BvhTri param_1 = _409;
                float3 param_2 = o;
                float3 param_3 = d;
                float param_4 = tmax;
                if (hitTri(param_1, param_2, param_3, param_4))
                {
                    return true;
                }
            }
        }
        else
        {
            BvhNode _429;
            _429.bmin = float3(g_nodes_1._data[n.a].bmin);
            _429.a = g_nodes_1._data[n.a].a;
            _429.bmax = float3(g_nodes_1._data[n.a].bmax);
            _429.b = g_nodes_1._data[n.a].b;
            BvhNode l = _429;
            BvhNode _435;
            _435.bmin = float3(g_nodes_1._data[n.b].bmin);
            _435.a = g_nodes_1._data[n.b].a;
            _435.bmax = float3(g_nodes_1._data[n.b].bmax);
            _435.b = g_nodes_1._data[n.b].b;
            BvhNode r = _435;
            float3 param_5 = l.bmin;
            float3 param_6 = l.bmax;
            float3 param_7 = o;
            float3 param_8 = inv;
            float param_9 = tmax;
            bool hl = slab(param_5, param_6, param_7, param_8, param_9);
            float3 param_10 = r.bmin;
            float3 param_11 = r.bmax;
            float3 param_12 = o;
            float3 param_13 = inv;
            float param_14 = tmax;
            bool hr = slab(param_10, param_11, param_12, param_13, param_14);
            if (hl && hr)
            {
                if (sp < 32u)
                {
                    uint _478 = sp;
                    sp = _478 + uint(1);
                    stack[_478] = n.b;
                }
                node = n.a;
                continue;
            }
            if (hl || hr)
            {
                node = hl ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0u)
        {
            return false;
        }
        uint _504 = sp;
        uint _505 = _504 - uint(1);
        sp = _505;
        node = stack[_505];
    }
    return false;
}

static inline __attribute__((always_inline))
bool occluded(thread const float3& o, thread const float3& d, thread const float& tmax, device g_nodes& g_nodes_1, device g_tris& g_tris_1, device g_nodes& g_tlas, device g_insts& g_insts_1)
{
    float3 param = d;
    float3 inv = safeInv(param);
    BvhNode _562;
    _562.bmin = float3(g_tlas._data[0].bmin);
    _562.a = g_tlas._data[0].a;
    _562.bmax = float3(g_tlas._data[0].bmax);
    _562.b = g_tlas._data[0].b;
    BvhNode root = _562;
    float3 param_1 = root.bmin;
    float3 param_2 = root.bmax;
    float3 param_3 = o;
    float3 param_4 = inv;
    float param_5 = tmax;
    if (!slab(param_1, param_2, param_3, param_4, param_5))
    {
        return false;
    }
    uint sp = 0u;
    uint node = 0u;
    spvUnsafeArray<uint, 24> stack;
    for (uint guard = 0u; guard < 8192u; guard++)
    {
        BvhNode _595;
        _595.bmin = float3(g_tlas._data[node].bmin);
        _595.a = g_tlas._data[node].a;
        _595.bmax = float3(g_tlas._data[node].bmax);
        _595.b = g_tlas._data[node].b;
        BvhNode n = _595;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _625 = n.a + i;
                Instance _629;
                _629.toObject[0] = g_insts_1._data[_625].toObject[0];
                _629.toObject[1] = g_insts_1._data[_625].toObject[1];
                _629.toObject[2] = g_insts_1._data[_625].toObject[2];
                _629.root = g_insts_1._data[_625].root;
                _629.pad0 = g_insts_1._data[_625].pad0;
                _629.pad1 = g_insts_1._data[_625].pad1;
                _629.pad2 = g_insts_1._data[_625].pad2;
                Instance ins = _629;
                Instance param_6 = ins;
                float3 param_7 = o;
                Instance param_8 = ins;
                float3 param_9 = d;
                uint param_10 = ins.root;
                float3 param_11 = objectPoint(param_6, param_7);
                float3 param_12 = objectDir(param_8, param_9);
                float param_13 = tmax;
                if (blasOccluded(param_10, param_11, param_12, param_13, g_nodes_1, g_tris_1))
                {
                    return true;
                }
            }
        }
        else
        {
            BvhNode _659;
            _659.bmin = float3(g_tlas._data[n.a].bmin);
            _659.a = g_tlas._data[n.a].a;
            _659.bmax = float3(g_tlas._data[n.a].bmax);
            _659.b = g_tlas._data[n.a].b;
            BvhNode l = _659;
            BvhNode _665;
            _665.bmin = float3(g_tlas._data[n.b].bmin);
            _665.a = g_tlas._data[n.b].a;
            _665.bmax = float3(g_tlas._data[n.b].bmax);
            _665.b = g_tlas._data[n.b].b;
            BvhNode r = _665;
            float3 param_14 = l.bmin;
            float3 param_15 = l.bmax;
            float3 param_16 = o;
            float3 param_17 = inv;
            float param_18 = tmax;
            bool hl = slab(param_14, param_15, param_16, param_17, param_18);
            float3 param_19 = r.bmin;
            float3 param_20 = r.bmax;
            float3 param_21 = o;
            float3 param_22 = inv;
            float param_23 = tmax;
            bool hr = slab(param_19, param_20, param_21, param_22, param_23);
            if (hl && hr)
            {
                if (sp < 24u)
                {
                    uint _707 = sp;
                    sp = _707 + uint(1);
                    stack[_707] = n.b;
                }
                node = n.a;
                continue;
            }
            if (hl || hr)
            {
                node = hl ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0u)
        {
            return false;
        }
        uint _732 = sp;
        uint _733 = _732 - uint(1);
        sp = _733;
        node = stack[_733];
    }
    return false;
}

static inline __attribute__((always_inline))
float3 cosineDir(thread const float3& n, thread const float2& r)
{
    float3 param = n;
    float3 param_1;
    float3 param_2;
    basis(param, param_1, param_2);
    float3 t = param_1;
    float3 b = param_2;
    float sr = sqrt(r.x);
    float phi = 6.283185482025146484375 * r.y;
    return fast::normalize(((t * (sr * cos(phi))) + (b * (sr * sin(phi)))) + (n * sqrt(fast::max(0.0, 1.0 - r.x))));
}

static inline __attribute__((always_inline))
float3 lampAt(thread const Light& L, thread const float3& p, thread const float3& n, thread float3& toLight)
{
    toLight = L.posRadius.xyz - p;
    float d2 = dot(toLight, toLight);
    float r2 = L.posRadius.w * L.posRadius.w;
    if ((d2 >= r2) || (d2 < 9.9999999747524270787835121154785e-07))
    {
        return float3(0.0);
    }
    float3 l = toLight * rsqrt(d2);
    float nl = dot(n, l);
    if (nl <= 0.0)
    {
        return float3(0.0);
    }
    float fall = 1.0 - (d2 / r2);
    float near = 1.0 / (1.0 + ((4.0 * d2) / r2));
    float spot = 1.0;
    if (L.colour.w > 0.5)
    {
        spot = smoothstep(L.dir.w, mix(L.dir.w, 1.0, 0.5), dot(-l, L.dir.xyz));
    }
    return L.colour.xyz * ((((fall * fall) * near) * nl) * spot);
}

static inline __attribute__((always_inline))
float3 lamps(thread const float3& p, thread const float3& n, thread const float3& origin, thread const uint& shadows, thread const uint2& seed, device g_nodes& g_nodes_1, device g_tris& g_tris_1, device g_nodes& g_tlas, device g_insts& g_insts_1, constant RtFrame& _768, device g_lights& g_lights_1)
{
    float3 open = float3(0.0);
    spvUnsafeArray<float3, 4> strongC;
    spvUnsafeArray<float3, 4> strongL;
    spvUnsafeArray<float, 4> strongY;
    for (uint k = 0u; k < 4u; k++)
    {
        strongC[k] = float3(0.0);
        strongL[k] = float3(0.0);
        strongY[k] = 0.0;
    }
    float3 param_3;
    for (uint i = 0u; i < _768.lightInfo.x; i++)
    {
        Light _1414;
        _1414.posRadius = g_lights_1._data[i].posRadius;
        _1414.colour = g_lights_1._data[i].colour;
        _1414.dir = g_lights_1._data[i].dir;
        Light L = _1414;
        Light param = L;
        float3 param_1 = p;
        float3 param_2 = n;
        float3 _1424 = lampAt(param, param_1, param_2, param_3);
        float3 toLight = param_3;
        float3 c = _1424;
        float y = dot(c, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625));
        if (y <= 0.00999999977648258209228515625)
        {
            continue;
        }
        uint weakest = 0u;
        for (uint k_1 = 1u; k_1 < 4u; k_1++)
        {
            if ((k_1 < shadows) && (strongY[k_1] < strongY[weakest]))
            {
                weakest = k_1;
            }
        }
        if ((shadows > 0u) && (y > strongY[weakest]))
        {
            open += strongC[weakest];
            strongC[weakest] = c;
            strongL[weakest] = L.posRadius.xyz;
            strongY[weakest] = y;
        }
        else
        {
            open += c;
        }
    }
    float3 sum = open;
    for (uint k_2 = 0u; k_2 < 4u; k_2++)
    {
        if ((k_2 >= shadows) || (strongY[k_2] <= 0.0))
        {
            continue;
        }
        uint2 param_4 = seed;
        uint param_5 = 16u + k_2;
        float2 r = rand2(param_4, param_5, _768);
        float3 j = float3(r.x - 0.5, r.y - 0.5, fract((r.x * 7.309999942779541015625) + (r.y * 3.1700000762939453125)) - 0.5) * 0.300000011920928955078125;
        float3 to = (strongL[k_2] + j) - origin;
        float len = length(to);
        float3 param_6 = origin;
        float3 param_7 = to;
        float param_8 = fast::max(0.0, 1.0 - (0.3499999940395355224609375 / fast::max(len, 0.001000000047497451305389404296875)));
        if (!occluded(param_6, param_7, param_8, g_nodes_1, g_tris_1, g_tlas, g_insts_1))
        {
            sum += strongC[k_2];
        }
    }
    return sum;
}

static inline __attribute__((always_inline))
float2 octEncode(thread float3& n)
{
    n /= float3((abs(n.x) + abs(n.y)) + abs(n.z));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _867 = n;
        float2 _873 = (float2(1.0) - abs(_867.yx)) * s;
        n.x = _873.x;
        n.y = _873.y;
    }
    return n.xy;
}

static inline __attribute__((always_inline))
void traceAt(thread const uint2& id, thread float& expB, thread float& expL, device g_nodes& g_nodes_1, device g_tris& g_tris_1, device g_nodes& g_tlas, device g_insts& g_insts_1, texture2d<float> g_depth, constant RtFrame& _768, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal, device g_lights& g_lights_1, texture2d<float, access::write> g_traced, texture2d<float, access::write> g_tracedLocal, texture2d<float, access::write> g_tracedBounce, texture2d<float> g_baked)
{
    uint2 param = id;
    int2 p = min(tracedPixel(param, _768), (int2(_768.sizes.xy) - int2(1)));
    int2 param_1 = p;
    Surface s = surfaceAt(param_1, g_depth, _768, g_albedo, g_gbDepth, g_normal);
    if (!bool(s.valid))
    {
        float4 storeTemp = float4(1.0, 1.0, 0.0, 0.0);
        g_traced.write(storeTemp, uint2(id));
        float4 storeTemp_1 = float4(0.0);
        g_tracedLocal.write(storeTemp_1, uint2(id));
        float4 storeTemp_2 = float4(0.0);
        g_tracedBounce.write(storeTemp_2, uint2(id));
        return;
    }
    int2 param_2 = p;
    int2 param_3 = p;
    float param_4 = sceneDepth(param_2, g_depth);
    if (((s.dist < (_768.camera.w * 0.85000002384185791015625)) && (g_albedo.read(uint2(int3(p, 0).xy), int3(p, 0).z).w > 0.75)) && gbufferHolds(param_3, param_4, _768, g_albedo, g_gbDepth))
    {
        float nl = (_768.sunColour.w > 0.0) ? fast::clamp(dot(s.nrm, _768.sunDir.xyz), 0.0, 1.0) : 0.0;
        expB = dot(g_baked.read(uint2(int3(p, 0).xy), int3(p, 0).z).xyz * 255.0, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625));
        expL = dot((_768.ambient.xyz + (_768.sunColour.xyz * nl)) * 0.5, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625));
    }
    float bias0 = _768.tune2.w * (1.0 + (s.dist * 0.00999999977648258209228515625));
    float3 origin = s.pos + (s.nrm * bias0);
    float sun = 0.0;
    if ((_768.sunColour.w > 0.0) && (dot(s.nrm, _768.sunDir.xyz) > 0.0))
    {
        float3 param_5 = _768.sunDir.xyz;
        float3 param_6;
        float3 param_7;
        basis(param_5, param_6, param_7);
        float3 t = param_6;
        float3 b = param_7;
        uint2 param_8 = id;
        uint param_9 = 1u;
        float2 r = rand2(param_8, param_9, _768);
        float cosA = mix(1.0, _768.sunDir.w, r.x);
        float sinA = sqrt(fast::max(0.0, 1.0 - (cosA * cosA)));
        float phi = 6.283185482025146484375 * r.y;
        float3 dir = fast::normalize((_768.sunDir.xyz * cosA) + (((t * cos(phi)) + (b * sin(phi))) * sinA));
        float3 param_10 = origin;
        float3 param_11 = dir;
        float param_12 = _768.camera.w * 1.5;
        sun = occluded(param_10, param_11, param_12, g_nodes_1, g_tris_1, g_tlas, g_insts_1) ? 0.0 : 1.0;
    }
    float sky = 1.0;
    if (s.dist < (_768.ambient.w * 12.0))
    {
        uint2 param_13 = id;
        uint param_14 = 2u;
        float3 param_15 = s.nrm;
        float2 param_16 = rand2(param_13, param_14, _768);
        float3 param_17 = origin;
        float3 param_18 = cosineDir(param_15, param_16);
        float param_19 = _768.ambient.w;
        sky = occluded(param_17, param_18, param_19, g_nodes_1, g_tris_1, g_tlas, g_insts_1) ? 0.0 : 1.0;
    }
    float3 local = float3(0.0);
    if (_768.lightInfo.x > 0u)
    {
        float3 param_20 = s.pos;
        float3 param_21 = s.nrm;
        float3 param_22 = origin;
        uint param_23 = ((_768.lightInfo.w & 256u) != 0u) ? 0u : _768.lightInfo.y;
        uint2 param_24 = id;
        local = lamps(param_20, param_21, param_22, param_23, param_24, g_nodes_1, g_tris_1, g_tlas, g_insts_1, _768, g_lights_1);
    }
    float3 param_25 = s.nrm;
    float2 _1889 = octEncode(param_25);
    float2 oct = _1889;
    float4 storeTemp_3 = float4(sun, sky, s.dist, 1.0);
    g_traced.write(storeTemp_3, uint2(id));
    float4 storeTemp_4 = float4(local, oct.x);
    g_tracedLocal.write(storeTemp_4, uint2(id));
    float4 storeTemp_5 = float4(-1.0, 0.0, 0.0, oct.y);
    g_tracedBounce.write(storeTemp_5, uint2(id));
}

static inline __attribute__((always_inline))
void _main(thread const uint3& id, thread const uint& lane, device g_nodes& g_nodes_1, device g_tris& g_tris_1, device g_nodes& g_tlas, device g_insts& g_insts_1, texture2d<float> g_depth, constant RtFrame& _768, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal, device g_lights& g_lights_1, texture2d<float, access::write> g_traced, texture2d<float, access::write> g_tracedLocal, texture2d<float, access::write> g_tracedBounce, texture2d<float> g_baked, threadgroup spvUnsafeArray<uint, 2>& gs_exposure, device g_exposure& g_exposure_1)
{
    if (lane == 0u)
    {
        gs_exposure[0] = 0u;
        gs_exposure[1] = 0u;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float expB = 0.0;
    float expL = 0.0;
    if ((id.x < _768.sizes.z) && (id.y < _768.sizes.w))
    {
        uint2 param = id.xy;
        float param_1 = expB;
        float param_2 = expL;
        traceAt(param, param_1, param_2, g_nodes_1, g_tris_1, g_tlas, g_insts_1, g_depth, _768, g_albedo, g_gbDepth, g_normal, g_lights_1, g_traced, g_tracedLocal, g_tracedBounce, g_baked);
        expB = param_1;
        expL = param_2;
    }
    uint _1958 = atomic_fetch_add_explicit((threadgroup atomic_uint*)&gs_exposure[0], uint((expB * 4.0) + 0.5), memory_order_relaxed);
    uint _1964 = atomic_fetch_add_explicit((threadgroup atomic_uint*)&gs_exposure[1], uint((expL * 4.0) + 0.5), memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lane == 0u)
    {
        uint _1977 = atomic_fetch_add_explicit((device atomic_uint*)&g_exposure_1._data[0], gs_exposure[0], memory_order_relaxed);
        uint _1981 = atomic_fetch_add_explicit((device atomic_uint*)&g_exposure_1._data[1], gs_exposure[1], memory_order_relaxed);
    }
}

kernel void vcs_main(constant RtFrame& _768 [[buffer(0)]], device g_nodes& g_nodes_1 [[buffer(8)]], device g_tris& g_tris_1 [[buffer(9)]], device g_insts& g_insts_1 [[buffer(10)]], device g_nodes& g_tlas [[buffer(11)]], device g_lights& g_lights_1 [[buffer(12)]], device g_exposure& g_exposure_1 [[buffer(20)]], texture2d<float> g_depth [[texture(0)]], texture2d<float> g_albedo [[texture(1)]], texture2d<float> g_baked [[texture(2)]], texture2d<float> g_normal [[texture(3)]], texture2d<float> g_gbDepth [[texture(4)]], texture2d<float, access::write> g_traced [[texture(16)]], texture2d<float, access::write> g_tracedLocal [[texture(17)]], texture2d<float, access::write> g_tracedBounce [[texture(18)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]], uint gl_LocalInvocationIndex [[thread_index_in_threadgroup]])
{
    threadgroup spvUnsafeArray<uint, 2> gs_exposure;
    uint3 id = gl_GlobalInvocationID;
    uint lane = gl_LocalInvocationIndex;
    uint3 param = id;
    uint param_1 = lane;
    _main(param, param_1, g_nodes_1, g_tris_1, g_tlas, g_insts_1, g_depth, _768, g_albedo, g_gbDepth, g_normal, g_lights_1, g_traced, g_tracedLocal, g_tracedBounce, g_baked, gs_exposure, g_exposure_1);
}

