// The ray-traced lighting (render/rt/rt_lighting.h, docs/RAY_TRACED_LIGHTING.md): software ray tracing in compute
// shaders against a two-level BVH (render/rt/rt_bvh.h: BLAS per mesh in one pool, a TLAS over the frame's instances),
// a temporal + spatial filter, and the composite into the scene target.
//
// Entry points (shaders.txt): cs_trace (sun + sky rays, one sample per traced pixel), cs_temporal (reprojected
// history), cs_filter (an a-trous step), vs_fullscreen + ps_composite (COMPOSITE: 0 multiply, 1 add, 2 subtract,
// 3 debug view). DEPTH_MS=1: the scene's depth is multisampled (sample 0 is read).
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
};

// ---- scene buffers ---------------------------------------------------------------------------------------------------
struct BvhNode
{
    float3 bmin;
    uint a;
    float3 bmax;
    uint b;
};
struct BvhTri
{
    float4 v0;
    float4 e1;
    float4 e2;
};
struct Instance // render/rt/rt_lighting.cpp GpuInstance
{
    float4 toObject[3]; // rows: object = (dot(toObject[0], p1), dot(toObject[1], p1), dot(toObject[2], p1)), p1 = (p, 1)
    uint root;          // the BLAS root node in the pool
    uint pad0, pad1, pad2;
};

StructuredBuffer<BvhNode> g_nodes : register(t8);
StructuredBuffer<BvhTri> g_tris : register(t9);
StructuredBuffer<Instance> g_insts : register(t10);
StructuredBuffer<BvhNode> g_tlas : register(t11);

static const uint kLeaf = 0x80000000u;

bool slab(float3 bmin, float3 bmax, float3 o, float3 inv, float tmax)
{
    const float3 a = (bmin - o) * inv, b = (bmax - o) * inv;
    const float3 lo = min(a, b), hi = max(a, b);
    const float t0 = max(max(lo.x, lo.y), max(lo.z, 0.0));
    const float t1 = min(min(hi.x, hi.y), min(hi.z, tmax));
    return t0 <= t1;
}

bool hitTri(BvhTri t, float3 o, float3 d, float tmax)
{
    const float3 p = cross(d, t.e2.xyz);
    const float det = dot(t.e1.xyz, p);
    if (abs(det) < 1e-12)
        return false;
    const float inv = 1.0 / det;
    const float3 s = o - t.v0.xyz;
    const float u = dot(s, p) * inv;
    if (u < 0.0 || u > 1.0)
        return false;
    const float3 q = cross(s, t.e1.xyz);
    const float v = dot(d, q) * inv;
    if (v < 0.0 || u + v > 1.0)
        return false;
    const float h = dot(t.e2.xyz, q) * inv;
    return h > 1e-5 && h < tmax;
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
    uint stack[32];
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
                if (sp < 32)
                    stack[sp++] = n.b;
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
        node = stack[--sp];
    }
    return false;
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
    uint stack[32];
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
                const float4 o1 = float4(o, 1.0), d0 = float4(d, 0.0);
                const float3 oo = float3(dot(ins.toObject[0], o1), dot(ins.toObject[1], o1), dot(ins.toObject[2], o1));
                const float3 dd = float3(dot(ins.toObject[0], d0), dot(ins.toObject[1], d0), dot(ins.toObject[2], d0));
                if (blasOccluded(ins.root, oo, dd, tmax))
                    return true;
            }
        }
        else
        {
            const BvhNode l = g_tlas[n.a], r = g_tlas[n.b];
            const bool hl = slab(l.bmin, l.bmax, o, inv, tmax), hr = slab(r.bmin, r.bmax, o, inv, tmax);
            if (hl && hr)
            {
                if (sp < 32)
                    stack[sp++] = n.b;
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
        node = stack[--sp];
    }
    return false;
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
    const uint h = pcg(p.x + pcg(p.y + pcg(params.x * 2u + salt)));
    return float2(h & 0xFFFFu, h >> 16) / 65536.0;
}

void basis(float3 n, out float3 t, out float3 b)
{
    const float3 up = abs(n.z) < 0.999 ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
    t = normalize(cross(up, n));
    b = cross(n, t);
}

// ---- cs_trace: one sun and one sky ray for each traced pixel ----------------------------------------------------------
RWTexture2D<float4> g_traced : register(u0); // x sun visibility, y sky visibility, z distance to the camera (0: none)

int2 tracedPixel(uint2 t)
{
    // the full-resolution pixel a traced pixel stands for this frame: one of its block, by frame (the history fills in)
    const uint s = params.y;
    if (s <= 1u)
        return int2(t);
    const uint k = (params.x + (t.x + t.y * 3u)) % (s * s);
    return int2(t * s + uint2(k % s, k / s));
}

[numthreads(8, 8, 1)]
void cs_trace(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= sizes.z || id.y >= sizes.w)
        return;
    const int2 p = min(tracedPixel(id.xy), int2(sizes.xy) - 1);
    const Surface s = surfaceAt(p);
    if (!s.valid)
    {
        g_traced[id.xy] = float4(1.0, 1.0, 0.0, 0.0);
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
    {
        float3 t, b;
        basis(s.nrm, t, b);
        const float2 r = rand2(id.xy, 2u);
        const float sr = sqrt(r.x), phi = 6.2831853 * r.y;
        const float3 dir = normalize(t * (sr * cos(phi)) + b * (sr * sin(phi)) + s.nrm * sqrt(max(0.0, 1.0 - r.x)));
        sky = occluded(origin, dir, ambient.w) ? 0.0 : 1.0;
    }
    g_traced[id.xy] = float4(sun, sky, s.dist, 1.0);
}

// ---- cs_temporal: this frame's rays with the reprojected history ----------------------------------------------------
Texture2D<float4> g_current : register(t5); // cs_trace's output
Texture2D<float4> g_history : register(t6); // last frame's cs_temporal output
SamplerState g_linear : register(s0);
RWTexture2D<float4> g_accum : register(u1); // x sun, y sky, z distance, w samples

[numthreads(8, 8, 1)]
void cs_temporal(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= sizes.z || id.y >= sizes.w)
        return;
    const float4 cur = g_current.Load(int3(id.xy, 0));
    if (cur.w <= 0.0)
    {
        g_accum[id.xy] = float4(1.0, 1.0, 0.0, 0.0);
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
            const float4 h = g_history.Load(int3(int2(prevT), 0));
            const float expect = distance(w, prevCamera.xyz);
            if (h.w > 0.0 && abs(h.z - expect) < 0.03 * expect + 0.05)
            {
                const float2 n = min(h.ww + 1.0, tune2.xy);
                acc.xy = lerp(h.xy, cur.xy, 1.0 / n);
                acc.w = min(h.w + 1.0, max(tune2.x, tune2.y));
            }
        }
    }
    acc.z = cur.z;
    g_accum[id.xy] = acc;
}

// ---- cs_filter: an a-trous step (5x5, every `step`th traced pixel), weighted by distance ------------------------------
RWTexture2D<float4> g_filtered : register(u2);

[numthreads(8, 8, 1)]
void cs_filter(uint3 id : SV_DispatchThreadID)
{
    if (id.x >= sizes.z || id.y >= sizes.w)
        return;
    const float4 c = g_current.Load(int3(id.xy, 0));
    if (c.z <= 0.0)
    {
        g_filtered[id.xy] = c;
        return;
    }
    const int step = int(tune2.z);
    const float kernel[3] = {0.375, 0.25, 0.0625};
    float2 sum = 0.0;
    float weights = 0.0;
    [unroll] for (int y = -2; y <= 2; ++y)
        [unroll] for (int x = -2; x <= 2; ++x)
        {
            const int2 q = clamp(int2(id.xy) + int2(x, y) * step, int2(0, 0), int2(sizes.zw) - 1);
            const float4 s = g_current.Load(int3(q, 0));
            if (s.z <= 0.0)
                continue;
            const float w = kernel[abs(x)] * kernel[abs(y)] * exp(-abs(s.z - c.z) / (0.02 * c.z + 0.05));
            sum += s.xy * w;
            weights += w;
        }
    g_filtered[id.xy] = float4(weights > 0.0 ? sum / weights : c.xy, c.z, c.w);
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

Texture2D<float4> g_light : register(t5); // cs_filter's output (traced resolution)

// the traced result at a full-resolution pixel: the 2x2 traced pixels around it, weighted by distance
float2 upsample(int2 p, float dist)
{
    const float s = float(params.y);
    const float2 t = (float2(p) + 0.5) / s - 0.5;
    const int2 i = int2(floor(t));
    const float2 f = t - floor(t);
    float2 sum = 0.0;
    float weights = 0.0;
    [unroll] for (int k = 0; k < 4; ++k)
    {
        const int2 o = int2(k & 1, k >> 1);
        const int2 q = clamp(i + o, int2(0, 0), int2(sizes.zw) - 1);
        const float4 v = g_light.Load(int3(q, 0));
        if (v.z <= 0.0)
            continue;
        const float bw = (o.x ? f.x : 1.0 - f.x) * (o.y ? f.y : 1.0 - f.y) + 1e-3;
        const float w = bw * exp(-abs(v.z - dist) / (0.02 * dist + 0.05));
        sum += v.xy * w;
        weights += w;
    }
    return weights > 1e-4 ? sum / weights : float2(1.0, 1.0);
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
    const float2 vis = fade > 0.0 ? upsample(p, dist) : float2(1.0, 1.0);
    const float sky = lerp(1.0, vis.y, tune.x);
    const float nl = sunColour.w > 0.0 ? saturate(dot(n, sunDir.xyz)) : 0.0;
    const float3 S = sunColour.rgb * nl, A = ambient.rgb;
    // the game's light with the sun's part shadowed and the sky's part occluded (both are in its baked colours)
    const float3 ratio = (A * sky + S * vis.x) / max(A + S, 1.0);
    const float4 albedo = g_albedo.Load(int3(p, 0));
    const float4 baked = g_baked.Load(int3(p, 0));
    const bool full = tune.z > 1.5 && held && albedo.a > 0.75;
#if COMPOSITE == 3
    // debug views (VCS_RT_DEBUG): 1 sun, 2 sky, 3 normal, 4 albedo, 5 baked light, 6 G-buffer held (green) / not (red)
    const uint v = params.w;
    if (v == 1u) return float4(vis.xxx, 1.0);
    if (v == 2u) return float4(vis.yyy, 1.0);
    if (v == 3u) return float4(n * 0.5 + 0.5, 1.0);
    if (v == 4u) return float4(albedo.rgb, 1.0);
    if (v == 5u) return float4(baked.rgb, 1.0);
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
    // lit models' 1/510 material scale: 255 is double brightness). The vertex colour holds the world's painted colour
    // as well as its light (grass is green there, its texture grey): the rays give the brightness, the vertex colour
    // keeps its hue. The game's own light is mixed back in by `tune.y`.
    const float3 B = baked.rgb * 255.0;
    const float3 luma = float3(0.299, 0.587, 0.114);
    const float lit = dot(0.5 * (A * sky + S * vis.x), luma);
    const float3 L = lerp(B * (lit / max(dot(B, luma), 4.0)), B, tune.y);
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
