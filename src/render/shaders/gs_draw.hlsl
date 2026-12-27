// GS primitive drawing for the HW GS renderer (gs_hw.cpp): HLSL port of its former GLSL shaders.
// Render targets hold PS2 rows top-down (texture row = PS2 row); colours and alpha are 0..255 values / 255.
// DUAL_SOURCE=1 also outputs the blend factor C as the second colour (Src1Alpha blending).
// SAMPLE_MODE: the pixel shader built for one way of reading the texture, picked per draw by gs_hw.cpp (drawSampleMode):
// only that path's code, so fewer registers and no branches between paths (docs/PERFORMANCE.md 18). The same code as the
// per-draw choice below, so the same pixels.
//   0 every way, chosen per draw from the constants (PS2X_HW_SPECIALISE=0; PS2X_HW_GATHER=verify)
//   1 no texture   2 nearest (fetchTexel)   3 the GS's bilinear by four loads   4 the hardware sampler (anisotropic option)
//   5 the GS's bilinear by Gather   6 a render target read 1:1 at full resolution (sampleRtFull)
#ifndef SAMPLE_MODE
#define SAMPLE_MODE 0
#endif
// SHADER_DEPTH: 1 the pixel shader writes the GS depth (SV_Depth), 0 the rasterised depth is used - the same value
// (both the vertex depth interpolated linearly in screen space) and early depth rejection stays on (PERFORMANCE.md 26)
#ifndef SHADER_DEPTH
#define SHADER_DEPTH 1
#endif
// FAST: ps_fast, the pixel shader most draws take (docs/PERFORMANCE.md 33): the same pixels as ps_main for a fraction of
// the work. ALPHA_TEST: 1 with the alpha test (discard), 0 for draws whose test always passes. SCREEN: 1 for the full-screen
// effects (coordinates in texels: FST, no fog, no alpha test, one colour on every vertex). TEXTURE_ALPHA: 0 for draws that
// don't use the texture's alpha (TCC 0, or the same as without it: 128 everywhere). BLENDED: 0 for draws written as they
// are. SAMPLE_MODE 7: 6 without filtering. ANY_SCALE: 1:1 reads (6, 7) at every scale, 0 at those whose pixel centres
// never fall on a PS2 pixel's edge (gs_hw.cpp plainEdges). PLAIN: 1 for the SCREEN draws of SAMPLE_MODE 5 whose
// coordinates the sampler can wrap by itself (gs_hw.cpp noRepeat) and whose colour makes the texture no brighter: all of VCS's
#ifndef FAST
#define FAST 0
#endif
#ifndef ALPHA_TEST
#define ALPHA_TEST 1
#endif
#ifndef SCREEN
#define SCREEN 0
#endif
#ifndef BLENDED
#define BLENDED 1
#endif
#ifndef TEXTURE_ALPHA
#define TEXTURE_ALPHA 1
#endif
#ifndef ANY_SCALE
#define ANY_SCALE 0
#endif
#ifndef PLAIN
#define PLAIN 0
#endif
// SAMPLE_MODE 8, ps_coordinate (COORDINATE 0 U, 1 V) and ps_spread: the reflection map's filtered copy (fastFiltered)
#ifndef COORDINATE
#define COORDINATE 0
#endif

cbuffer Draw : register(b0)
{
    float4 targetRtFix;    // target size (PS2 pixels), render-target texel scale x (y: rtOrigin.w), FIX
    int4 tmeTfxTccFst;
    int4 linearIipFgeAte;
    int4 atstArefAfailRt;  // ATST, AREF, pass (0: alpha-test passing pixels, 1: failing ones), texture is a render target
    int4 texSizeWrap;      // texture w, h, WMS, WMT
    int4 region;           // MINU, MAXU, MINV, MAXV
    float4 rtOrigin;       // xy: texture origin inside the render target (PS2 pixels); z: pixel-centre offset (0.5: the
                           // GS samples pixel X at X, D3D at X + 0.5 - geometry moves by z to sample where the GS does);
                           // w: render-target texel scale y
    int4 blendCPremul;     // C (0 As, 1 Ad, 2 FIX), premultiply (0 none, 1 rgb *= C, 2 rgb *= 1 + C)
    float4 fogColor;       // rgb 0..255
    float4 filterSize;     // a filtered read (atstArefAfailRt.w == 3, sampleRtFiltered): xy the footprint of one target
                           // PS2 pixel in source texels (the tent's half-width), zw the source's size in texels (clamp)
    float4 filterDest;     // a filtered read: xy the target's own scale (target pixels per PS2 pixel)
#if FAST
    // ps_fast's: the state above worked out once per draw (gs_hw.cpp fastDraw). SAMPLE_MODE 6 (a render target read
    // 1:1) has its own meaning for the first four
    float4 fastUv;         // xy: texture coordinate -> texels after the division by Q (SAMPLE_MODE 4: -> 0..1); z: 1 no
                           //     division (FST); mode 6: xy the origin, zw target pixels per texel
    float4 fastSize;       // xy: texture size, zw: 1 / size where it repeats, 0 where it doesn't; mode 6 without
                           //     ANY_SCALE: xy the first, zw the last target pixel read as it is
    float4 fastRange;      // xy: first, zw: last texel; mode 6 without ANY_SCALE: xy / zw the pixel read before the first
                           //     / after the last
    float4 fastRead;       // texel -> texture pixel: (texel + xy) * zw (render targets read per PS2 texel); mode 5: zw
                           //     1 / size; mode 6: xy 1 / target pixels per texel
    float4 fastColour;     // texture * (x + vertex * y) for the colour, (z + vertex * w) for the alpha
    float4 fastFog;        // rgb: fog colour * 255 + 0.5; w: 1 with fog
    float4 fastTest;       // x..y: the alphas that pass, z: 1 they fail instead; w: vertex alpha added (TCC 0)
    float4 fastBlend;      // C = alpha * x + y; the colour * (z + C * w)
#endif
};

struct VSIn
{
    float3 pos : POSITION;  // PS2 pixels; depth 0..1
    float3 stq : TEXCOORD0; // STQ, or U/V texels with q = 1 (FST)
    float4 col : COLOR0;
    float fog : TEXCOORD1;  // 0..1 (1 = no fog)
};

// The point size output: Vulkan's, and Metal's vertex stage only (tools/hlsl_msl.py)
#if VCS_SPIRV && VCS_VERTEX
#define VCS_POINT_SIZE 1
#else
#define VCS_POINT_SIZE 0
#endif

struct VSOut
{
    float4 pos : SV_Position;
    noperspective float3 stq : TEXCOORD0;
    noperspective float4 col : COLOR0;
    nointerpolation float4 colFlat : COLOR1; // the recorder gives flat primitives one colour on every vertex
    noperspective float fog : TEXCOORD1;
    noperspective float depth : TEXCOORD2;
    float2 clip : SV_ClipDistance0; // native draws: the PS2 clip test's near / far planes
#if VCS_POINT_SIZE
    // Vulkan and Metal points need one (D3D11's are always 1 pixel). The vertex stage's output only: it is a built-in
    // there, but an ordinary input of a pixel shader, which nothing writes - Metal fails the pipeline, and Vulkan
    // forbids it (VUID-RuntimeSpirv-OpEntryPoint-08743)
    [[vk::builtin("PointSize")]] float psize : PSIZE;
#endif
};

VSOut vs_main(VSIn i)
{
    VSOut o;
    const float2 p = (i.pos.xy + rtOrigin.z) / targetRtFix.xy;
    o.pos = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, i.pos.z, 1.0);
    o.depth = i.pos.z;
    o.stq = i.stq;
    o.col = i.col;
    o.colFlat = i.col;
    o.fog = i.fog;
    o.clip = float2(1.0, 1.0);
#if VCS_POINT_SIZE
    o.psize = 1.0;
#endif
    return o;
}

// Native draws (packet-level HLE, docs/NATIVE_RENDERER.md stage 4+): the VU1 work on the GPU. One constant block
// for every kind; nat[31] = GS XYOFFSET in pixels (xy), Z format scale (z), filled by the renderer.
cbuffer Native : register(b1)
{
    float4 nat[32];
};
// VcsWorld: 0-3 GS window matrix rows (scale / offset folded in, VU data 28-31, 42, 43), 4-6 texture matrix rows * 1/255
//   (44-46), 7-9 prelit colour scale / offset / clamp (0x9c-0x9e), 10 fog (x on, y bias, z scale per w; 53),
//   11-14 clip-test matrix rows, folded (24-27)
// VcsLit: 0-3 GS window matrix (28-31), 4-6 texture matrix * 1/255, 7 fog, 8-11 clip-test matrix (24-27),
//   12-14 light direction rows (lanes = lights), 15-18 light colours * material, 19 ambient * material, 20 clamp,
//   21.x material alpha

// XYZF2 / STQ / clip planes from the GS window position S and the clip-test position C (shared by the native kinds)
void nativePosition(float4 S, float4 C, float3 st, inout VSOut o)
{
    const float q = 1.0 / S.w;
    const float3 s = S.xyz * q;
    // XYZF2 from FTOI4: X / Y in 12.4 fixed point, Z the integer part
    const float2 xy = trunc(s.xy * 16.0) / 16.0 - nat[31].xy;
    const float z = floor(trunc(s.z * 16.0) / 16.0);
    const float depth = min(z * nat[31].z, 1.0);
    const float2 p = (xy + rtOrigin.z) / targetRtFix.xy;
    o.pos = float4((p.x * 2.0 - 1.0) * S.w, (1.0 - p.y * 2.0) * S.w, depth * S.w, S.w);
    o.depth = depth;
    o.clip = float2(C.z + C.w, C.w - C.z); // the PS2 clip test's near / far planes
    o.stq = st * q;
#if VCS_POINT_SIZE
    o.psize = 1.0;
#endif
}

float nativeFog(float4 fog, float w)
{
    float f = 0.0;
    if (fog.x > 0.5)
        f = clamp(fog.z * w + fog.y, 0.0, 255.0);
    return floor(trunc(f * 16.0) / 16.0) / 255.0;
}

struct WorldIn
{
    float3 pos : POSITION;  // VU ITOF0 of the unpacked V3-16 position
    float3 uv : TEXCOORD0;  // ITOF0 of the V2-8 texture coordinate qword (x, y, z lanes)
    uint col : COLOR0;      // the V4-5 colour's expanded bytes
};

// VCS prelit world (VU1 0x0030 with stages 0x0da / 0x4e0 / 0x2b6): see docs/game-internals.md
VSOut vs_world(WorldIn i)
{
    VSOut o = (VSOut)0;
    const float4 S = nat[0] * i.pos.x + nat[1] * i.pos.y + nat[2] * i.pos.z + nat[3];
    const float4 C = nat[11] * i.pos.x + nat[12] * i.pos.y + nat[13] * i.pos.z + nat[14];
    nativePosition(S, C, nat[4].xyz * i.uv.x + nat[5].xyz * i.uv.y + nat[6].xyz * i.uv.z, o);
    const float4 c = float4(i.col & 0xFF, (i.col >> 8) & 0xFF, (i.col >> 16) & 0xFF, i.col >> 24);
    o.col = trunc(min(nat[8] + nat[7] * c, nat[9])) / 255.0;
    o.colFlat = o.col;
    o.fog = nativeFog(nat[10], S.w);
    return o;
}

struct LitIn
{
    float3 pos : POSITION;   // skinned position (the VU's stage 0x5a5 output)
    float3 uv : TEXCOORD0;   // ITOF0 of the V2-8 texture coordinate qword
    float3 nrm : NORMAL;     // skinned normal
};

// VCS lit / skinned models (VU1 0x0030 with stages 0x5a5 / 0x0da / 0x4ff / 0x2b6): see docs/game-internals.md
VSOut vs_lit(LitIn i)
{
    VSOut o = (VSOut)0;
    const float4 S = nat[0] * i.pos.x + nat[1] * i.pos.y + nat[2] * i.pos.z + nat[3];
    const float4 C = nat[8] * i.pos.x + nat[9] * i.pos.y + nat[10] * i.pos.z + nat[11];
    nativePosition(S, C, nat[4].xyz * i.uv.x + nat[5].xyz * i.uv.y + nat[6].xyz * i.uv.z, o);
    const float4 d = max(nat[12] * i.nrm.x + nat[13] * i.nrm.y + nat[14] * i.nrm.z, 0.0);
    const float4 c = trunc(min(nat[20], nat[15] * d.x + nat[16] * d.y + nat[17] * d.z + nat[18] * d.w + nat[19]));
    o.col = float4(c.rgb, nat[21].x) / 255.0;
    o.colFlat = o.col;
    o.fog = nativeFog(nat[7], S.w);
    return o;
}

Texture2D<float4> tex : register(t0);
SamplerState hwSampler : register(s0); // anisotropic filtering (linearIipFgeAte.x == 2); the gather path's wrapping (3)

int wrapc(int c, int size, int mode, int mn, int mx)
{
    int r = (c & mn) | mx;                       // REGION_REPEAT
    // REPEAT. GS sizes are powers of two: a mask, the same result as the modulo for every c; native effect buffers need
    // not be. The modulo is two integer divisions per coordinate and tap (~2 ms of the helicopter's dust at 3x,
    // docs/PERFORMANCE.md section 15)
    [branch] if (mode == 0)
    {
        [branch] if ((size & (size - 1)) == 0) r = c & (size - 1);
        else r = ((c % size) + size) % size;
    }
    else if (mode == 1) r = clamp(c, 0, size - 1); // CLAMP
    else if (mode == 2) r = clamp(c, mn, mx);    // REGION_CLAMP
    return r;
}

// the render target read: its pixels per PS2 pixel (x, y)
float2 rtScale2()
{
    return float2(targetRtFix.z, rtOrigin.w);
}

float4 fetchTexel(int2 t)
{
    t.x = wrapc(t.x, texSizeWrap.x, texSizeWrap.z, region.x, region.y);
    t.y = wrapc(t.y, texSizeWrap.y, texSizeWrap.w, region.z, region.w);
    int2 at = t;
    if (atstArefAfailRt.w == 1)
        at = int2((float2(t) + rtOrigin.xy + 0.5) * rtScale2());
    return tex.Load(int3(at, 0)) * 255.0;
}

// A render target read 1:1 (a copy of the picture, texture texel = target pixel; atstArefAfailRt.w == 2): sampled at the
// target's own resolution instead of once per PS2 texel, so a copy keeps the internal resolution. The wrap / clamp
// still works on PS2 texels (a clamped coordinate takes the nearest sample inside the allowed texel). At scale 1 this
// fetches the same texels as fetchTexel.
float4 fetchRtFull(int2 c)
{
    const float2 s = rtScale2();
    const int2 t = int2(floor((float2(c) + 0.5) / s - rtOrigin.xy));
    int2 w;
    w.x = wrapc(t.x, texSizeWrap.x, texSizeWrap.z, region.x, region.y);
    w.y = wrapc(t.y, texSizeWrap.y, texSizeWrap.w, region.z, region.w);
    // the target pixels of texel w (non-integer scales: the native frame)
    const int2 lo = int2(ceil((float2(w) + rtOrigin.xy) * s - 0.5));
    const int2 hi = int2(ceil((float2(w) + rtOrigin.xy + 1.0) * s - 0.5)) - 1;
    const int2 at = clamp(c, lo, max(lo, hi));
    return tex.Load(int3(at, 0)) * 255.0;
}

float4 sampleRtFull(float2 uv)
{
    const float2 h = (uv + rtOrigin.xy) * rtScale2(); // target texels
    [branch] if (linearIipFgeAte.x == 0)
        return fetchRtFull(int2(floor(h)));
    const float2 p = h - 0.5;
    const int2 i = int2(floor(p));
    const float2 f = p - float2(i);
    const float4 c00 = fetchRtFull(i), c10 = fetchRtFull(i + int2(1, 0));
    const float4 c01 = fetchRtFull(i + int2(0, 1)), c11 = fetchRtFull(i + int2(1, 1));
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

static bool g_gatherMismatch = false; // PS2X_HW_GATHER=verify (sampleTex mode 4)

// The GS's bilinear (its texels, its weights) with the 2x2 texels fetched by Gather (linearIipFgeAte.x 3 / 4): a
// power-of-two texture with plain REPEAT / CLAMP wrapping, bound with a nearest sampler of the same wrapping (gs_hw.cpp
// m_gatherSampler). The top-left texel is wrapped / clamped here, so the gather point is a texel corner inside the
// texture, where the hardware's footprint is exact; the right / bottom neighbour wraps or clamps in the sampler. The
// same values as fetchTexel's four loads, without their per-tap wrap arithmetic (the helicopter's dust: ~60 screens of
// textured overdraw a frame, docs/game-internals.md 6j).
float4 sampleGather(float2 uv)
{
    const float2 p = uv - 0.5;
    const int2 i = int2(floor(p));
    const float2 f = p - floor(p);
    const int2 size = texSizeWrap.xy;
    int2 w;
    w.x = texSizeWrap.z == 0 ? (i.x & (size.x - 1)) : clamp(i.x, -1, size.x - 1);
    w.y = texSizeWrap.w == 0 ? (i.y & (size.y - 1)) : clamp(i.y, -1, size.y - 1);
    const float2 at = (float2(w) + 1.0) / float2(size);
    // Gather order: x (u0, v1), y (u1, v1), z (u1, v0), w (u0, v0)
    const float4 gr = tex.GatherRed(hwSampler, at), gg = tex.GatherGreen(hwSampler, at);
    const float4 gb = tex.GatherBlue(hwSampler, at), ga = tex.GatherAlpha(hwSampler, at);
    const float4 c00 = float4(gr.w, gg.w, gb.w, ga.w) * 255.0, c10 = float4(gr.z, gg.z, gb.z, ga.z) * 255.0;
    const float4 c01 = float4(gr.x, gg.x, gb.x, ga.x) * 255.0, c11 = float4(gr.y, gg.y, gb.y, ga.y) * 255.0;
#if SAMPLE_MODE == 0
    // mode 4 (PS2X_HW_GATHER=verify, the full shader): the four loads as well; a texel that differs paints the pixel magenta
    [branch] if (linearIipFgeAte.x == 4)
        g_gatherMismatch = any(c00 != fetchTexel(i)) || any(c10 != fetchTexel(i + int2(1, 0))) ||
                           any(c01 != fetchTexel(i + int2(0, 1))) || any(c11 != fetchTexel(i + int2(1, 1)));
#endif
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

// the GS's bilinear by four loads (the wrap worked out per tap: region modes, render targets read per PS2 texel)
float4 sampleBilinear(float2 uv)
{
    const float2 p = uv - 0.5;
    const int2 i = int2(floor(p));
    const float2 f = p - float2(i);
    const float4 c00 = fetchTexel(i), c10 = fetchTexel(i + int2(1, 0));
    const float4 c01 = fetchTexel(i + int2(0, 1)), c11 = fetchTexel(i + int2(1, 1));
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

// A filtered read of a render target (atstArefAfailRt.w == 3): the reflection map's copy of the frame with "Car
// reflections: Smooth" (gs_hw.cpp gsHwSetTargetFilter). Instead of the GS's four taps out of the ~5 x 3.5 frame pixels
// a map texel stands for, a tent filter over the texel's footprint and its neighbours' (half-width filterSize.xy,
// source texels) at the source's own resolution: a car panel's reflection, one map texel, follows the picture smoothly
// as the camera moves instead of jumping with whatever single pixel lands on the tap (docs/game-internals.md 6g). At
// most 16 taps per axis (every pixel up to ~1440p, a stride above).
// Only the target pixels that are ever read get the filter: the paint reads the map one target pixel per PS2 texel
// (fetchTexel: the pixel at the texel's centre), so a map drawn above 1x has ~16k such pixels of its 100k+; the others
// take the GS's four taps (filterDest.xy: the target's own scale). Filtering all of them cost ~1.1 ms per copy at 4x3
// (GTX 1080 Ti), this ~0.2 ms (the GS's own read: 0.04).
static float2 g_pixel; // SV_Position of the pixel being shaded (ps_main)

float4 sampleRtFiltered(float2 uv)
{
    const float2 ds = max(filterDest.xy, 1.0);
    const float2 P = floor(g_pixel);
    const float2 t = floor((P + 0.5) / ds); // the PS2 texel this target pixel is in
    [branch] if (any(floor((t + 0.5) * ds) != P))
        return sampleBilinear(uv); // not the pixel a texel read takes
    const float2 s = rtScale2();
    const float2 halfSize = max(filterSize.xy, 0.5);
    uint tw, th;
    tex.GetDimensions(tw, th);
    const int2 maxPx = min(int2(tw, th), int2(ceil(filterSize.zw * s))) - 1;
    const int2 p0 = clamp(int2(ceil((uv - halfSize + rtOrigin.xy) * s - 0.5)), int2(0, 0), maxPx);
    const int2 p1 = clamp(int2(floor((uv + halfSize + rtOrigin.xy) * s - 0.5)), p0, maxPx);
    const int2 step = max(int2(1, 1), (p1 - p0 + 16) / 16);
    float4 sum = 0.0;
    float weights = 0.0;
    [loop] for (int y = p0.y; y <= p1.y; y += step.y)
    {
        const float wy = max(0.0, 1.0 - abs((float(y) + 0.5) / s.y - rtOrigin.y - uv.y) / halfSize.y);
        [loop] for (int x = p0.x; x <= p1.x; x += step.x)
        {
            const float w = wy * max(0.0, 1.0 - abs((float(x) + 0.5) / s.x - rtOrigin.x - uv.x) / halfSize.x);
            sum += tex.Load(int3(x, y, 0)) * w;
            weights += w;
        }
    }
    return weights > 0.0 ? sum * (255.0 / weights) : fetchTexel(int2(floor(uv)));
}

float4 sampleTex(float2 uv)
{
#if SAMPLE_MODE == 2
    return fetchTexel(int2(floor(uv)));
#elif SAMPLE_MODE == 3
    return sampleBilinear(uv);
#elif SAMPLE_MODE == 4
    return tex.Sample(hwSampler, uv / float2(texSizeWrap.xy)) * 255.0;
#elif SAMPLE_MODE == 5
    return sampleGather(uv);
#elif SAMPLE_MODE == 6
    return sampleRtFull(uv);
#else
    float4 r;
    [branch] if (atstArefAfailRt.w == 2)
    {
        r = sampleRtFull(uv);
    }
    else if (atstArefAfailRt.w == 3)
    {
        r = sampleRtFiltered(uv); // only the full shader (SAMPLE_MODE 0) has it: drawSampleMode picks that one
    }
    else if (linearIipFgeAte.x == 2)
    {
        // a game texture with plain wrapping, sampled by the hardware (trilinear, anisotropic); the option
        r = tex.Sample(hwSampler, uv / float2(texSizeWrap.xy)) * 255.0;
    }
    else if (linearIipFgeAte.x >= 3)
    {
        r = sampleGather(uv);
    }
    else if (linearIipFgeAte.x == 0)
    {
        r = fetchTexel(int2(floor(uv)));
    }
    else
    {
        r = sampleBilinear(uv);
    }
    return r;
#endif
}

#if FAST
// ---- ps_fast ----------------------------------------------------------------------------------------------------------
// ps_main asks its constants what to do for every pixel: ~20 branches and selects, and the wrap worked out per tap - 2.3 ms
// per screen of 2304x1536 on an Apple M1. Here the CPU has turned the same state into factors, so a pixel is one run of
// multiply-adds without a branch: 0.3 - 0.45 ms. Every step gives the same number as ps_main's, not nearly the same
// (tools/shader_exact.py tries them):
//   - x / 128 is x * 2^-7, and texture * (vertex / 128) rounds once, where (texture * vertex) / 128 does
//   - floor(n / 255) is floor((n + 0.5) * (1 / 255)) for the whole numbers up to 255 * 255
//   - c mod size is c - size * floor((c + 0.5) * (1 / size)) for whole c
//   - the four texels and the order of the lerps between them are the same
// States without factors (TFX HIGHLIGHT, REGION_REPEAT, a filtered copy, ...) take ps_main: gs_hw.cpp fastDraw.
// PS2X_HW_COMPARE compares the two pixel by pixel.

// Metal divides exactly as asked (its fast math is off), a dozen instructions a time. The same quotients, correctly
// rounded, from a reciprocal and one correction step
#if VCS_MSL
float4 over255(float4 v)
{
    const float4 q = v * (1.0 / 255.0);
    return mad(mad(-q, 255.0, v), 1.0 / 255.0, q);
}
float2 over(float2 a, float b)
{
    const float r = 1.0 / b;
    const float2 q = a * r;
    return mad(mad(-q, b, a), r, q);
}
float2 overScale(float2 a) // a / fastUv.zw
{
    const float2 q = a * fastRead.xy;
    return mad(mad(-q, fastUv.zw, a), fastRead.xy, q);
}
#else
float4 over255(float4 v)
{
    return v / 255.0;
}
float2 over(float2 a, float b)
{
    return a / b;
}
float2 overScale(float2 a)
{
    return a / fastUv.zw;
}
#endif

float2 fastWrap(float2 c)
{
    return clamp(c - fastSize.xy * floor((c + 0.5) * fastSize.zw), fastRange.xy, fastRange.zw);
}

float4 fastLoad(float2 t)
{
    return tex.Load(int3(int2(t), 0)) * 255.0;
}

float4 fastBilinear(float2 a, float2 b, float2 f)
{
    const float4 c00 = fastLoad(a), c10 = fastLoad(float2(b.x, a.y));
    const float4 c01 = fastLoad(float2(a.x, b.y)), c11 = fastLoad(b);
    return lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
}

// the pixel a 1:1 read takes for target pixel c (fetchRtFull): itself, but for the ones beyond the texture's edge
float2 fastEdge(float2 c)
{
#if ANY_SCALE
    const float2 w = fastWrap(floor(overScale(c + 0.5) - fastUv.xy)) + fastUv.xy;
    const float2 lo = ceil(w * fastUv.zw - 0.5);
    return clamp(c, lo, max(lo, ceil((w + 1.0) * fastUv.zw - 0.5) - 1.0));
#else
    return c < fastSize.xy ? fastRange.xy : (c > fastSize.zw ? fastRange.zw : c);
#endif
}

#if SAMPLE_MODE == 8
// The reflection map's filtered copy, sampleRtFiltered for the one target pixel per map texel that is ever read. Drawn
// with the map's other pixels, that filter - up to 256 reads - held up every pixel shaded in a group with one of them: an
// M1 shades 32 at a time, so all of them waited, 4.0 ms a frame at 3x and 10.6 at 4x. Now a pass of its own at one pixel
// per texel, the same sums:
//   ps_coordinate   the copy's texture coordinate at each target pixel, as the hardware interpolates it, into two float
//                   textures: only when the copy's geometry changes (a new resolution)
//   ps_fast here    pixel t of a target of the map's own size: the filter for the target pixel texel t is read at
//   ps_spread       those into the map, over the GS's four taps all its pixels get first (as before)
Texture2D<float> coordinateU : register(t1);
Texture2D<float> coordinateV : register(t2);

float4 fastWeights(int4 x, int last, float wy, float u, float scale, float halfSize)
{
    const float4 w = wy * max(0.0, 1.0 - abs((float4(x) + 0.5) / scale - rtOrigin.x - u) / halfSize);
    return x <= last ? w : 0.0;
}

float4x4 fastFour(int4 x, int y)
{
    return float4x4(tex.Load(int3(x.x, y, 0)), tex.Load(int3(x.y, y, 0)), tex.Load(int3(x.z, y, 0)), tex.Load(int3(x.w, y, 0)));
}

float4 fastFiltered(float2 texel)
{
    const int3 P = int3(int2(floor((floor(texel) + 0.5) * max(filterDest.xy, 1.0))), 0);
    const float2 uv = float2(coordinateU.Load(P), coordinateV.Load(P));
    const float2 s = rtScale2();
    const float2 halfSize = max(filterSize.xy, 0.5);
    uint tw, th;
    tex.GetDimensions(tw, th);
    const int2 maxPx = min(int2(tw, th), int2(ceil(filterSize.zw * s))) - 1;
    const int2 p0 = clamp(int2(ceil((uv - halfSize + rtOrigin.xy) * s - 0.5)), int2(0, 0), maxPx);
    const int2 p1 = clamp(int2(floor((uv + halfSize + rtOrigin.xy) * s - 0.5)), p0, maxPx);
    const int2 step = max(int2(1, 1), (p1 - p0 + 16) / 16);
    float4 sum = 0.0;
    float weights = 0.0;
    // a row at a time: its reads at once (at most 16, by the step; those past its end weigh nothing) instead of each after
    // the one before it, then added in sampleRtFiltered's order - the sum rounds as it does there. M1: 0.75 -> 0.49 ms a
    // copy at 3x, 1.55 -> 0.61 at 4x
    const int4 xa = p0.x + step.x * int4(0, 1, 2, 3), xb = xa + step.x * 4, xc = xb + step.x * 4, xd = xc + step.x * 4;
    [loop] for (int y = p0.y; y <= p1.y; y += step.y)
    {
        const float wy = max(0.0, 1.0 - abs((float(y) + 0.5) / s.y - rtOrigin.y - uv.y) / halfSize.y);
        const float4 wa = fastWeights(xa, p1.x, wy, uv.x, s.x, halfSize.x), wb = fastWeights(xb, p1.x, wy, uv.x, s.x, halfSize.x);
        const float4 wc = fastWeights(xc, p1.x, wy, uv.x, s.x, halfSize.x), wd = fastWeights(xd, p1.x, wy, uv.x, s.x, halfSize.x);
        const float4x4 ta = fastFour(min(xa, p1.x), y), tb = fastFour(min(xb, p1.x), y);
        const float4x4 tc = fastFour(min(xc, p1.x), y), td = fastFour(min(xd, p1.x), y);
        sum += ta[0] * wa.x; weights += wa.x;
        sum += ta[1] * wa.y; weights += wa.y;
        sum += ta[2] * wa.z; weights += wa.z;
        sum += ta[3] * wa.w; weights += wa.w;
        sum += tb[0] * wb.x; weights += wb.x;
        sum += tb[1] * wb.y; weights += wb.y;
        sum += tb[2] * wb.z; weights += wb.z;
        sum += tb[3] * wb.w; weights += wb.w;
        sum += tc[0] * wc.x; weights += wc.x;
        sum += tc[1] * wc.y; weights += wc.y;
        sum += tc[2] * wc.z; weights += wc.z;
        sum += tc[3] * wc.w; weights += wc.w;
        sum += td[0] * wd.x; weights += wd.x;
        sum += td[1] * wd.y; weights += wd.y;
        sum += td[2] * wd.z; weights += wd.z;
        sum += td[3] * wd.w; weights += wd.w;
    }
    return weights > 0.0 ? sum * (255.0 / weights) : fetchTexel(int2(floor(uv)));
}
#endif

float ps_coordinate(VSOut i) : SV_Target0
{
#if COORDINATE == 1
    return i.stq.y;
#else
    return i.stq.x;
#endif
}

float4 ps_spread(VSOut i) : SV_Target0
{
    const float2 ds = max(filterDest.xy, 1.0);
    const float2 P = floor(i.pos.xy);
    const float2 t = floor((P + 0.5) / ds);
    if (any(floor((t + 0.5) * ds) != P))
        discard; // no texel is read at this pixel
    return tex.Load(int3(int2(t), 0));
}

float4 fastTexture(VSOut i)
{
#if SAMPLE_MODE == 8
    return fastFiltered(i.pos.xy);
#elif SAMPLE_MODE >= 6
    const float2 h = (i.stq.xy + fastUv.xy) * fastUv.zw; // FST only
#if SAMPLE_MODE == 7
    return fastLoad(fastEdge(floor(h)));
#else
    const float2 p = h - 0.5, n = floor(p);
    return fastBilinear(fastEdge(n), fastEdge(n + 1.0), p - n);
#endif
#else
#if SCREEN
    const float2 uv = i.stq.xy;
#else
#if SAMPLE_MODE == 4
    // the plain division: the mip level comes from the pixels around too, and one outside the triangle can have any Q
    const float2 uv = (i.stq.xy / (fastUv.z != 0.0 ? 1.0 : i.stq.z)) * fastUv.xy;
#else
    const float2 uv = over(i.stq.xy, fastUv.z != 0.0 ? 1.0 : i.stq.z) * fastUv.xy;
#endif
#endif
#if SAMPLE_MODE == 4
    return tex.Sample(hwSampler, uv) * 255.0;
#elif SAMPLE_MODE == 2
    return fastLoad((fastWrap(floor(uv)) + fastRead.xy) * fastRead.zw);
#elif SAMPLE_MODE == 3
    const float2 p = uv - 0.5, n = floor(p);
    return fastBilinear((fastWrap(n) + fastRead.xy) * fastRead.zw, (fastWrap(n + 1.0) + fastRead.xy) * fastRead.zw, p - n);
#else // 5: the gather point is the corner the four texels share, half a texel from where another four would be taken
    const float2 p = uv - 0.5, n = floor(p), f = p - n;
#if PLAIN
    const float2 at = (n + 1.0) * fastRead.zw;
#else
    const float2 at = (n - fastSize.xy * floor((n + 0.5) * fastSize.zw) + 1.0) * fastRead.zw;
#endif
    const float4 gr = tex.GatherRed(hwSampler, at) * 255.0, gg = tex.GatherGreen(hwSampler, at) * 255.0;
    const float4 gb = tex.GatherBlue(hwSampler, at) * 255.0;
#if TEXTURE_ALPHA
    const float4 ga = tex.GatherAlpha(hwSampler, at) * 255.0;
#else
    const float4 ga = 0.0;
#endif
    // x (u0, v1), y (u1, v1), z (u1, v0), w (u0, v0)
    return lerp(lerp(float4(gr.w, gg.w, gb.w, ga.w), float4(gr.z, gg.z, gb.z, ga.z), f.x),
                lerp(float4(gr.x, gg.x, gb.x, ga.x), float4(gr.y, gg.y, gb.y, ga.y), f.x), f.y);
#endif
#endif
}
#endif

struct PSOut
{
    float4 color : SV_Target0;
#if DUAL_SOURCE
    float4 blend : SV_Target1;
#endif
#if SHADER_DEPTH
    float depth : SV_Depth;
#endif
};

PSOut ps_main(VSOut i)
{
    PSOut o;
    g_pixel = i.pos.xy;
    // GS Z is Z24/Z32 / 2^n: written directly (going through GL's NDC rounded near values and collapsed far ones; with
    // D3D / Vulkan's 0..1 depth the rasterised value is the same: SHADER_DEPTH 0)
#if SHADER_DEPTH
    o.depth = i.depth;
#endif
    const float4 vc = floor((linearIipFgeAte.y == 1 ? i.col : i.colFlat) * 255.0 + 0.5);
    float4 c = vc;
#if SAMPLE_MODE != 1
    if (tmeTfxTccFst.x == 1)
    {
        const float2 uv = (tmeTfxTccFst.w == 1) ? i.stq.xy : (i.stq.xy / i.stq.z) * float2(texSizeWrap.xy);
        const float4 t = sampleTex(uv);
        const int tfx = tmeTfxTccFst.y;
        const bool tcc = tmeTfxTccFst.z == 1;
        if (tfx == 0) { c.rgb = t.rgb * vc.rgb / 128.0; c.a = tcc ? t.a * vc.a / 128.0 : vc.a; }
        else if (tfx == 1) { c.rgb = t.rgb; c.a = tcc ? t.a : vc.a; }
        else if (tfx == 2) { c.rgb = t.rgb * vc.rgb / 128.0 + vc.a; c.a = tcc ? t.a + vc.a : vc.a; }
        else { c.rgb = t.rgb * vc.rgb / 128.0 + vc.a; c.a = tcc ? t.a : vc.a; }
    }
#endif
    c = clamp(floor(c), 0.0, 255.0);
    if (linearIipFgeAte.z == 1)
    {
        const float f = floor(i.fog * 255.0 + 0.5);
        c.rgb = floor((c.rgb * f + fogColor.rgb * (255.0 - f)) / 255.0);
    }
    bool passed = true;
    if (linearIipFgeAte.w == 1)
    {
        const float a = c.a, r = float(atstArefAfailRt.y);
        const int atst = atstArefAfailRt.x;
        if (atst == 0) passed = false;
        else if (atst == 2) passed = a < r;
        else if (atst == 3) passed = a <= r;
        else if (atst == 4) passed = a == r;
        else if (atst == 5) passed = a >= r;
        else if (atst == 6) passed = a > r;
        else if (atst == 7) passed = a != r;
    }
    if (atstArefAfailRt.z == 0 && !passed) discard;
    if (atstArefAfailRt.z == 1 && passed) discard;
    const int bc = blendCPremul.x;
    const float cf = (bc == 0) ? c.a / 128.0 : ((bc == 2) ? targetRtFix.w / 128.0 : 1.0);
    float3 rgb = c.rgb;
    if (blendCPremul.y == 1) rgb *= cf;
    else if (blendCPremul.y == 2) rgb *= (1.0 + cf);
    o.color = float4(rgb / 255.0, c.a / 255.0);
    if (g_gatherMismatch)
        o.color = float4(1.0, 0.0, 1.0, 1.0);
#if DUAL_SOURCE
    o.blend = min(cf, 1.0).xxxx;
#endif
    return o;
}

#if FAST
PSOut ps_fast(VSOut i)
{
    PSOut o;
#if SCREEN
    // the vertices' one colour is in the factors (gs_hw.cpp fastScreen): fastColour what the texture is multiplied by, and
    // the alpha to write; fastBlend.x what the blend multiplies the colour by, .y its C
#if PLAIN
    const float3 c = floor(fastTexture(i).rgb * fastColour.rgb) * fastBlend.x; // factors up to 1: no more than 255
#else
    const float3 c = min(floor(fastTexture(i).rgb * fastColour.rgb), 255.0) * fastBlend.x;
#endif
    o.color = float4(over255(c.rgbr).rgb, fastColour.w);
#if DUAL_SOURCE
    o.blend = fastBlend.yyyy;
#endif
#else
    // flat primitives have one colour on every vertex (native ones with IIP 0 take ps_main)
    const float4 vc = floor(i.col * 255.0 + 0.5);
#if SAMPLE_MODE != 1
    const float4 t = fastTexture(i);
    float4 c;
    c.rgb = t.rgb * (fastColour.x + vc.rgb * fastColour.y);
#if TEXTURE_ALPHA
    c.a = t.a * (fastColour.z + vc.a * fastColour.w) + vc.a * fastTest.w;
#else
    c.a = vc.a;
#endif
    c = floor(c);
#else
    float4 c = vc;
#endif
    c = clamp(c, 0.0, 255.0); // a native draw's vertex colour comes from its shader
    const float f = fastFog.w != 0.0 ? floor(i.fog * 255.0 + 0.5) : 255.0; // 255, no fog: the colour as it is
    c.rgb = floor(((c.rgb - fogColor.rgb) * f + fastFog.rgb) * (1.0 / 255.0));
#if ALPHA_TEST
    if ((c.a < fastTest.x || c.a > fastTest.y) != (fastTest.z != 0.0))
        discard;
#endif
#if BLENDED
    const float cf = c.a * fastBlend.x + fastBlend.y;
    o.color = over255(float4(c.rgb * (fastBlend.z + cf * fastBlend.w), c.a));
#else
    o.color = c * (1.0 / 255.0); // whole numbers: the target's nearest step is theirs, whatever the last bit
#endif
#if DUAL_SOURCE
    o.blend = min(cf, 1.0).xxxx;
#endif
#endif
    return o;
}
#endif
