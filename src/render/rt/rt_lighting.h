// Ray-traced lighting (docs/RAY_TRACED_LIGHTING.md): an option that lights the 3D scene with rays against the scene's
// triangles - sun / moon shadows and sky occlusion - instead of (Full) or on top of (Shadows & sky) the game's baked
// vertex lighting. Software ray tracing in compute shaders (no ray-tracing hardware): BVHs built on the CPU
// (rt_bvh.h), traced by render/shaders/rt.hlsl.
//
// How a frame goes (the HW GS renderer, gs_hw.cpp, drives it):
//  1. The GS stage records, with each native draw of the frame, its world matrix and mesh (GSNativeDraw::world), and
//     geometry drawn some other way (GSRasterBackend::SubmitRtGeometry): the instances.
//  2. Where the frame's 3D ends (the first draw reading the scene target: the frame copy, bloom), the renderer replays
//     the scene target's depth-writing native draws into a G-buffer (albedo, baked light + fog, normal, depth) with the
//     same vertex shaders and texturing (gs_draw.hlsl GBUFFER=1).
//  3. relight(): the instances' BVHs, rays from the scene's depth (sun, sky; Full: the lamps and a bounce), a
//     temporal + spatial filter, and a composite into the scene target that changes only the lighting of the 3D pixels.
// Off: none of it runs and nothing is recorded (the frame is the authentic one, bit for bit).
#pragma once

#include "rhi/rhi.h"

#include <cstdint>
#include <memory>
#include <vector>

namespace rtl
{
    enum Mode : int
    {
        ModeOff = 0,
        ModeShadowsSky = 1, // the game's own lighting, with ray-traced sun shadows and sky occlusion over it
        ModeFull = 2,       // the lighting replaced: sun / moon and sky from the game's light colours, ray traced
    };
    enum Quality : int
    {
        QualityLow = 0,
        QualityMedium = 1,
        QualityHigh = 2,
        QualityUltra = 3,
    };

    // The settings (any thread; render/rt/rt_lighting.cpp keeps them in atomics)
    void setMode(int mode);
    int mode();
    void setQuality(int quality);
    int quality();
    void setOriginalLight(int percent); // Full: how much of the game's own lighting stays (night windows, lamps)
    float reach();                      // the rays' radius at this quality (metres)
    int originalLight();
    // 0 off; 1 sun visibility, 2 sky visibility, 3 normals, 4 albedo, 5 baked light, 6 G-buffer coverage, 7 the lamps'
    // light, 8 the bounce (VCS_RT_DEBUG)
    void setDebugView(int view);
    int debugView();
    // parts left out, for measuring (VCS_RT_ABLATE): 1 the lamps' shadow rays, 2 the bounce hit's sun ray, 4 the bounce
    // hit's lamps, 8 the bounce, 16 a quarter of the bounce rays (one pixel of each 8 x 8 a frame), 32 the alpha masks
    // (all solid), 64 the drawn world (only the world feed's packets: checking it, game/vcs_rt_world.h)
    void setAblate(int mask);
    int ablate();
    // the camera position the last relight worked out (the game's world coordinates as the draws give them)
    void lastCamera(float out[3]);
    // The scene the game shows changed (another area: an interior, outdoors): what the rays kept from before - static
    // objects, street lamps - goes at the next frame (any thread)
    void dropKept();
    // A mesh of something that moves (the Ferris wheel, its cabins, a door: game/vcs_rt_world.cpp sees its matrix change),
    // drawn this frame with its translation about `pos`: a world draw of it there is a moving thing for the rays (placed
    // anew each frame), not a piece of the still world kept by them (any thread)
    struct MovingMesh
    {
        uint64_t key;
        float pos[3];
    };
    void noteMoving(const MovingMesh *meshes, size_t count);
    // The game's objects within reach (its object pool: palms, lamp posts, benches - entities, not the world's lists),
    // the whole list each game frame (any thread). A model the game has drawn once is learned - its meshes and where they
    // sit against the entity's matrix - and every object of that model is then placed for the rays, drawn or not.
    struct Entity
    {
        uint32_t index;  // its slot in the pool (another matrix there: it moved, or another object took the slot)
        uint32_t model;  // its model index
        float matrix[12]; // rows: right, forward, up, position (the map's coordinates)
    };
    void noteEntities(const Entity *entities, size_t count);
    // (rig `rtprobe`) at the next frame, a sun ray from `at` through the static objects on the CPU: the hits to the log
    void probeSun(const float at[3]);
    // false when the renderer can't (no compute on this device): the settings menu locks the option
    bool supported();
    // The GS stage records ray-tracing data (instances, RT-only geometry) while this is true
    inline bool recording() { return mode() != ModeOff && supported(); }

    // A draw whose texture's alpha cuts holes in it (an alpha test - fences, leaves - or alpha blending): the rays see
    // its holes. The texture's alpha becomes a mask (once per texture and test); the triangles carry where they are on it.
    struct Cutout
    {
        uint64_t texKey = 0;             // the renderer's texture (0: none - the draw is solid for the rays)
        rhi::Texture *texture = nullptr; // ... itself (RGBA8, the GS's alpha: 128 = opaque)
        float uvRows[9] = {};            // the vertex program's texture rows (STQ = uv.x * r0 + uv.y * r1 + uv.z * r2)
        uint16_t texW = 0, texH = 0;     // the texture's size (texels)
        uint8_t test = 0;                // 0 alpha >= aref, 1 alpha > aref (the alpha test), 2 alpha >= 64 (blended)
        uint8_t aref = 0;
        bool fst = false;                // STQ are texels (no divide by Q)
        bool clampU = false, clampV = false;
    };

    // One piece of the scene for the rays: a mesh (by key; its positions came with meshCreated) or this frame's own
    // vertices (transient: skinned peds), a strip of drawCount vertices, placed by `world`
    struct Instance
    {
        uint64_t meshKey = 0;
        const uint8_t *vertices = nullptr; // transient: the frame's vertex bytes (position first, `stride` apart)
        uint32_t stride = 0;
        uint32_t drawCount = 0;
        uint32_t vertexCount = 0; // fed: the vertices at `vertices` (the packet's own bytes: the rays keep them)
        uint64_t source = 0;      // fed / drop: the piece of the game's list that gives it (a member stays while one does)
        float world[12] = {};
        bool persistent = false; // static world geometry: kept a while after it leaves the view (off-screen shadows)
        // rebuilt from the game's world list (not drawn: behind the camera, never in view; game/vcs_rt_world.cpp) - the
        // same mesh as a drawn one, so the two are one member of their object; its mask counts only until a draw's comes.
        // drop: no mesh - the static object at `world` goes (the game hid that entry)
        bool fed = false, drop = false;
        Cutout cutout;
    };

    struct Lights
    {
        bool valid = false;
        float dir[3] = {0.0f, 0.5f, 0.8f}; // towards the sun / moon (world, z up)
        float colour[3] = {};               // 0..255
        float ambient[3] = {};
    };

    // A light from the game's list (CPointLights::AddLight: street lamps, headlights, tail lights; game-internals.md 6p)
    struct PointLight
    {
        float pos[3] = {};    // the game's map coordinates
        float radius = 0.0f;  // its reach
        float colour[3] = {}; // 0..1 (the game's, with its time-cycle scale)
        float dir[3] = {};    // a spot's direction (headlights)
        uint32_t type = 0;    // the game's: 0 point, 1 directional (a headlight)
        uint32_t flags = 0;   // the game's last argument: 1 an object's light (street lamps), 0 a vehicle's
    };

    // The scene target of a frame and how its pixels map to the PS2's (gs_hw.cpp DrawConstants)
    struct FrameView
    {
        rhi::Texture *color = nullptr; // the scene target (may be multisampled)
        rhi::Texture *depth = nullptr; // its depth (D32F, sampled; the GS depth: larger is nearer, 0 nothing drawn)
        float targetPs2[2] = {};       // its size in PS2 pixels
        float pixelOffset = 0.5f;      // rtOrigin.z: geometry moved by this many PS2 pixels
        float xyOffset[2] = {};        // GS XYOFFSET in pixels (native constants 124 / 125)
        float zScale = 1.0f / 16777216.0f;
        // a reference draw for the camera: its window matrix (native constants 0-15) and world matrix
        float window[16] = {};
        float world[12] = {};
        bool haveCamera = false;
        // the G-buffer replay tested against the scene's own depth (GEQUAL, no writes: each pixel's visible surface
        // shaded once) - single-sampled scenes; a multisampled one has the replay's own depth (GBuffer::depth)
        bool replayOnSceneDepth = false;
        Lights lights;
        std::vector<Instance> instances;
        std::vector<PointLight> pointLights;
    };

    struct GBuffer
    {
        rhi::Texture *albedo = nullptr; // RGBA8: texture colour, a 1 lit surface / 0.5 unlit (decal, untextured)
        rhi::Texture *baked = nullptr;  // RGBA8: the vertex colour (the game's light) / 255, a the fog factor
        rhi::Texture *normal = nullptr; // RG16F: world normal, octahedral
        rhi::Texture *depth = nullptr;  // D32F sampled: the replay's own depth
    };

    // The replay's per-draw constants (gs_draw.hlsl cbuffer RtDraw, b2)
    struct ReplayConstants
    {
        float world[4][4]; // rows (xyz)
        float camera[4];   // camera position (xyz); w the depth bias (GS Z / 2^24 units) the replay draws with
    };

    class Lighting
    {
    public:
        virtual ~Lighting() = default;
        // null when the device has no compute (supported() turns false)
        static std::unique_ptr<Lighting> create(rhi::Device &device);

        // the renderer's mesh cache, mirrored (positions; the prelit world's colours - 32-byte vertices, the colour at
        // 24 - and the texture coordinates of native meshes, float3 at 12; CPU): main thread, as the meshes are made /
        // dropped
        virtual void meshCreated(uint64_t key, uint32_t stride, uint32_t count, const uint8_t *bytes) = 0;
        virtual void meshDeleted(uint64_t key) = 0;
        virtual size_t meshCount() const = 0;

        // Step 2's set-up: the camera from the view (false: no usable camera this frame - skip it), the G-buffer at the
        // target's size, the replay's constants for a draw
        virtual bool begin(FrameView &view) = 0;
        virtual GBuffer gbuffer() = 0;
        // Does this frame need the G-buffer's draws? Full does (albedo, baked light); Shadows & sky works from the
        // depth alone, so its replay is only cleared (unless a debug view shows it)
        virtual bool wantsReplay() const = 0;
        virtual ReplayConstants replayConstants(const float world[12], float depthBias) const = 0;
        // Is any of a mesh placed by `world` within the rays' reach this frame (after begin)? The replay skips the rest:
        // the composite leaves those pixels to the game's own lighting
        virtual bool replayWanted(uint64_t meshKey, const float world[12]) const = 0;
        // Step 3 (outside any pass; leaves none open)
        virtual void relight(FrameView &view) = 0;
    };
}
