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

struct Surface
{
    short valid;
    float3 pos;
    float3 nrm;
    float dist;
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

struct Instance
{
    spvUnsafeArray<float4, 3> toObject;
    uint root;
    uint pad0;
    uint pad1;
    uint pad2;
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
};

static inline __attribute__((always_inline))
int2 tracedPixel(thread const uint2& t, constant RtFrame& _697)
{
    uint s = _697.params.y;
    if (s <= 1u)
    {
        return int2(t);
    }
    uint k = (_697.params.x + (t.x + (t.y * 3u))) % (s * s);
    return int2((t * uint2(s)) + uint2(k % s, k / s));
}

static inline __attribute__((always_inline))
float sceneDepth(thread const int2& p, texture2d<float> g_depth)
{
    return g_depth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x;
}

static inline __attribute__((always_inline))
float3 worldAt(thread const float2& px, thread const float& depth, constant RtFrame& _697)
{
    float4 h = (((_697.pixelToWorld[0] * px.x) + (_697.pixelToWorld[1] * px.y)) + (_697.pixelToWorld[2] * depth)) + _697.pixelToWorld[3];
    return h.xyz / float3(h.w);
}

static inline __attribute__((always_inline))
bool gbufferHolds(thread const int2& p, thread const float& depth, constant RtFrame& _697, texture2d<float> g_albedo, texture2d<float> g_gbDepth)
{
    return (g_albedo.read(uint2(int3(p, 0).xy), int3(p, 0).z).w > 0.25) && (abs(g_gbDepth.read(uint2(int3(p, 0).xy), int3(p, 0).z).x - depth) <= _697.tune.w);
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& e)
{
    float3 n = float3(e, (1.0 - abs(e.x)) - abs(e.y));
    if (n.z < 0.0)
    {
        float2 s = float2((n.x >= 0.0) ? 1.0 : (-1.0), (n.y >= 0.0) ? 1.0 : (-1.0));
        float3 _753 = n;
        float2 _759 = (float2(1.0) - abs(_753.yx)) * s;
        n.x = _759.x;
        n.y = _759.y;
    }
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 depthNormal(thread const int2& p, thread const float3& w, texture2d<float> g_depth, constant RtFrame& _697)
{
    int2 size = int2(_697.sizes.xy);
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
    float3 wx = (abs(dpx - d0) < abs(dnx - d0)) ? (worldAt(param_5, param_6, _697) - w) : (w - worldAt(param_7, param_8, _697));
    float2 param_9 = float2(py) + float2(0.5);
    float param_10 = dpy;
    float2 param_11 = float2(ny) + float2(0.5);
    float param_12 = dny;
    float3 wy = (abs(dpy - d0) < abs(dny - d0)) ? (worldAt(param_9, param_10, _697) - w) : (w - worldAt(param_11, param_12, _697));
    float3 n = cross(wy, wx);
    float l = length(n);
    n = (l > 9.9999999600419720025001879548654e-13) ? (n / float3(l)) : float3(0.0, 0.0, 1.0);
    if (dot(n, w - _697.camera.xyz) > 0.0)
    {
        n = -n;
    }
    return n;
}

static inline __attribute__((always_inline))
Surface surfaceAt(thread const int2& p, texture2d<float> g_depth, constant RtFrame& _697, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal)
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
    s.pos = worldAt(param_1, param_2, _697);
    s.dist = distance(s.pos, _697.camera.xyz);
    float3 _finitetmp = s.pos;
    bool3 _1012 = not(isnan(_finitetmp));
    bool3 _1015 = not(isinf(_finitetmp));
    s.valid = short((s.dist < _697.camera.w) && all(bool3(_1012.x && _1015.x, _1012.y && _1015.y, _1012.z && _1015.z)));
    int2 param_3 = p;
    float param_4 = d;
    float2 param_5 = float2(g_normal.read(uint2(int3(p, 0).xy), int3(p, 0).z).xy);
    int2 param_6 = p;
    float3 param_7 = s.pos;
    s.nrm = gbufferHolds(param_3, param_4, _697, g_albedo, g_gbDepth) ? octDecode(param_5) : depthNormal(param_6, param_7, g_depth, _697);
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
float2 rand2(thread const uint2& p, thread const uint& salt, constant RtFrame& _697)
{
    uint param = (_697.params.x * 2u) + salt;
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
bool hitTri(thread const BvhTri& t, thread const float3& o, thread const float3& d, thread const float& tmax)
{
    float3 p = cross(d, t.e2.xyz);
    float det = dot(t.e1.xyz, p);
    if (abs(det) < 9.9999999600419720025001879548654e-13)
    {
        return false;
    }
    float inv = 1.0 / det;
    float3 s = o - t.v0.xyz;
    float u = dot(s, p) * inv;
    if ((u < 0.0) || (u > 1.0))
    {
        return false;
    }
    float3 q = cross(s, t.e1.xyz);
    float v = dot(d, q) * inv;
    if ((v < 0.0) || ((u + v) > 1.0))
    {
        return false;
    }
    float h = dot(t.e2.xyz, q) * inv;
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
        BvhNode _312;
        _312.bmin = float3(g_nodes_1._data[node].bmin);
        _312.a = g_nodes_1._data[node].a;
        _312.bmax = float3(g_nodes_1._data[node].bmax);
        _312.b = g_nodes_1._data[node].b;
        BvhNode n = _312;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _343 = n.a + i;
                BvhTri _348;
                _348.v0 = g_tris_1._data[_343].v0;
                _348.e1 = g_tris_1._data[_343].e1;
                _348.e2 = g_tris_1._data[_343].e2;
                BvhTri param_1 = _348;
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
            BvhNode _368;
            _368.bmin = float3(g_nodes_1._data[n.a].bmin);
            _368.a = g_nodes_1._data[n.a].a;
            _368.bmax = float3(g_nodes_1._data[n.a].bmax);
            _368.b = g_nodes_1._data[n.a].b;
            BvhNode l = _368;
            BvhNode _374;
            _374.bmin = float3(g_nodes_1._data[n.b].bmin);
            _374.a = g_nodes_1._data[n.b].a;
            _374.bmax = float3(g_nodes_1._data[n.b].bmax);
            _374.b = g_nodes_1._data[n.b].b;
            BvhNode r = _374;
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
                    uint _417 = sp;
                    sp = _417 + uint(1);
                    stack[_417] = n.b;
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
        uint _442 = sp;
        uint _443 = _442 - uint(1);
        sp = _443;
        node = stack[_443];
    }
    return false;
}

static inline __attribute__((always_inline))
bool occluded(thread const float3& o, thread const float3& d, thread const float& tmax, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1)
{
    float3 param = d;
    float3 inv = safeInv(param);
    BvhNode _458;
    _458.bmin = float3(g_tlas._data[0].bmin);
    _458.a = g_tlas._data[0].a;
    _458.bmax = float3(g_tlas._data[0].bmax);
    _458.b = g_tlas._data[0].b;
    BvhNode root = _458;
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
    spvUnsafeArray<uint, 32> stack;
    for (uint guard = 0u; guard < 8192u; guard++)
    {
        BvhNode _491;
        _491.bmin = float3(g_tlas._data[node].bmin);
        _491.a = g_tlas._data[node].a;
        _491.bmax = float3(g_tlas._data[node].bmax);
        _491.b = g_tlas._data[node].b;
        BvhNode n = _491;
        if ((n.b & 2147483648u) != 0u)
        {
            uint count = n.b & 2147483647u;
            for (uint i = 0u; i < count; i++)
            {
                uint _525 = n.a + i;
                Instance _529;
                _529.toObject[0] = g_insts_1._data[_525].toObject[0];
                _529.toObject[1] = g_insts_1._data[_525].toObject[1];
                _529.toObject[2] = g_insts_1._data[_525].toObject[2];
                _529.root = g_insts_1._data[_525].root;
                _529.pad0 = g_insts_1._data[_525].pad0;
                _529.pad1 = g_insts_1._data[_525].pad1;
                _529.pad2 = g_insts_1._data[_525].pad2;
                Instance ins = _529;
                float4 o1 = float4(o, 1.0);
                float4 d0 = float4(d, 0.0);
                float3 oo = float3(dot(ins.toObject[0], o1), dot(ins.toObject[1], o1), dot(ins.toObject[2], o1));
                float3 dd = float3(dot(ins.toObject[0], d0), dot(ins.toObject[1], d0), dot(ins.toObject[2], d0));
                uint param_6 = ins.root;
                float3 param_7 = oo;
                float3 param_8 = dd;
                float param_9 = tmax;
                if (blasOccluded(param_6, param_7, param_8, param_9, g_nodes_1, g_tris_1))
                {
                    return true;
                }
            }
        }
        else
        {
            BvhNode _591;
            _591.bmin = float3(g_tlas._data[n.a].bmin);
            _591.a = g_tlas._data[n.a].a;
            _591.bmax = float3(g_tlas._data[n.a].bmax);
            _591.b = g_tlas._data[n.a].b;
            BvhNode l = _591;
            BvhNode _597;
            _597.bmin = float3(g_tlas._data[n.b].bmin);
            _597.a = g_tlas._data[n.b].a;
            _597.bmax = float3(g_tlas._data[n.b].bmax);
            _597.b = g_tlas._data[n.b].b;
            BvhNode r = _597;
            float3 param_10 = l.bmin;
            float3 param_11 = l.bmax;
            float3 param_12 = o;
            float3 param_13 = inv;
            float param_14 = tmax;
            bool hl = slab(param_10, param_11, param_12, param_13, param_14);
            float3 param_15 = r.bmin;
            float3 param_16 = r.bmax;
            float3 param_17 = o;
            float3 param_18 = inv;
            float param_19 = tmax;
            bool hr = slab(param_15, param_16, param_17, param_18, param_19);
            if (hl && hr)
            {
                if (sp < 32u)
                {
                    uint _636 = sp;
                    sp = _636 + uint(1);
                    stack[_636] = n.b;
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
        uint _661 = sp;
        uint _662 = _661 - uint(1);
        sp = _662;
        node = stack[_662];
    }
    return false;
}

static inline __attribute__((always_inline))
void _main(thread const uint3& id, const device g_nodes& g_nodes_1, const device g_tris& g_tris_1, const device g_nodes& g_tlas, const device g_insts& g_insts_1, texture2d<float> g_depth, constant RtFrame& _697, texture2d<float> g_albedo, texture2d<float> g_gbDepth, texture2d<float> g_normal, texture2d<float, access::write> g_traced)
{
    if ((id.x >= _697.sizes.z) || (id.y >= _697.sizes.w))
    {
        return;
    }
    uint2 param = id.xy;
    int2 p = min(tracedPixel(param, _697), (int2(_697.sizes.xy) - int2(1)));
    int2 param_1 = p;
    Surface s = surfaceAt(param_1, g_depth, _697, g_albedo, g_gbDepth, g_normal);
    if (!bool(s.valid))
    {
        float4 storeTemp = float4(1.0, 1.0, 0.0, 0.0);
        g_traced.write(storeTemp, uint2(id.xy));
        return;
    }
    float bias0 = _697.tune2.w * (1.0 + (s.dist * 0.00999999977648258209228515625));
    float3 origin = s.pos + (s.nrm * bias0);
    float sun = 0.0;
    if ((_697.sunColour.w > 0.0) && (dot(s.nrm, _697.sunDir.xyz) > 0.0))
    {
        float3 param_2 = _697.sunDir.xyz;
        float3 param_3;
        float3 param_4;
        basis(param_2, param_3, param_4);
        float3 t = param_3;
        float3 b = param_4;
        uint2 param_5 = id.xy;
        uint param_6 = 1u;
        float2 r = rand2(param_5, param_6, _697);
        float cosA = mix(1.0, _697.sunDir.w, r.x);
        float sinA = sqrt(fast::max(0.0, 1.0 - (cosA * cosA)));
        float phi = 6.283185482025146484375 * r.y;
        float3 dir = fast::normalize((_697.sunDir.xyz * cosA) + (((t * cos(phi)) + (b * sin(phi))) * sinA));
        float3 param_7 = origin;
        float3 param_8 = dir;
        float param_9 = _697.camera.w * 1.5;
        sun = occluded(param_7, param_8, param_9, g_nodes_1, g_tris_1, g_tlas, g_insts_1) ? 0.0 : 1.0;
    }
    float sky = 1.0;
    if (s.dist < (_697.ambient.w * 12.0))
    {
        float3 param_10 = s.nrm;
        float3 param_11;
        float3 param_12;
        basis(param_10, param_11, param_12);
        float3 t_1 = param_11;
        float3 b_1 = param_12;
        uint2 param_13 = id.xy;
        uint param_14 = 2u;
        float2 r_1 = rand2(param_13, param_14, _697);
        float sr = sqrt(r_1.x);
        float phi_1 = 6.283185482025146484375 * r_1.y;
        float3 dir_1 = fast::normalize(((t_1 * (sr * cos(phi_1))) + (b_1 * (sr * sin(phi_1)))) + (s.nrm * sqrt(fast::max(0.0, 1.0 - r_1.x))));
        float3 param_15 = origin;
        float3 param_16 = dir_1;
        float param_17 = _697.ambient.w;
        sky = occluded(param_15, param_16, param_17, g_nodes_1, g_tris_1, g_tlas, g_insts_1) ? 0.0 : 1.0;
    }
    float4 storeTemp_1 = float4(sun, sky, s.dist, 1.0);
    g_traced.write(storeTemp_1, uint2(id.xy));
}

kernel void vcs_main(constant RtFrame& _697 [[buffer(0)]], const device g_nodes& g_nodes_1 [[buffer(8)]], const device g_tris& g_tris_1 [[buffer(9)]], const device g_insts& g_insts_1 [[buffer(10)]], const device g_nodes& g_tlas [[buffer(11)]], texture2d<float> g_depth [[texture(0)]], texture2d<float> g_albedo [[texture(1)]], texture2d<float> g_normal [[texture(3)]], texture2d<float> g_gbDepth [[texture(4)]], texture2d<float, access::write> g_traced [[texture(16)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    uint3 id = gl_GlobalInvocationID;
    uint3 param = id;
    _main(param, g_nodes_1, g_tris_1, g_tlas, g_insts_1, g_depth, _697, g_albedo, g_gbDepth, g_normal, g_traced);
}

