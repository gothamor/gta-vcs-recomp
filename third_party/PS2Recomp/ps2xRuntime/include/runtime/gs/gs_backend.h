#pragma once

#include "runtime/gs/gs_types.h"

#include <cstdint>
#include <vector>

// [gta-recomp] A draw whose untransformed vertices a game's packet-level HLE handler supplies; the renderer runs
// the matching vertex program on the GPU (docs/NATIVE_RENDERER.md, stage 4+). The GS state is the frontend's current
// one, as for a primitive the VU would have kicked.
struct GSNativeDraw
{
    enum Kind : uint32_t
    {
        VcsWorld = 1, // render/shaders/gs_draw.hlsl vs_world: prelit world (float3 pos, float3 uv, uint rgba; 32 bytes)
        VcsLit = 2,   // vs_lit: skinned + lit models (float3 skinned pos, float3 uv, float3 normal, pad; 48 bytes)
        RtLights = 3, // [gta-recomp] SubmitRtGeometry only: the frame's lights, `vertexCount` GSRtLight at `vertices`
    };
    uint32_t kind = 0;
    bool transient = false;         // vertices change from draw to draw: sent with the frame, not cached
    uint64_t meshKey = 0;           // content hash of the vertex data
    const void *vertices = nullptr; // vertexCount * vertexStride bytes (read only when the mesh is not cached)
    uint32_t vertexStride = 0;
    uint32_t vertexCount = 0;
    uint32_t drawCount = 0;         // vertices drawn (a strip)
    float constants[124] = {};      // the vertex program's parameters (layout per kind, gs_draw.hlsl cbuffer Native)
    uint32_t constantCount = 0;
    // [gta-recomp] For the ray-traced lighting (docs/RAY_TRACED_LIGHTING.md), filled by the HLE handler, unused otherwise:
    // the object -> world matrix (row vectors: world = x * r0 + y * r1 + z * r2 + r3, xyz of each row; the vertices'
    // position scale / offset folded in as for the window matrix), and for lit models the game's light block in world
    // space (lightDir: the direction to light 0, the sun / moon; lightColour: its colour; ambient; 0..255 values)
    bool hasWorld = false;
    float world[12] = {};
    bool hasLights = false;
    float lightDir[3] = {}, lightColour[3] = {}, ambient[3] = {};
    // the ray-traced lighting's G-buffer replay only (a packet drawn another way: the C++ clipper's kicks): not drawn,
    // PRIM not written
    bool gbufferOnly = false;
    // the ray-traced lighting's scene only (a packet the VU would cull: out of view, so it still casts shadows): recorded
    // with its GS state, not drawn, not replayed, PRIM not written
    bool rtOnly = false;
    // [gta-recomp] SubmitRtGeometry: a world packet a game's handler rebuilt from the game's own world list - one the game
    // did not draw (behind the camera, never in view). Same mesh (key and vertex layout) as when it is drawn natively, so
    // the two are one; its texture named by the raster's guest address (0: none) and the vertex program's texture rows
    // (STQ = uv.x * r0 + uv.y * r1 + uv.z * r2), for the rays to see its holes. rtDrop: that piece's packets (meshKey /
    // drawCount; 0: all) leave the static object at `world` (an entry the game hid: a level of detail swapped). rtSource:
    // the piece of the list that gives it (two lists can give the same packet: it stays while one still does)
    bool rtFed = false, rtDrop = false;
    uint64_t rtSource = 0;
    uint32_t rtRaster = 0;
    uint16_t rtTexW = 0, rtTexH = 0;
    float rtUvRows[9] = {};
    bool rtClampU = false, rtClampV = false;
};

// [gta-recomp] A light for the ray-traced lighting (docs/RAY_TRACED_LIGHTING.md), as a game's light list has it
// (GSNativeDraw::RtLights)
struct GSRtLight
{
    float pos[3];    // world
    float radius;    // reach
    float colour[3]; // 0..1
    float dir[3];    // a spot light's direction, 0 for a point light
    uint32_t type;   // the game's light type
    uint32_t flags;  // the game's own (VCS: 1 an object's light - a street lamp)
};

class GSRasterBackend
{
public:
    virtual ~GSRasterBackend() = default;

    // [gta-recomp] Whether SubmitNative would take the draw - all it decides it on (the GS stage answers for it ahead,
    // runtime/ps2_render_worker.h)
    virtual bool AcceptsNative(const GSNativeDraw &draw) const
    {
        (void)draw;
        return false;
    }

    // [gta-recomp] false: not supported (the caller lets the VU run instead)
    virtual bool SubmitNative(const GSDrawState &state, const GSNativeDraw &draw)
    {
        (void)state;
        (void)draw;
        return false;
    }

    // [gta-recomp] Geometry only the ray-traced lighting sees (docs/RAY_TRACED_LIGHTING.md): a packet drawn some other
    // way (as GS primitives: env-mapped vehicles, clipped world packets) with its object-space positions (float3 at the
    // start of each vertex), strip length and world matrix (hasWorld). Nothing is drawn and no GS state changes.
    // kind RtLights: the frame's lights instead (GSRtLight).
    virtual void SubmitRtGeometry(const GSNativeDraw &draw)
    {
        (void)draw;
    }

    // [gta-recomp] count vertices of one triangle / strip / fan with the state they are drawn with (GS::submitPackedKick):
    // the primitives Submit would get one vertex kick at a time; kick[i] = 0 for a vertex with ADC (no primitive ends
    // there). false: not handled (the caller takes the per-vertex path).
    virtual bool SubmitPacked(const GSDrawState &state, const GSVertex *vertices, const uint8_t *kick, uint32_t count)
    {
        (void)state;
        (void)vertices;
        (void)kick;
        (void)count;
        return false;
    }

    virtual void Initialize(uint8_t *vram, uint32_t vramSize) = 0;
    virtual void Reset() = 0;

    virtual void Submit(const GSPrimitiveBatch &batch) = 0;
    virtual void LoadClut(const GSTex0Reg &tex0, const GSTexClutReg &texclut) = 0;

    virtual void BeginTransfer(const GSTransferCommand &command) = 0;
    virtual void UploadImage(const uint8_t *data, uint32_t sizeBytes) = 0;

    virtual void Flush() = 0;
    virtual void TextureFlush() = 0;
    virtual void Sync(GSSyncReason reason) = 0;
    virtual PresentationFrame Present(const GSPresentationRequest &request) = 0;

    virtual bool ClearFramebuffer(const GSContext &context, uint32_t rgba) = 0;
    virtual uint32_t ConsumeLocalToHostBytes(uint8_t *dst, uint32_t maxBytes) = 0;

    virtual uint32_t ReadVram(uint32_t psm, uint32_t base, uint32_t bw, uint32_t x, uint32_t y) const = 0;
    virtual void WriteVram(uint32_t psm, uint32_t base, uint32_t bw, uint32_t x, uint32_t y, uint32_t value) = 0;
    virtual void SnapshotVram(std::vector<uint8_t> &out) const = 0;
    virtual GSTransferSnapshot GetTransferSnapshot() const = 0;
};
