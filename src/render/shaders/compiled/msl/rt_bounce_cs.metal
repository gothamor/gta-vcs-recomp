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

struct Hit
{
    float t;
    uint tri;
    uint inst;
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
int2 tracedPixel(thread const uint2& t, constant RtFrame& _1225)
{
    uint s = _1225.params.y;
    if (s <= 1u)
    {
        return int2(t);
    }
    uint k = (_1225.params.x + (t.x + (t.y * 3u))) % (s * s);
    return int2((t * uint2(s)) + uint2(k % s, k / s));
}

static inline __attribute__((always_inline))
float sceneDepth(thread const int2& p, texture2d<float> g_depth)
{
    return g_depth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x;
}

static inline __attribute__((always_inline))
float3 worldAt(thread const float2& px, thread const float& depth, constant RtFrame& _1225)
{
    float4 h = (((_1225.pixelToWorld[0] * px.x) + (_1225.pixelToWorld[1] * px.y)) + (_1225.pixelToWorld[2] * depth)) + _1225.pixelToWorld[3];
    return h.xyz / float3(h.w);
}

static inline __attribute__((always_inline))
bool gbufferHolds(thread const int2& p, thread const float& depth, constant RtFrame& _1225, texture2d<float> g_albedo, texture2d<float> g_gbDepth)
{
    return (g_albedo.read(uint2(int3(p, 0).xy), int3(p, 0).z).w > 0.25) && (abs(g_gbDepth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x - depth) <= _1225.tune.w);
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& e)
{
    float3 n = float3(e, (1.0 - abs(e.x)) - abs(e.y));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _1280 = n;
        float2 _1286 = (float2(1.0) - abs(_1280.yx)) * s;
        n.x = _1286.x;
        n.y = _1286.y;
    }
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 depthNormal(thread const int2& p, thread const float3& w, texture2d<float> g_depth, constant RtFrame& _1225)
{
    int2 size = int2(_1225.sizes.xy);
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
    float3 wx = (abs(dpx - d0) < abs(dnx - d0)) ? (worldAt(param_5, param_6, _1225) - w) : (w - worldAt(param_7, param_8, _1225));
    float2 param_9 = float2(py) + float2(0.5);
    float param_10 = dpy;
    float2 param_11 = float2(ny) + float2(0.5);
    float param_12 = dny;
    float3 wy = (abs(dpy - d0) < abs(dny - d0)) ? (worldAt(param_9, param_10, _1225) - w) : (w - worldAt(param_11, param_12, _1225));
    float3 n = cross(wy, wx);
    float l = length(n);
    n = (l > 9.9999999600419720025001879548654e-13) ? (n / float3(l)) : float3(0.0, 0.0, 1.0);
    if (dot(n, w - _1225.camera.xyz) > 0.0)
    {
        n = -n;
    }
    return n;
}

static inline __attribute__((always_inline))
Surface surfaceAt(thread const int2& p, texture2d<float> g_depth, constant RtFrame& _1225, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal)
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
    s.pos = worldAt(param_1, param_2, _1225);
    s.dist = distance(s.pos, _1225.camera.xyz);
    float3 _finitetmp = s.pos;
    bool3 _1583 = not(isnan(_finitetmp));
    bool3 _1586 = not(isinf(_finitetmp));
    s.valid = short((s.dist < _1225.camera.w) && all(bool3(_1583.x && _1586.x, _1583.y && _1586.y, _1583.z && _1586.z)));
    int2 param_3 = p;
    float param_4 = d;
    float2 param_5 = float2(g_normal.read(uint2(int3(p, 0).xy), int3(p, 0).z).xy);
    int2 param_6 = p;
    float3 param_7 = s.pos;
    s.nrm = gbufferHolds(param_3, param_4, _1225, g_albedo, g_gbDepth) ? octDecode(param_5) : depthNormal(param_6, param_7, g_depth, _1225);
    return s;
}

static inline __attribute__((always_inline))
uint pcg(thread const uint& v)
{
    uint state = (v * 747796405u) + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

static inline __attribute__((always_inline))
float2 rand2(thread const uint2& p, thread const uint& salt, constant RtFrame& _1225)
{
    uint param = (_1225.params.x * 8u) + salt;
    uint param_1 = p.y + pcg(param);
    uint param_2 = p.x + pcg(param_1);
    uint h = pcg(param_2);
    return float2(float(h & 65535u), float(h >> uint(16))) / float2(65536.0);
}

static inline __attribute__((always_inline))
void basis(thread const float3& n, thread float3& t, thread float3& b)
{
    float3 up = (abs(n.z) < 0.999000012874603271484375) ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    t = fast::normalize(cross(up, n));
    b = cross(n, t);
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
float3 safeInv(thread const float3& d)
{
    return float3(1.0) / float3((abs(d.x) < 9.9999999600419720025001879548654e-13) ? ((d.x < 0.0) ? (-9.9999999600419720025001879548654e-13) : 9.9999999600419720025001879548654e-13) : d.x, (abs(d.y) < 9.9999999600419720025001879548654e-13) ? ((d.y < 0.0) ? (-9.9999999600419720025001879548654e-13) : 9.9999999600419720025001879548654e-13) : d.y, (abs(d.z) < 9.9999999600419720025001879548654e-13) ? ((d.z < 0.0) ? (-9.9999999600419720025001879548654e-13) : 9.9999999600419720025001879548654e-13) : d.z);
}

static inline __attribute__((always_inline))
float slabT(thread const float3& bmin, thread const float3& bmax, thread const float3& o, thread const float3& inv, thread const float& tmax)
{
    float3 a = (bmin - o) * inv;
    float3 b = (bmax - o) * inv;
    float3 lo = fast::min(a, b);
    float3 hi = fast::max(a, b);
    float t0 = fast::max(fast::max(lo.x, lo.y), fast::max(lo.z, 0.0));
    float t1 = fast::min(fast::min(hi.x, hi.y), fast::min(hi.z, tmax));
    return (t0 <= t1) ? t0 : 1000000015047466219876688855040.0;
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
void blasClosest(thread const uint& root, thread const float3& o, thread const float3& d, thread float& tBest, thread uint& triBest, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1)
{
    float3 param = d;
    float3 inv = safeInv(param);
    uint sp = 0u;
    uint node = root;
    spvUnsafeArray<uint, 32> stack;
    for (uint guard = 0u; guard < 4096u; guard++)
    {
        BvhNode _832;
        _832.bmin = float3(g_nodes_1._data[node].bmin);
        _832.a = g_nodes_1._data[node].a;
        _832.bmax = float3(g_nodes_1._data[node].bmax);
        _832.b = g_nodes_1._data[node].b;
        BvhNode n = _832;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _856 = n.a + i;
                BvhTri _860;
                _860.v0 = g_tris_1._data[_856].v0;
                _860.e1 = g_tris_1._data[_856].e1;
                _860.e2 = g_tris_1._data[_856].e2;
                BvhTri param_1 = _860;
                float3 param_2 = o;
                float3 param_3 = d;
                float t = triT(param_1, param_2, param_3);
                if ((t > 9.9999997473787516355514526367188e-06) && (t < tBest))
                {
                    tBest = t;
                    triBest = n.a + i;
                }
            }
        }
        else
        {
            BvhNode _887;
            _887.bmin = float3(g_nodes_1._data[n.a].bmin);
            _887.a = g_nodes_1._data[n.a].a;
            _887.bmax = float3(g_nodes_1._data[n.a].bmax);
            _887.b = g_nodes_1._data[n.a].b;
            BvhNode l = _887;
            BvhNode _893;
            _893.bmin = float3(g_nodes_1._data[n.b].bmin);
            _893.a = g_nodes_1._data[n.b].a;
            _893.bmax = float3(g_nodes_1._data[n.b].bmax);
            _893.b = g_nodes_1._data[n.b].b;
            BvhNode r = _893;
            float3 param_4 = l.bmin;
            float3 param_5 = l.bmax;
            float3 param_6 = o;
            float3 param_7 = inv;
            float param_8 = tBest;
            float tl = slabT(param_4, param_5, param_6, param_7, param_8);
            float3 param_9 = r.bmin;
            float3 param_10 = r.bmax;
            float3 param_11 = o;
            float3 param_12 = inv;
            float param_13 = tBest;
            float tr = slabT(param_9, param_10, param_11, param_12, param_13);
            if ((tl < 1000000015047466219876688855040.0) && (tr < 1000000015047466219876688855040.0))
            {
                bool leftFirst = tl <= tr;
                if (sp < 32u)
                {
                    uint _938 = sp;
                    sp = _938 + uint(1);
                    stack[_938] = leftFirst ? n.b : n.a;
                }
                node = leftFirst ? n.a : n.b;
                continue;
            }
            if ((tl < 1000000015047466219876688855040.0) || (tr < 1000000015047466219876688855040.0))
            {
                node = (tl < 1000000015047466219876688855040.0) ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0u)
        {
            return;
        }
        uint _974 = sp;
        uint _975 = _974 - uint(1);
        sp = _975;
        node = stack[_975];
    }
}

static inline __attribute__((always_inline))
Hit closest(thread const float3& o, thread const float3& d, thread const float& tmax, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1)
{
    Hit h;
    h.t = tmax;
    h.tri = 4294967295u;
    h.inst = 4294967295u;
    float3 param = d;
    float3 inv = safeInv(param);
    float3 param_1 = float3(g_tlas._data[0].bmin);
    float3 param_2 = float3(g_tlas._data[0].bmax);
    float3 param_3 = o;
    float3 param_4 = inv;
    float param_5 = tmax;
    if (slabT(param_1, param_2, param_3, param_4, param_5) >= 1000000015047466219876688855040.0)
    {
        return h;
    }
    uint sp = 0u;
    uint node = 0u;
    spvUnsafeArray<uint, 24> stack;
    for (uint guard = 0u; guard < 8192u; guard++)
    {
        BvhNode _1023;
        _1023.bmin = float3(g_tlas._data[node].bmin);
        _1023.a = g_tlas._data[node].a;
        _1023.bmax = float3(g_tlas._data[node].bmax);
        _1023.b = g_tlas._data[node].b;
        BvhNode n = _1023;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _1047 = n.a + i;
                Instance _1050;
                _1050.toObject[0] = g_insts_1._data[_1047].toObject[0];
                _1050.toObject[1] = g_insts_1._data[_1047].toObject[1];
                _1050.toObject[2] = g_insts_1._data[_1047].toObject[2];
                _1050.root = g_insts_1._data[_1047].root;
                _1050.pad0 = g_insts_1._data[_1047].pad0;
                _1050.pad1 = g_insts_1._data[_1047].pad1;
                _1050.pad2 = g_insts_1._data[_1047].pad2;
                Instance ins = _1050;
                uint before = h.tri;
                Instance param_6 = ins;
                float3 param_7 = o;
                Instance param_8 = ins;
                float3 param_9 = d;
                uint param_10 = ins.root;
                float3 param_11 = objectPoint(param_6, param_7);
                float3 param_12 = objectDir(param_8, param_9);
                float param_13 = h.t;
                uint param_14 = h.tri;
                blasClosest(param_10, param_11, param_12, param_13, param_14, g_nodes_1, g_tris_1);
                h.t = param_13;
                h.tri = param_14;
                if (h.tri != before)
                {
                    h.inst = n.a + i;
                }
            }
        }
        else
        {
            BvhNode _1099;
            _1099.bmin = float3(g_tlas._data[n.a].bmin);
            _1099.a = g_tlas._data[n.a].a;
            _1099.bmax = float3(g_tlas._data[n.a].bmax);
            _1099.b = g_tlas._data[n.a].b;
            BvhNode l = _1099;
            BvhNode _1105;
            _1105.bmin = float3(g_tlas._data[n.b].bmin);
            _1105.a = g_tlas._data[n.b].a;
            _1105.bmax = float3(g_tlas._data[n.b].bmax);
            _1105.b = g_tlas._data[n.b].b;
            BvhNode r = _1105;
            float3 param_15 = l.bmin;
            float3 param_16 = l.bmax;
            float3 param_17 = o;
            float3 param_18 = inv;
            float param_19 = h.t;
            float tl = slabT(param_15, param_16, param_17, param_18, param_19);
            float3 param_20 = r.bmin;
            float3 param_21 = r.bmax;
            float3 param_22 = o;
            float3 param_23 = inv;
            float param_24 = h.t;
            float tr = slabT(param_20, param_21, param_22, param_23, param_24);
            if ((tl < 1000000015047466219876688855040.0) && (tr < 1000000015047466219876688855040.0))
            {
                bool leftFirst = tl <= tr;
                if (sp < 24u)
                {
                    uint _1152 = sp;
                    sp = _1152 + uint(1);
                    stack[_1152] = leftFirst ? n.b : n.a;
                }
                node = leftFirst ? n.a : n.b;
                continue;
            }
            if ((tl < 1000000015047466219876688855040.0) || (tr < 1000000015047466219876688855040.0))
            {
                node = (tl < 1000000015047466219876688855040.0) ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0u)
        {
            break;
        }
        uint _1188 = sp;
        uint _1189 = _1188 - uint(1);
        sp = _1189;
        node = stack[_1189];
    }
    return h;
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
bool hitTri(thread const BvhTri& t, thread const float3& o, thread const float3& d, thread const float& tmax)
{
    BvhTri param = t;
    float3 param_1 = o;
    float3 param_2 = d;
    float h = triT(param, param_1, param_2);
    return (h > 9.9999997473787516355514526367188e-06) && (h < tmax);
}

static inline __attribute__((always_inline))
bool blasOccluded(thread const uint& root, thread const float3& o, thread const float3& d, thread const float& tmax, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1)
{
    float3 param = d;
    float3 inv = safeInv(param);
    uint sp = 0u;
    uint node = root;
    spvUnsafeArray<uint, 32> stack;
    for (uint guard = 0u; guard < 4096u; guard++)
    {
        BvhNode _446;
        _446.bmin = float3(g_nodes_1._data[node].bmin);
        _446.a = g_nodes_1._data[node].a;
        _446.bmax = float3(g_nodes_1._data[node].bmax);
        _446.b = g_nodes_1._data[node].b;
        BvhNode n = _446;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _477 = n.a + i;
                BvhTri _482;
                _482.v0 = g_tris_1._data[_477].v0;
                _482.e1 = g_tris_1._data[_477].e1;
                _482.e2 = g_tris_1._data[_477].e2;
                BvhTri param_1 = _482;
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
            BvhNode _502;
            _502.bmin = float3(g_nodes_1._data[n.a].bmin);
            _502.a = g_nodes_1._data[n.a].a;
            _502.bmax = float3(g_nodes_1._data[n.a].bmax);
            _502.b = g_nodes_1._data[n.a].b;
            BvhNode l = _502;
            BvhNode _508;
            _508.bmin = float3(g_nodes_1._data[n.b].bmin);
            _508.a = g_nodes_1._data[n.b].a;
            _508.bmax = float3(g_nodes_1._data[n.b].bmax);
            _508.b = g_nodes_1._data[n.b].b;
            BvhNode r = _508;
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
                    uint _551 = sp;
                    sp = _551 + uint(1);
                    stack[_551] = n.b;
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
        uint _577 = sp;
        uint _578 = _577 - uint(1);
        sp = _578;
        node = stack[_578];
    }
    return false;
}

static inline __attribute__((always_inline))
bool occluded(thread const float3& o, thread const float3& d, thread const float& tmax, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1)
{
    float3 param = d;
    float3 inv = safeInv(param);
    BvhNode _635;
    _635.bmin = float3(g_tlas._data[0].bmin);
    _635.a = g_tlas._data[0].a;
    _635.bmax = float3(g_tlas._data[0].bmax);
    _635.b = g_tlas._data[0].b;
    BvhNode root = _635;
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
        BvhNode _668;
        _668.bmin = float3(g_tlas._data[node].bmin);
        _668.a = g_tlas._data[node].a;
        _668.bmax = float3(g_tlas._data[node].bmax);
        _668.b = g_tlas._data[node].b;
        BvhNode n = _668;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _698 = n.a + i;
                Instance _702;
                _702.toObject[0] = g_insts_1._data[_698].toObject[0];
                _702.toObject[1] = g_insts_1._data[_698].toObject[1];
                _702.toObject[2] = g_insts_1._data[_698].toObject[2];
                _702.root = g_insts_1._data[_698].root;
                _702.pad0 = g_insts_1._data[_698].pad0;
                _702.pad1 = g_insts_1._data[_698].pad1;
                _702.pad2 = g_insts_1._data[_698].pad2;
                Instance ins = _702;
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
            BvhNode _732;
            _732.bmin = float3(g_tlas._data[n.a].bmin);
            _732.a = g_tlas._data[n.a].a;
            _732.bmax = float3(g_tlas._data[n.a].bmax);
            _732.b = g_tlas._data[n.a].b;
            BvhNode l = _732;
            BvhNode _738;
            _738.bmin = float3(g_tlas._data[n.b].bmin);
            _738.a = g_tlas._data[n.b].a;
            _738.bmax = float3(g_tlas._data[n.b].bmax);
            _738.b = g_tlas._data[n.b].b;
            BvhNode r = _738;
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
                    uint _780 = sp;
                    sp = _780 + uint(1);
                    stack[_780] = n.b;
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
        uint _805 = sp;
        uint _806 = _805 - uint(1);
        sp = _806;
        node = stack[_806];
    }
    return false;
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
float3 lamps(thread const float3& p, thread const float3& n, thread const float3& origin, thread const uint& shadows, thread const uint2& seed, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1, constant RtFrame& _1225, const device g_lights& g_lights_1)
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
    for (uint i = 0u; i < _1225.lightInfo.x; i++)
    {
        Light _1871;
        _1871.posRadius = g_lights_1._data[i].posRadius;
        _1871.colour = g_lights_1._data[i].colour;
        _1871.dir = g_lights_1._data[i].dir;
        Light L = _1871;
        Light param = L;
        float3 param_1 = p;
        float3 param_2 = n;
        float3 _1881 = lampAt(param, param_1, param_2, param_3);
        float3 toLight = param_3;
        float3 c = _1881;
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
        float2 r = rand2(param_4, param_5, _1225);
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
float3 bounceFrom(thread const Hit& h, thread const float3& o, thread const float3& d, thread const uint2& seed, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1, constant RtFrame& _1225, const device g_lights& g_lights_1)
{
    BvhTri _2084;
    _2084.v0 = g_tris_1._data[h.tri].v0;
    _2084.e1 = g_tris_1._data[h.tri].e1;
    _2084.e2 = g_tris_1._data[h.tri].e2;
    BvhTri tri = _2084;
    Instance _2090;
    _2090.toObject[0] = g_insts_1._data[h.inst].toObject[0];
    _2090.toObject[1] = g_insts_1._data[h.inst].toObject[1];
    _2090.toObject[2] = g_insts_1._data[h.inst].toObject[2];
    _2090.root = g_insts_1._data[h.inst].root;
    _2090.pad0 = g_insts_1._data[h.inst].pad0;
    _2090.pad1 = g_insts_1._data[h.inst].pad1;
    _2090.pad2 = g_insts_1._data[h.inst].pad2;
    Instance ins = _2090;
    float3 no = cross(tri.e1.xyz, tri.e2.xyz);
    float3 n = fast::normalize(((ins.toObject[0].xyz * no.x) + (ins.toObject[1].xyz * no.y)) + (ins.toObject[2].xyz * no.z));
    if (dot(n, d) > 0.0)
    {
        n = -n;
    }
    float3 p = o + (d * h.t);
    uint bits = as_type<uint>(tri.v0.w);
    float3 rho = float3(0.300000011920928955078125);
    if (bits != 0u)
    {
        float3 c = float3(float(bits & 255u), float((bits >> uint(8)) & 255u), float((bits >> uint(16)) & 255u));
        rho = fast::clamp(c / float3(fast::max(dot(c, float3(0.2989999949932098388671875, 0.58700001239776611328125, 0.114000000059604644775390625)), 8.0)), float3(0.0), float3(1.0)) * 0.300000011920928955078125;
    }
    float3 E = _1225.ambient.xyz * 0.3499999940395355224609375;
    float nl = dot(n, _1225.sunDir.xyz);
    if ((_1225.sunColour.w > 0.0) && (nl > 0.0))
    {
        float3 origin = p + (n * _1225.tune2.w);
        float3 param = origin;
        float3 param_1 = _1225.sunDir.xyz;
        float param_2 = fast::min(_1225.camera.w, 60.0);
        if (((_1225.lightInfo.w & 512u) != 0u) || (!occluded(param, param_1, param_2, g_nodes_1, g_tris_1, g_tlas, g_insts_1)))
        {
            E += ((_1225.sunColour.xyz * 0.5) * nl);
        }
    }
    if ((_1225.lightInfo.w & 1024u) == 0u)
    {
        float3 param_3 = p;
        float3 param_4 = n;
        float3 param_5 = p + (n * _1225.tune2.w);
        uint param_6 = 0u;
        uint2 param_7 = seed;
        E += lamps(param_3, param_4, param_5, param_6, param_7, g_nodes_1, g_tris_1, g_tlas, g_insts_1, _1225, g_lights_1);
    }
    return rho * E;
}

static inline __attribute__((always_inline))
float2 octEncode(thread float3& n)
{
    n /= float3((abs(n.x) + abs(n.y)) + abs(n.z));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _1324 = n;
        float2 _1330 = (float2(1.0) - abs(_1324.yx)) * s;
        n.x = _1330.x;
        n.y = _1330.y;
    }
    return n.xy;
}

static inline __attribute__((always_inline))
void _main(thread const uint3& id, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1, texture2d<float> g_depth, constant RtFrame& _1225, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal, const device g_lights& g_lights_1, texture2d<float, access::write> g_tracedBounce)
{
    uint block = max((_1225.lightInfo.w & 255u), 1u);
    uint k = _1225.params.x % (block * block);
    uint2 t = (id.xy * uint2(block)) + uint2(k % block, k / block);
    if ((t.x >= _1225.sizes.z) || (t.y >= _1225.sizes.w))
    {
        return;
    }
    uint2 param = t;
    int2 p = min(tracedPixel(param, _1225), (int2(_1225.sizes.xy) - int2(1)));
    int2 param_1 = p;
    Surface s = surfaceAt(param_1, g_depth, _1225, g_albedo, g_gbDepth, g_normal);
    if ((!bool(s.valid)) || (s.dist >= (_1225.ambient.w * 12.0)))
    {
        return;
    }
    float3 origin = s.pos + (s.nrm * (_1225.tune2.w * (1.0 + (s.dist * 0.00999999977648258209228515625))));
    uint2 param_2 = t;
    uint param_3 = 3u;
    float3 param_4 = s.nrm;
    float2 param_5 = rand2(param_2, param_3, _1225);
    float3 dir = cosineDir(param_4, param_5);
    float3 param_6 = origin;
    float3 param_7 = dir;
    float param_8 = _1225.tune3.x;
    Hit h = closest(param_6, param_7, param_8, g_nodes_1, g_tris_1, g_tlas, g_insts_1);
    Hit param_9 = h;
    float3 param_10 = origin;
    float3 param_11 = dir;
    uint2 param_12 = t;
    float3 bounce = (h.tri != 4294967295u) ? bounceFrom(param_9, param_10, param_11, param_12, g_nodes_1, g_tris_1, g_tlas, g_insts_1, _1225, g_lights_1) : float3(0.0);
    float3 param_13 = s.nrm;
    float2 _2381 = octEncode(param_13);
    float4 storeTemp = float4(bounce, _2381.y);
    g_tracedBounce.write(storeTemp, uint2(t));
}

kernel void vcs_main(constant RtFrame& _1225 [[buffer(0)]], const device g_nodes& g_nodes_1 [[buffer(8)]], const device g_tris& g_tris_1 [[buffer(9)]], const device g_insts& g_insts_1 [[buffer(10)]], const device g_nodes& g_tlas [[buffer(11)]], const device g_lights& g_lights_1 [[buffer(12)]], texture2d<float> g_depth [[texture(0)]], texture2d<float> g_albedo [[texture(1)]], texture2d<float> g_normal [[texture(3)]], texture2d<float> g_gbDepth [[texture(4)]], texture2d<float, access::write> g_tracedBounce [[texture(18)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    threadgroup spvUnsafeArray<uint, 2> gs_exposure;
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, g_nodes_1, g_tris_1, g_tlas, g_insts_1, g_depth, _1225, g_albedo, g_gbDepth, g_normal, g_lights_1, g_tracedBounce);
}

