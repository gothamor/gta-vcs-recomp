// The ray-traced lighting (render/rt/rt_lighting.h, docs/RAY_TRACED_LIGHTING.md): software ray tracing in compute
// shaders against a two-level BVH (render/rt/rt_bvh.h: BLAS per mesh in one pool, a TLAS over the frame's instances),
// a temporal + spatial filter, and the composite into the scene target.
//
// Entry points (shaders.txt): cs_trace (sun, sky / bounce and the lamps' rays, one sample per traced pixel),
// cs_temporal (reprojected history), cs_filter (an a-trous step), vs_fullscreen + ps_composite (COMPOSITE: 0 multiply,
// 1 add, 2 subtract, 3 debug view). DEPTH_MS=1: the scene's depth is multisampled (sample 0 is read).
//
// Three signals go from the rays to the composite, each at the traced resolution:
//   base  (RGBA16F): x sun visibility, y sky visibility, z distance to the camera (0: no surface), w history samples
//   local (RGBA16F): rgb the lamps' / headlights' light at the surface (light units: 0..255, 128 = the GS's 1.0), w the
//                    traced normal's octahedral x
//   bounce(RGBA16F): rgb the light bounced once off what the sky ray hit (same units), w the normal's octahedral y
#ifndef DEPTH_MS
#define DEPTH_MS 0
#endif
#ifndef COMPOSITE
#define COMPOSITE 0
#endif

cbuffer RtFrame : register(b0) // render/rt/rt_lighting.cpp FrameConstants
{
    float4 pixelToWorld[4];  // rows: h = (px, py, depth, 1) . rows; world = h.xyz / h.w (target pixels, centre at +0.5)
    float4 worldToPrev[4];   // rows: the previous frame's (px, py, depth, w) from (world, 1)
    float4 camera;           // xyz camera position, w the ray-traced radius
    float4 prevCamera;       // xyz the previous frame's camera position
    float4 sunDir;           // xyz towards the sun / moon, w the cone's cos (soft shadows)
    float4 sunColour;        // rgb 0..255, w 1 when there is a sun / moon
    float4 ambient;          // rgb 0..255, w the sky rays' length
    uint4 sizes;             // full w, h; traced w, h
    uint4 params;            // frame index, trace scale (1 / 2), MSAA samples, debug view
    float4 tune;             // x sky occlusion strength, y original light (Full), z mode, w depth tolerance
    float4 tune2;            // x history samples (sun), y history samples (sky), z filter step, w ray bias
    uint4 lightInfo;         // x lights, y lights with a shadow ray per pixel, z bounce rays on, w: bits 0-7 the bounce
                             // block (one traced pixel of each n x n a frame), bits 8+ parts left out (VCS_RT_ABLATE: 1
                             // the lamps' shadow rays, 2 the bounce hit's sun ray, 4 the bounce hit's lamps, 8 the bounce, 16 fewer bounce rays, 32 the alpha masks)
    float4 tune3;            // x bounce ray length, y bounce strength, z history samples (lamps), w history (bounce)
    float4 tune4;            // x the largest filter step for sun / sky / lamps (bounce: every step), yzw unused
};

// ---- scene buffers ---------------------------------------------------------------------------------------------------
struct BvhNode
{
    float3 bmin;
    uint a;
    float3 bmax;
    uint b;
};
struct BvhTri // render/rt/rt_bvh.h
{
    float4 v0; // w: the bits of the triangle's colour (RGBA8; 0 none)
    float4 e1; // w: the bits of its alpha mask word (0 solid; maskOpen)
    float4 e2;
    uint4 uv;  // xyz: its corners' texture coordinates (two half floats each, u low)
};
struct Instance // render/rt/rt_lighting.cpp GpuInstance
{
    float4 toObject[3]; // rows: object = (dot(toObject[0], p1), dot(toObject[1], p1), dot(toObject[2], p1)), p1 = (p, 1)
    uint root;          // the BLAS root node in the pool
    uint pad0, pad1, pad2;
};
struct Light // render/rt/rt_lighting.cpp GpuLight
{
    float4 posRadius; // xyz where the light is (world), w its reach
    float4 colour;    // rgb light units at the light (already x strength), w 1 for a spot (headlight)
    float4 dir;       // a spot's direction (xyz), w the cos of its cone's edge
};

StructuredBuffer<BvhNode> g_nodes : register(t8);
StructuredBuffer<BvhTri> g_tris : register(t9);
StructuredBuffer<Instance> g_insts : register(t10);
StructuredBuffer<BvhNode> g_tlas : register(t11);
StructuredBuffer<Light> g_lights : register(t12);
StructuredBuffer<uint> g_masks : register(t13); // the alpha masks: 128 x 128 bits a tile (cs_mask)

static const uint kLeaf = 0x80000000u;
static const uint kNone = 0xFFFFFFFFu;
static const float kFar = 1e30;

// The traversal stacks: a local array each for the TLAS and the BLAS walk (a BLAS walk runs inside the TLAS's). A
// full stack drops a node (a missed hit, never a wrong one). Group-shared stacks, interleaved by thread, were slower
// on a GTX 1080 Ti (2026-12-01: the trace +25 %).
#define TLAS_DEPTH 24
#define BLAS_DEPTH 32
#define TLAS_STACK uint stack[TLAS_DEPTH];
#define TLAS_PUSH(v) stack[sp++] = (v)
#define TLAS_POP stack[--sp]
#define BLAS_STACK uint stack[BLAS_DEPTH];
#define BLAS_PUSH(v) stack[sp++] = (v)
#define BLAS_POP stack[--sp]

bool slab(float3 bmin, float3 bmax, float3 o, float3 inv, float tmax)
{
    const float3 a = (bmin - o) * inv, b = (bmax - o) * inv;
    const float3 lo = min(a, b), hi = max(a, b);
    const float t0 = max(max(lo.x, lo.y), max(lo.z, 0.0));
    const float t1 = min(min(hi.x, hi.y), min(hi.z, tmax));
    return t0 <= t1;
}

// the entry distance into a box, kFar when the ray misses it before tmax
float slabT(float3 bmin, float3 bmax, float3 o, float3 inv, float tmax)
{
    const float3 a = (bmin - o) * inv, b = (bmax - o) * inv;
    const float3 lo = min(a, b), hi = max(a, b);
    const float t0 = max(max(lo.x, lo.y), max(lo.z, 0.0));
    const float t1 = min(min(hi.x, hi.y), min(hi.z, tmax));
    return t0 <= t1 ? t0 : kFar;
}

// Moller-Trumbore: (t, u, v) of the hit, t = -1 for none
float3 triHit(BvhTri t, float3 o, float3 d)
{
    const float3 p = cross(d, t.e2.xyz);
    const float det = dot(t.e1.xyz, p);
    if (abs(det) < 1e-12)
        return -1.0;
    const float inv = 1.0 / det;
    const float3 s = o - t.v0.xyz;
    const float u = dot(s, p) * inv;
    if (u < 0.0 || u > 1.0)
        return -1.0;
    const float3 q = cross(s, t.e1.xyz);
    const float v = dot(d, q) * inv;
    if (v < 0.0 || u + v > 1.0)
        return -1.0;
    return float3(dot(t.e2.xyz, q) * inv, u, v);
}

// Is the hit at (u, v) on the triangle in a hole of its texture (its alpha mask: fences, leaves)?
bool maskOpen(BvhTri t, float u, float v)
{
    const uint word = asuint(t.e1.w);
    if (word == 0u || (lightInfo.w & 0x2000u) != 0u) // (VCS_RT_ABLATE 32: solid)
        return false;
    const float2 c0 = float2(f16tof32(t.uv.x), f16tof32(t.uv.x >> 16));
    const float2 c1 = float2(f16tof32(t.uv.y), f16tof32(t.uv.y >> 16));
    const float2 c2 = float2(f16tof32(t.uv.z), f16tof32(t.uv.z >> 16));
    float2 uv = c0 * (1.0 - u - v) + c1 * u + c2 * v;
    uv.x = (word & 0x40000000u) != 0u ? saturate(uv.x) : frac(uv.x);
    uv.y = (word & 0x80000000u) != 0u ? saturate(uv.y) : frac(uv.y);
    const uint2 texel = min(uint2(uv * 128.0), uint2(127u, 127u));
    const uint tile = (word & 0x00FFFFFFu) - 1u;
    return ((g_masks[tile * 512u + texel.y * 4u + (texel.x >> 5)] >> (texel.x & 31u)) & 1u) == 0u;
}

bool hitTri(BvhTri t, float3 o, float3 d, float tmax)
{
    const float3 h = triHit(t, o, d);
    return h.x > 1e-5 && h.x < tmax && !maskOpen(t, h.y, h.z);
}

float3 safeInv(float3 d)
{
    const float e = 1e-12;
    return 1.0 / float3(abs(d.x) < e ? (d.x < 0.0 ? -e : e) : d.x, abs(d.y) < e ? (d.y < 0.0 ? -e : e) : d.y,
                        abs(d.z) < e ? (d.z < 0.0 ? -e : e) : d.z);
}

// Any hit in one instance's BLAS (the ray in its object space: an affine map keeps t)
bool blasOccluded(uint root, float3 o, float3 d, float tmax)
{
    const float3 inv = safeInv(d);
    BLAS_STACK
    uint sp = 0;
    uint node = root;
    [loop] for (uint guard = 0; guard < 4096; ++guard)
    {
        const BvhNode n = g_nodes[node];
        if (n.b & kLeaf)
        {
            const uint count = n.b & ~kLeaf;
            [loop] for (uint i = 0; i < count; ++i)
                if (hitTri(g_tris[n.a + i], o, d, tmax))
                    return true;
        }
        else
        {
            const BvhNode l = g_nodes[n.a], r = g_nodes[n.b];
            const bool hl = slab(l.bmin, l.bmax, o, inv, tmax), hr = slab(r.bmin, r.bmax, o, inv, tmax);
            if (hl && hr)
            {
                if (sp < BLAS_DEPTH)
                    BLAS_PUSH(n.b);
                node = n.a;
                continue;
            }
            if (hl || hr)
            {
                node = hl ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0)
            return false;
        node = BLAS_POP;
    }
    return false;
}

float3 objectPoint(Instance ins, float3 p)
{
    const float4 p1 = float4(p, 1.0);
    return float3(dot(ins.toObject[0], p1), dot(ins.toObject[1], p1), dot(ins.toObject[2], p1));
}

float3 objectDir(Instance ins, float3 d)
{
    const float4 d0 = float4(d, 0.0);
    return float3(dot(ins.toObject[0], d0), dot(ins.toObject[1], d0), dot(ins.toObject[2], d0));
}

// Any hit along o + t d, 0 < t < tmax (d need not be normalised: t is in its units)
bool occluded(float3 o, float3 d, float tmax)
{
    const float3 inv = safeInv(d);
    {
        const BvhNode root = g_tlas[0];
        if (!slab(root.bmin, root.bmax, o, inv, tmax))
            return false;
    }
    TLAS_STACK
    uint sp = 0;
    uint node = 0;
    [loop] for (uint guard = 0; guard < 8192; ++guard)
    {
        const BvhNode n = g_tlas[node];
        if (n.b & kLeaf)
        {
            const uint count = n.b & ~kLeaf;
            [loop] for (uint i = 0; i < count; ++i)
            {
                const Instance ins = g_insts[n.a + i];
                if (blasOccluded(ins.root, objectPoint(ins, o), objectDir(ins, d), tmax))
                    return true;
            }
        }
        else
        {
            const BvhNode l = g_tlas[n.a], r = g_tlas[n.b];
            const bool hl = slab(l.bmin, l.bmax, o, inv, tmax), hr = slab(r.bmin, r.bmax, o, inv, tmax);
            if (hl && hr)
            {
                if (sp < TLAS_DEPTH)
                    TLAS_PUSH(n.b);
                node = n.a;
                continue;
            }
            if (hl || hr)
            {
                node = hl ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0)
            return false;
        node = TLAS_POP;
    }
    return false;
}

// The nearest hit in one instance's BLAS closer than tBest (then tBest and triBest change); nearer child first
void blasClosest(uint root, float3 o, float3 d, inout float tBest, inout uint triBest)
{
    const float3 inv = safeInv(d);
    BLAS_STACK
    uint sp = 0;
    uint node = root;
    [loop] for (uint guard = 0; guard < 4096; ++guard)
    {
        const BvhNode n = g_nodes[node];
        if (n.b & kLeaf)
        {
            const uint count = n.b & ~kLeaf;
            [loop] for (uint i = 0; i < count; ++i)
            {
                const BvhTri tri = g_tris[n.a + i];
                const float3 h = triHit(tri, o, d);
                if (h.x > 1e-5 && h.x < tBest && !maskOpen(tri, h.y, h.z))
                {
                    tBest = h.x;
                    triBest = n.a + i;
                }
            }
        }
        else
        {
            const BvhNode l = g_nodes[n.a], r = g_nodes[n.b];
            const float tl = slabT(l.bmin, l.bmax, o, inv, tBest), tr = slabT(r.bmin, r.bmax, o, inv, tBest);
            if (tl < kFar && tr < kFar)
            {
                const bool leftFirst = tl <= tr;
                if (sp < BLAS_DEPTH)
                    BLAS_PUSH(leftFirst ? n.b : n.a);
                node = leftFirst ? n.a : n.b;
                continue;
            }
            if (tl < kFar || tr < kFar)
            {
                node = tl < kFar ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0)
            return;
        node = BLAS_POP;
    }
}

struct Hit
{
    float t;
    uint tri, inst; // kNone: nothing within tmax
};

// The nearest hit along o + t d, 0 < t < tmax
Hit closest(float3 o, float3 d, float tmax)
{
    Hit h;
    h.t = tmax;
    h.tri = kNone;
    h.inst = kNone;
    const float3 inv = safeInv(d);
    if (slabT(g_tlas[0].bmin, g_tlas[0].bmax, o, inv, tmax) >= kFar)
        return h;
    TLAS_STACK
    uint sp = 0;
    uint node = 0;
    [loop] for (uint guard = 0; guard < 8192; ++guard)
    {
        const BvhNode n = g_tlas[node];
        if (n.b & kLeaf)
        {
            const uint count = n.b & ~kLeaf;
            [loop] for (uint i = 0; i < count; ++i)
            {
                const Instance ins = g_insts[n.a + i];
                const uint before = h.tri;
                blasClosest(ins.root, objectPoint(ins, o), objectDir(ins, d), h.t, h.tri);
                if (h.tri != before)
                    h.inst = n.a + i;
            }
        }
        else
        {
            const BvhNode l = g_tlas[n.a], r = g_tlas[n.b];
            const float tl = slabT(l.bmin, l.bmax, o, inv, h.t), tr = slabT(r.bmin, r.bmax, o, inv, h.t);
            if (tl < kFar && tr < kFar)
            {
                const bool leftFirst = tl <= tr;
                if (sp < TLAS_DEPTH)
                    TLAS_PUSH(leftFirst ? n.b : n.a);
                node = leftFirst ? n.a : n.b;
                continue;
            }
            if (tl < kFar || tr < kFar)
            {
                node = tl < kFar ? n.a : n.b;
                continue;
            }
        }
        if (sp == 0)
            break;
        node = TLAS_POP;
    }
    return h;
}

// ---- the scene's surface --------------------------------------------------------------------------------------------
#if DEPTH_MS
Texture2DMS<float> g_depth : register(t0);
float sceneDepth(int2 p)
{
    return g_depth.Load(p, 0);
}
#else
Texture2D<float> g_depth : register(t0);
float sceneDepth(int2 p)
{
    return g_depth.Load(int3(p, 0));
}
#endif
Texture2D<float4> g_albedo : register(t1);
Texture2D<float4> g_baked : register(t2);
Texture2D<float2> g_normal : register(t3);
Texture2D<float> g_gbDepth : register(t4);

float3 worldAt(float2 px, float depth)
{
    const float4 h = px.x * pixelToWorld[0] + px.y * pixelToWorld[1] + depth * pixelToWorld[2] + pixelToWorld[3];
    return h.xyz / h.w;
}

float3 octDecode(float2 e)
{
    float3 n = float3(e, 1.0 - abs(e.x) - abs(e.y));
    if (n.z < 0.0)
    {
        const float2 s = float2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
        n.xy = (1.0 - abs(n.yx)) * s;
    }
    return normalize(n);
}

float2 octEncode(float3 n)
{
    n /= abs(n.x) + abs(n.y) + abs(n.z);
    if (n.z < 0.0)
    {
        const float2 s = float2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
        n.xy = (1.0 - abs(n.yx)) * s;
    }
    return n.xy;
}

static const float3 kLuma = float3(0.299, 0.587, 0.114);

// Does the G-buffer hold this pixel's surface (the replay drew what the scene shows here)?
bool gbufferHolds(int2 p, float depth)
{
    return g_albedo.Load(int3(p, 0)).a > 0.25 && abs(g_gbDepth.Load(int3(p, 0)) - depth) <= tune.w;
}

// The normal from the depth of the neighbours (the side nearer in depth, so edges stay sharp), facing the camera
float3 depthNormal(int2 p, float3 w)
{
    const int2 size = int2(sizes.xy);
    const int2 px = int2(min(p.x + 1, size.x - 1), p.y), nx = int2(max(p.x - 1, 0), p.y);
    const int2 py = int2(p.x, min(p.y + 1, size.y - 1)), ny = int2(p.x, max(p.y - 1, 0));
    const float d0 = sceneDepth(p);
    const float dpx = sceneDepth(px), dnx = sceneDepth(nx), dpy = sceneDepth(py), dny = sceneDepth(ny);
    const float3 wx = abs(dpx - d0) < abs(dnx - d0) ? worldAt(float2(px) + 0.5, dpx) - w : w - worldAt(float2(nx) + 0.5, dnx);
    const float3 wy = abs(dpy - d0) < abs(dny - d0) ? worldAt(float2(py) + 0.5, dpy) - w : w - worldAt(float2(ny) + 0.5, dny);
    float3 n = cross(wy, wx);
    const float l = length(n);
    n = l > 1e-12 ? n / l : float3(0.0, 0.0, 1.0);
    if (dot(n, w - camera.xyz) > 0.0)
        n = -n;
    return n;
}

struct Surface
{
    bool valid;
    float3 pos, nrm;
    float dist;
};

Surface surfaceAt(int2 p)
{
    Surface s;
    s.valid = false;
    s.pos = s.nrm = 0.0;
    s.dist = 0.0;
    const float d = sceneDepth(p);
    if (d <= 0.0)
        return s;
    s.pos = worldAt(float2(p) + 0.5, d);
    s.dist = distance(s.pos, camera.xyz);
    s.valid = s.dist < camera.w && all(isfinite(s.pos));
    s.nrm = gbufferHolds(p, d) ? octDecode(g_normal.Load(int3(p, 0))) : depthNormal(p, s.pos);
    return s;
}

// ---- random numbers: a hash per pixel and frame -------------------------------------------------------------------
uint pcg(uint v)
{
    const uint state = v * 747796405u + 2891336453u;
    const uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

float2 rand2(uint2 p, uint salt)
{
    const uint h = pcg(p.x + pcg(p.y + pcg(params.x * 8u + salt)));
    return float2(h & 0xFFFFu, h >> 16) / 65536.0;
}

void basis(float3 n, out float3 t, out float3 b)
{
    const float3 up = abs(n.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    t = normalize(cross(up, n));
    b = cross(n, t);
}

float3 cosineDir(float3 n, float2 r)
{
    float3 t, b;
    basis(n, t, b);
    const float sr = sqrt(r.x), phi = 6.2831853 * r.y;
    return normalize(t * (sr * cos(phi)) + b * (sr * sin(phi)) + n * sqrt(max(0.0, 1.0 - r.x)));
}

// ---- the lamps: lights from the game's list (street lamps, headlights, tail lights) ------------------------------------
// one light's light at p (normal n), unshadowed; toLight: from p to the light
float3 lampAt(Light L, float3 p, float3 n, out float3 toLight)
{
    toLight = L.posRadius.xyz - p;
    const float d2 = dot(toLight, toLight), r2 = L.posRadius.w * L.posRadius.w;
    if (d2 >= r2 || d2 < 1e-6)
        return 0.0;
    const float3 l = toLight * rsqrt(d2);
    const float nl = dot(n, l);
    if (nl <= 0.0)
        return 0.0;
    // an inverse-square fall-off (softened: 1 at the light, 1/2 at half the reach), windowed smoothly to 0 at the reach
    const float fall = 1.0 - d2 / r2;
    const float near = 1.0 / (1.0 + 4.0 * d2 / r2);
    float spot = 1.0;
    if (L.colour.w > 0.5)
        spot = smoothstep(L.dir.w, lerp(L.dir.w, 1.0, 0.5), dot(-l, L.dir.xyz));
    return L.colour.rgb * (fall * fall * near * nl * spot);
}

// All the lamps' light at a surface: the strongest few with a shadow ray each (shadows = lightInfo.y), the rest open
float3 lamps(float3 p, float3 n, float3 origin, uint shadows, uint2 seed)
{
    float3 open = 0.0;
    float3 strongC[4], strongL[4];
    float strongY[4];
    [unroll] for (uint k = 0; k < 4; ++k)
    {
        strongC[k] = 0.0;
        strongL[k] = 0.0;
        strongY[k] = 0.0;
    }
    [loop] for (uint i = 0; i < lightInfo.x; ++i)
    {
        const Light L = g_lights[i];
        float3 toLight;
        const float3 c = lampAt(L, p, n, toLight);
        const float y = dot(c, kLuma);
        if (y <= 0.01)
            continue;
        // into the strongest few: replace the weakest of them, which then goes unshadowed
        uint weakest = 0;
        [unroll] for (uint k = 1; k < 4; ++k)
            if (k < shadows && strongY[k] < strongY[weakest])
                weakest = k;
        if (shadows > 0 && y > strongY[weakest])
        {
            open += strongC[weakest];
            strongC[weakest] = c;
            strongL[weakest] = L.posRadius.xyz;
            strongY[weakest] = y;
        }
        else
            open += c;
    }
    float3 sum = open;
    [unroll] for (uint k = 0; k < 4; ++k)
    {
        if (k >= shadows || strongY[k] <= 0.0)
            continue;
        // to a point of the bulb (a 15 cm ball: soft edges), stopping short of it (the lamp's own shade)
        const float2 r = rand2(seed, 16u + k);
        const float3 j = float3(r.x - 0.5, r.y - 0.5, frac(r.x * 7.31 + r.y * 3.17) - 0.5) * 0.3;
        const float3 to = strongL[k] + j - origin;
        const float len = length(to);
        if (!occluded(origin, to, max(0.0, 1.0 - 0.35 / max(len, 1e-3))))
            sum += strongC[k];
    }
    return sum;
}

// ---- cs_trace: the rays of each traced pixel --------------------------------------------------------------------------
RWTexture2D<float4> g_traced : register(u0);      // base
RWTexture2D<float4> g_tracedLocal : register(u1); // local
RWTexture2D<float4> g_tracedBounce : register(u2); // bounce

int2 tracedPixel(uint2 t)
{
    // the full-resolution pixel a traced pixel stands for this frame: one of its block, by frame (the history fills in)
    const uint s = params.y;
    if (s <= 1u)
        return int2(t);
    const uint k = (params.x + (t.x + t.y * 3u)) % (s * s);
    return int2(t * s + uint2(k % s, k / s));
}

// what a bounce ray hit gives back: its colour (the triangle's, as a hue at a fixed reflectance) lit by the sun / moon
// (with a shadow ray), the sky and the lamps (unshadowed)
float3 bounceFrom(Hit h, float3 o, float3 d, uint2 seed)
{
    const BvhTri tri = g_tris[h.tri];
    const Instance ins = g_insts[h.inst];
    // the object normal to world: by the transpose of world -> object
    const float3 no = cross(tri.e1.xyz, tri.e2.xyz);
    float3 n = normalize(no.x * ins.toObject[0].xyz + no.y * ins.toObject[1].xyz + no.z * ins.toObject[2].xyz);
    if (dot(n, d) > 0.0)
        n = -n;
    const float3 p = o + d * h.t;
    const uint bits = asuint(tri.v0.w);
    float3 rho = 0.3; // no colour (lit models): grey
    if (bits != 0u)
    {
        const float3 c = float3(bits & 0xFFu, (bits >> 8) & 0xFFu, (bits >> 16) & 0xFFu);
        rho = 0.3 * saturate(c / max(dot(c, kLuma), 8.0));
    }
    float3 E = 0.5 * 0.7 * ambient.rgb; // the sky at the hit (partly hidden: not traced)
    const float nl = dot(n, sunDir.xyz);
    if (sunColour.w > 0.0 && nl > 0.0)
    {
        const float3 origin = p + n * tune2.w;
        if ((lightInfo.w & 0x200u) != 0u || !occluded(origin, sunDir.xyz, min(camera.w, 60.0)))
            E += 0.5 * sunColour.rgb * nl;
    }
    if ((lightInfo.w & 0x400u) == 0u)
        E += lamps(p, n, p + n * tune2.w, 0u, seed);
    return rho * E;
}

// Full keeps the game's own brightness (its baked world is darker at night than its light block for models): cs_trace
// sums, over the pixels the G-buffer holds, the brightness of the game's light and of the rays' sun and sky unshadowed;
// the composite scales the sun, sky and bounce by the ratio. Sums x 4 as integers: [0] the game's, [1] the rays'.
RWStructuredBuffer<uint> g_exposure : register(u4);
groupshared uint gs_exposure[2];

void traceAt(uint2 id, inout float expB, inout float expL)
{
    const int2 p = min(tracedPixel(id), int2(sizes.xy) - 1);
    const Surface s = surfaceAt(p);
    if (!s.valid)
    {
        g_traced[id] = float4(1.0, 1.0, 0.0, 0.0);
        g_tracedLocal[id] = 0.0;
        g_tracedBounce[id] = 0.0;
        return;
    }
    if (s.dist < camera.w * 0.85 && g_albedo.Load(int3(p, 0)).a > 0.75 && gbufferHolds(p, sceneDepth(p)))
    {
        const float nl = sunColour.w > 0.0 ? saturate(dot(s.nrm, sunDir.xyz)) : 0.0;
        expB = dot(g_baked.Load(int3(p, 0)).rgb * 255.0, kLuma);
        expL = dot(0.5 * (ambient.rgb + sunColour.rgb * nl), kLuma);
    }
    if (params.w == 9u)
    {
        // debug view 9, what the rays see: a ray from the camera to the surface - white where it hits that surface,
        // grey where something of the rays' scene is in front, black where it finds nothing there (not in the scene, or
        // in a hole of its alpha mask)
        const Hit h = closest(camera.xyz, s.pos - camera.xyz, 1.0 + 0.5 / max(s.dist, 1.0));
        const float seen = h.tri == kNone ? 0.0 : h.t > 1.0 - 0.3 / max(s.dist, 1.0) ? 1.0 : 0.5;
        g_traced[id] = float4(seen, 1.0, s.dist, 1.0);
        g_tracedLocal[id] = 0.0;
        g_tracedBounce[id] = float4(-1.0, 0.0, 0.0, 0.0);
        return;
    }
    const float bias = tune2.w * (1.0 + s.dist * 0.01);
    const float3 origin = s.pos + s.nrm * bias;
    // the sun / moon: a direction inside its cone (soft edges)
    float sun = 0.0;
    if (sunColour.w > 0.0 && dot(s.nrm, sunDir.xyz) > 0.0)
    {
        float3 t, b;
        basis(sunDir.xyz, t, b);
        const float2 r = rand2(id.xy, 1u);
        const float cosA = lerp(1.0, sunDir.w, r.x), sinA = sqrt(max(0.0, 1.0 - cosA * cosA)), phi = 6.2831853 * r.y;
        const float3 dir = normalize(sunDir.xyz * cosA + (t * cos(phi) + b * sin(phi)) * sinA);
        sun = occluded(origin, dir, camera.w * 1.5) ? 0.0 : 1.0;
    }
    // the sky: a cosine-weighted direction around the normal, short (occlusion close by; not traced far off, where a
    // few metres of it are under a pixel)
    float sky = 1.0;
    [branch] if (s.dist < ambient.w * 12.0)
        sky = occluded(origin, cosineDir(s.nrm, rand2(id.xy, 2u)), ambient.w) ? 0.0 : 1.0;
    // the lamps
    float3 local = 0.0;
    [branch] if (lightInfo.x > 0u)
        local = lamps(s.pos, s.nrm, origin, (lightInfo.w & 0x100u) != 0u ? 0u : lightInfo.y, id.xy);
    const float2 oct = octEncode(s.nrm);
    g_traced[id] = float4(sun, sky, s.dist, 1.0);
    g_tracedLocal[id] = float4(local, oct.x);
    g_tracedBounce[id] = float4(-1.0, 0.0, 0.0, oct.y); // no bounce sample (cs_bounce writes those it traces)
}

[numthreads(8, 8, 1)]
void cs_trace(uint3 id : SV_DispatchThreadID, uint lane : SV_GroupIndex)
{
    if (lane == 0u)
    {
        gs_exposure[0] = 0u;
        gs_exposure[1] = 0u;
    }
    GroupMemoryBarrierWithGroupSync();
    float expB = 0.0, expL = 0.0;
    if (id.x < sizes.z && id.y < sizes.w)
        traceAt(id.xy, expB, expL);
    InterlockedAdd(gs_exposure[0], uint(expB * 4.0 + 0.5));
    InterlockedAdd(gs_exposure[1], uint(expL * 4.0 + 0.5));
    GroupMemoryBarrierWithGroupSync();
    if (lane == 0u)
    {
        InterlockedAdd(g_exposure[0], gs_exposure[0]);
        InterlockedAdd(g_exposure[1], gs_exposure[1]);
    }
}

// ---- cs_bounce: the bounce rays, one traced pixel of each n x n a frame in turn --------------------------------------
// A pass of its own, one thread per bounce ray: in cs_trace the few bouncing threads held up their whole warp. It runs
// after cs_trace and writes over its "none" (r < 0) where it traces; the history fills in the rest.
[numthreads(8, 8, 1)]
void cs_bounce(uint3 id : SV_DispatchThreadID)
{
    const uint block = max(lightInfo.w & 0xFFu, 1u);
    const uint k = params.x % (block * block);
    const uint2 t = id.xy * block + uint2(k % block, k / block);
    if (t.x >= sizes.z || t.y >= sizes.w)
        return;
    const int2 p = min(tracedPixel(t), int2(sizes.xy) - 1);
    const Surface s = surfaceAt(p);
    if (!s.valid || s.dist >= ambient.w * 12.0)
        return;
    const float3 origin = s.pos + s.nrm * (tune2.w * (1.0 + s.dist * 0.01));
    const float3 dir = cosineDir(s.nrm, rand2(t, 3u));
    const Hit h = closest(origin, dir, tune3.x);
    const float3 bounce = h.tri != kNone ? bounceFrom(h, origin, dir, t) : 0.0;
    g_tracedBounce[t] = float4(bounce, octEncode(s.nrm).y);
}

// ---- cs_mask: a texture's alpha as a mask tile (render/rt/rt_lighting.cpp bakeMasks) -------------------------------
// 128 x 128 bits over the whole texture, a bit set where the draw's alpha test passes (alpha >= / > AREF; blended
// draws: alpha >= 64, half of the GS's opaque 128). One thread per 32 bits.
cbuffer RtMask : register(b1)
{
    uint4 maskParams; // x the tile, y z the texture's size, w the test (0 >=, 1 >, 2 blended)
    uint4 maskRef;    // x AREF
};
Texture2D<float4> g_maskTexture : register(t0);
RWStructuredBuffer<uint> g_maskOut : register(u4);

[numthreads(64, 1, 1)]
void cs_mask(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= 512u)
        return;
    const uint y = id.x / 4u, x0 = (id.x % 4u) * 32u;
    const int2 size = int2(max(maskParams.yz, uint2(1u, 1u)));
    uint bits = 0u;
    [loop] for (uint b = 0u; b < 32u; ++b)
    {
        const int2 t = min(int2((float2(x0 + b, y) + 0.5) / 128.0 * float2(size)), size - 1);
        const float a = floor(g_maskTexture.Load(int3(t, 0)).a * 255.0 + 0.5);
        const float r = float(maskRef.x);
        const bool solid = maskParams.w == 0u ? a >= r : maskParams.w == 1u ? a > r : a >= 64.0;
        if (solid)
            bits |= 1u << b;
    }
    g_maskOut[maskParams.x * 512u + id.x] = bits;
}

// ---- cs_temporal: this frame's rays with the reprojected history ----------------------------------------------------
Texture2D<float4> g_current : register(t5);       // cs_trace's base
Texture2D<float4> g_history : register(t6);       // last frame's cs_temporal base
Texture2D<float4> g_currentLocal : register(t1);  // ... local
Texture2D<float4> g_historyLocal : register(t2);
Texture2D<float4> g_currentBounce : register(t3); // ... bounce
Texture2D<float4> g_historyBounce : register(t4);
RWTexture2D<float4> g_accum : register(u0);       // base (w: samples)
RWTexture2D<float4> g_accumLocal : register(u1);
RWTexture2D<float4> g_accumBounce : register(u2);

[numthreads(8, 8, 1)]
void cs_temporal(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= sizes.z || id.y >= sizes.w)
        return;
    const float4 cur = g_current.Load(int3(id.xy, 0));
    float4 local = g_currentLocal.Load(int3(id.xy, 0));
    float4 bounce = g_currentBounce.Load(int3(id.xy, 0));
    if (cur.w <= 0.0)
    {
        g_accum[id.xy] = float4(1.0, 1.0, 0.0, 0.0);
        g_accumLocal[id.xy] = local;
        g_accumBounce[id.xy] = float4(max(bounce.rgb, 0.0), bounce.w);
        return;
    }
    const int2 p = min(tracedPixel(id.xy), int2(sizes.xy) - 1);
    const float3 w = worldAt(float2(p) + 0.5, sceneDepth(p));
    const float4 prev = w.x * worldToPrev[0] + w.y * worldToPrev[1] + w.z * worldToPrev[2] + worldToPrev[3];
    float4 acc = float4(cur.xy, cur.z, 1.0);
    if (prev.w > 0.0)
    {
        const float2 prevPx = prev.xy / prev.w; // full-resolution pixels of the last frame
        const float2 prevT = prevPx / float(params.y);
        if (all(prevT >= 0.0) && all(prevT < float2(sizes.zw)))
        {
            const int3 q = int3(int2(prevT), 0);
            const float4 h = g_history.Load(q);
            const float expect = distance(w, prevCamera.xyz);
            if (h.w > 0.0 && abs(h.z - expect) < 0.03 * expect + 0.05)
            {
                const float2 n = min(h.ww + 1.0, tune2.xy);
                acc.xy = lerp(h.xy, cur.xy, 1.0 / n);
                acc.w = min(h.w + 1.0, max(max(tune2.x, tune2.y), max(tune3.z, tune3.w)));
                // the normal stays this frame's (w)
                local.rgb = lerp(g_historyLocal.Load(q).rgb, local.rgb, 1.0 / min(h.w + 1.0, tune3.z));
                // the bounce: a sample every few frames (none: r < 0), so its history counts samples, not frames
                const float3 hb = g_historyBounce.Load(q).rgb;
                const float perSample = float(max((lightInfo.w & 0xFFu) * (lightInfo.w & 0xFFu), 1u));
                bounce.rgb = bounce.r >= 0.0 ? lerp(hb, bounce.rgb, 1.0 / min(floor(h.w / perSample) + 1.0, tune3.w)) : hb;
            }
        }
    }
    if (bounce.r < 0.0) // no sample and no history
        bounce.rgb = 0.0;
    acc.z = cur.z;
    g_accum[id.xy] = acc;
    g_accumLocal[id.xy] = local;
    g_accumBounce[id.xy] = bounce;
}

// ---- cs_filter: an a-trous step (5x5, every `step`th traced pixel), weighted by distance and normal --------------------
Texture2D<float4> g_inLocal : register(t6);
Texture2D<float4> g_inBounce : register(t7);
RWTexture2D<float4> g_outBase : register(u0);
RWTexture2D<float4> g_outLocal : register(u1);
RWTexture2D<float4> g_outBounce : register(u2);

[numthreads(8, 8, 1)]
void cs_filter(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= sizes.z || id.y >= sizes.w)
        return;
    const float4 c = g_current.Load(int3(id.xy, 0));
    const float4 cl = g_inLocal.Load(int3(id.xy, 0));
    const float4 cb = g_inBounce.Load(int3(id.xy, 0));
    if (c.z <= 0.0)
    {
        g_outBase[id.xy] = c;
        g_outLocal[id.xy] = cl;
        g_outBounce[id.xy] = cb;
        return;
    }
    const int step = int(tune2.z);
    const bool all3 = tune2.z <= tune4.x; // sun / sky / lamps only on the first steps: their edges stay sharper
    const float3 nc = octDecode(float2(cl.w, cb.w));
    const float kernel[3] = {0.375, 0.25, 0.0625};
    float2 sum = 0.0;
    float3 sumL = 0.0, sumB = 0.0;
    float weights = 0.0, weightsN = 0.0;
    [unroll] for (int y = -2; y <= 2; ++y)
        [unroll] for (int x = -2; x <= 2; ++x)
        {
            const int3 q = int3(clamp(int2(id.xy) + int2(x, y) * step, int2(0, 0), int2(sizes.zw) - 1), 0);
            const float4 s = g_current.Load(q);
            if (s.z <= 0.0)
                continue;
            const float4 sl = g_inLocal.Load(q), sb = g_inBounce.Load(q);
            const float w = kernel[abs(x)] * kernel[abs(y)] * exp(-abs(s.z - c.z) / (0.02 * c.z + 0.05));
            const float wn = w * pow(saturate(dot(nc, octDecode(float2(sl.w, sb.w)))), 8.0);
            sum += s.xy * w;
            weights += w;
            sumL += sl.rgb * wn;
            sumB += sb.rgb * wn;
            weightsN += wn;
        }
    const bool okN = weightsN > 1e-6;
    g_outBase[id.xy] = float4(all3 && weights > 0.0 ? sum / weights : c.xy, c.z, c.w);
    g_outLocal[id.xy] = float4(all3 && okN ? sumL / weightsN : cl.rgb, cl.w);
    g_outBounce[id.xy] = float4(okN ? sumB / weightsN : cb.rgb, cb.w);
}

// ---- the composite: a full-screen triangle over the scene target -----------------------------------------------------
struct FullOut
{
    float4 pos : SV_Position;
};

FullOut vs_fullscreen(uint id : SV_VertexID)
{
    FullOut o;
    const float2 uv = float2((id << 1) & 2, id & 2);
    o.pos = float4(uv * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    return o;
}

Texture2D<float4> g_light : register(t5);       // cs_filter's base (traced resolution)
Texture2D<float4> g_lightLocal : register(t6);  // ... local
Texture2D<float4> g_lightBounce : register(t7); // ... bounce
StructuredBuffer<uint> g_exposureIn : register(t13); // cs_trace's sums

// Full: the rays' sun and sky scaled to the game's brightness (1 without enough held pixels; within 0.25 .. 2)
float exposure()
{
    const float game = float(g_exposureIn[0]), rays = float(g_exposureIn[1]);
    return rays > 4.0 * 1000.0 ? clamp(game / rays, 0.25, 2.0) : 1.0;
}

struct Upsampled
{
    float2 vis;    // sun, sky visibility
    float3 local;  // the lamps
    float3 bounce; // the bounce
};

// the traced result at a full-resolution pixel: the 2x2 traced pixels around it, weighted by distance (and normal, for
// the lamps and the bounce)
Upsampled upsample(int2 p, float dist, float3 n)
{
    const float s = float(params.y);
    const float2 t = (float2(p) + 0.5) / s - 0.5;
    const int2 i = int2(floor(t));
    const float2 f = t - floor(t);
    Upsampled u;
    u.vis = 0.0;
    u.local = 0.0;
    u.bounce = 0.0;
    float weights = 0.0, weightsN = 0.0;
    [unroll] for (int k = 0; k < 4; ++k)
    {
        const int2 o = int2(k & 1, k >> 1);
        const int3 q = int3(clamp(i + o, int2(0, 0), int2(sizes.zw) - 1), 0);
        const float4 v = g_light.Load(q);
        if (v.z <= 0.0)
            continue;
        const float4 l = g_lightLocal.Load(q), b = g_lightBounce.Load(q);
        const float bw = (o.x ? f.x : 1.0 - f.x) * (o.y ? f.y : 1.0 - f.y) + 1e-3;
        const float w = bw * exp(-abs(v.z - dist) / (0.02 * dist + 0.05));
        const float wn = w * (pow(saturate(dot(n, octDecode(float2(l.w, b.w)))), 4.0) + 1e-3);
        u.vis += v.xy * w;
        weights += w;
        u.local += l.rgb * wn;
        u.bounce += b.rgb * wn;
        weightsN += wn;
    }
    if (weights > 1e-4)
        u.vis /= weights;
    else
        u.vis = 1.0;
    if (weightsN > 1e-6)
    {
        u.local /= weightsN;
        u.bounce /= weightsN;
    }
    return u;
}

float4 ps_composite(FullOut i) : SV_Target0
{
    const int2 p = int2(i.pos.xy);
    const float d = sceneDepth(p);
    const float4 none = COMPOSITE == 0 ? float4(1.0, 1.0, 1.0, 1.0) : float4(0.0, 0.0, 0.0, 0.0);
    if (d <= 0.0)
    {
#if COMPOSITE == 3
        return float4(0.0, 0.0, 0.0, 1.0);
#else
        discard;
        return none;
#endif
    }
    const float3 w = worldAt(float2(p) + 0.5, d);
    const float dist = distance(w, camera.xyz);
    // fades back to the game's own lighting over the last 15% of the radius
    const float fade = saturate((camera.w - dist) / (0.15 * camera.w));
    const bool held = gbufferHolds(p, d);
    const float3 n = held ? octDecode(g_normal.Load(int3(p, 0))) : depthNormal(p, w);
    Upsampled u;
    if (fade > 0.0)
        u = upsample(p, dist, n);
    else
    {
        u.vis = 1.0;
        u.local = 0.0;
        u.bounce = 0.0;
    }
    const float2 vis = u.vis;
    const float sky = lerp(1.0, vis.y, tune.x);
    const float nl = sunColour.w > 0.0 ? saturate(dot(n, sunDir.xyz)) : 0.0;
    const float3 S = sunColour.rgb * nl, A = ambient.rgb;
    // the game's light with the sun's part shadowed and the sky's part occluded (both are in its baked colours)
    const float3 ratio = (A * sky + S * vis.x) / max(A + S, 1.0);
    const float4 albedo = g_albedo.Load(int3(p, 0));
    const float4 baked = g_baked.Load(int3(p, 0));
    const bool full = tune.z > 1.5 && held && albedo.a > 0.75;
#if COMPOSITE == 3
    // debug views (VCS_RT_DEBUG): 1 sun, 2 sky, 3 normal, 4 albedo, 5 baked light, 6 G-buffer held (green) / not (red),
    // 7 the lamps' light, 8 the bounce (light units / 128), 9 what the rays see (traceAt)
    const uint v = params.w;
    if (v == 1u || v == 9u) return float4(vis.xxx, 1.0);
    if (v == 2u) return float4(vis.yyy, 1.0);
    if (v == 3u) return float4(n * 0.5 + 0.5, 1.0);
    if (v == 4u) return float4(albedo.rgb, 1.0);
    if (v == 5u) return float4(baked.rgb, 1.0);
    if (v == 7u) return float4(min(u.local / 128.0, 1.0), 1.0);
    if (v == 8u) return float4(min(u.bounce / 64.0, 1.0), 1.0);
    return float4(held ? 0.0 : 1.0, held ? 1.0 : 0.0, fade, 1.0);
#elif COMPOSITE == 0
    // multiply: Shadows & sky everywhere; Full where the G-buffer can't say what the surface is
    if (full)
        return none;
    const float fog = held ? baked.a : 1.0;
    return float4(lerp(1.0, ratio, fade * fog), 1.0);
#else
    if (!full)
    {
        discard;
        return none;
    }
    // Full: the surface lit by the sun / moon and the sky in the game's own colours (its light block, 0..255; the
    // lit models' 1/510 material scale: 255 is double brightness), the lamps and the bounce. The vertex colour holds the
    // world's painted colour as well as its light (grass is green there, its texture grey): the rays give the light, the
    // vertex colour keeps its hue (`paint`, a colour of brightness 1). The sun and sky give a brightness only (their
    // tint is in the baked colours already); the lamps and the bounce bring their own colour. The game's own light is
    // mixed back in by `tune.y`.
    const float3 B = baked.rgb * 255.0;
    // (a saturated dark colour - deep blue - would be scaled far past white: no channel above 1.5)
    float3 paint = B / max(dot(B, kLuma), 4.0);
    paint /= max(1.0, max(paint.r, max(paint.g, paint.b)) / 1.5);
    // for the lamps and the bounce, the paint without the tint of the game's light (blue at night): the ambient's hue
    // taken out, so a white headlight lights a grey road grey
    const float3 tint = clamp(A / max(dot(A, kLuma), 1.0), 0.25, 4.0);
    float3 paintTrue = paint / tint;
    paintTrue /= max(dot(paintTrue, kLuma), 1e-3);
    paintTrue /= max(1.0, max(paintTrue.r, max(paintTrue.g, paintTrue.b)) / 1.5);
    const float k = exposure();
    const float lit = k * dot(0.5 * (A * sky + S * vis.x), kLuma);
    const float3 L = lerp(paint * lit + paintTrue * (u.local + k * tune3.y * u.bounce), B, tune.y);
    const float3 expected = min(albedo.rgb * B / 128.0, 1.0);
    const float3 target = min(albedo.rgb * L / 128.0, 1.0);
    const float3 delta = (target - expected) * (baked.a * fade);
#if COMPOSITE == 1
    return float4(max(delta, 0.0), 0.0);
#else
    return float4(max(-delta, 0.0), 0.0);
#endif
#endif
}
