// The ray-traced lighting's settings (render/rt/rt_lighting.h, docs/RAY_TRACED_LIGHTING.md): Graphics > Ray-traced
// lighting. All live: the renderer takes them at the next frame (turning it on makes its buffers then; off frees them).
#include "game/vcs_lighting.h"

#include "ps2_runtime.h"
#include "ps2_runtime_macros.h"
#include "render/rt/rt_lighting.h"
#include "runtime/gs/gs_backend.h"
#include "runtime/gs/gs_frontend.h"
#include "runtime/ps2_hle_survey.h"
#include "settings/settings.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>

namespace vcs::lighting
{
    namespace
    {
        // CPointLights::AddLight (FUN_0040E1D0; game-internals.md 6p): radius f12, colour f13-f15 (0..1), type a0 (0
        // point, 1 directional - headlights, 2 darken, 3 / 4 fog only), position a1 and direction a2 (float4 pointers),
        // fog a3, t0 1 for an object's light (street lamps: CEntity's lights, FUN_0027E430) and 0 for a vehicle's. The
        // game keeps only those within 22 m of the camera (its list at 0x7169F0, 32 of 0x40 bytes, count 0x4CD340): the
        // hook sees them all, before that test.
        constexpr uint32_t kAddLight = 0x0040E1D0u;
        PS2Runtime::RecompiledFunction g_origAddLight = nullptr;
        std::mutex g_mutex;
        const uint8_t *g_rdram = nullptr;
        std::vector<GSRtLight> g_pending;
        std::atomic<bool> g_any{false};
        int g_log = -1;
        uint64_t g_logCalls = 0, g_logKept = 0, g_logFlushes = 0;
        std::chrono::steady_clock::time_point g_logAt;

        float rdf(const uint8_t *rdram, uint32_t a)
        {
            float v;
            std::memcpy(&v, rdram + (a & 0x01FFFFFCu), 4);
            return v;
        }

        PS2_GUEST_CC void addLight(uint8_t *rdram, R5900Context *ctx, PS2Runtime *runtime)
        {
            if (rtl::recording())
            {
                GSRtLight l{};
                l.radius = ctx->f[12];
                l.colour[0] = ctx->f[13];
                l.colour[1] = ctx->f[14];
                l.colour[2] = ctx->f[15];
                l.type = GPR_U32(ctx, 4) & 0xFFu;
                l.flags = GPR_U32(ctx, 8);
                const uint32_t pos = GPR_U32(ctx, 5), dir = GPR_U32(ctx, 6);
                for (int k = 0; k < 3; ++k)
                {
                    l.pos[k] = pos ? rdf(rdram, pos + 4u * k) : 0.0f;
                    l.dir[k] = dir ? rdf(rdram, dir + 4u * k) : 0.0f;
                }
                const bool keep = pos && l.radius > 0.0f && (l.type == 0u || l.type == 1u) &&
                                  std::isfinite(l.radius + l.pos[0] + l.pos[1] + l.pos[2]);
                {
                    std::lock_guard<std::mutex> lock(g_mutex);
                    if (keep && g_pending.size() < 1024)
                    {
                        g_pending.push_back(l);
                        g_any.store(true, std::memory_order_release);
                    }
                    ++g_logCalls;
                    g_logKept += keep ? 1u : 0u;
                }
                if (g_log < 0)
                    g_log = std::getenv("VCS_RT_LOG") && std::atoi(std::getenv("VCS_RT_LOG")) > 0 ? 1 : 0;
                static int samples = 0; // the first few, once: what the game passes
                if (g_log > 0 && samples < 12 && ++samples)
                    std::fprintf(stderr, "[rt] AddLight r %.2f rgb %.3f %.3f %.3f type %u fog %u t0 %u at %.2f %.2f %.2f dir %.2f %.2f %.2f\n",
                                 l.radius, l.colour[0], l.colour[1], l.colour[2], l.type, GPR_U32(ctx, 7) & 0xFFu, l.flags,
                                 l.pos[0], l.pos[1], l.pos[2], l.dir[0], l.dir[1], l.dir[2]);
            }
            g_origAddLight(rdram, ctx, runtime);
        }
    }

    bool offscreenOn()
    {
        static const bool on = !(std::getenv("VCS_RT_OFFSCREEN") && std::getenv("VCS_RT_OFFSCREEN")[0] == '0');
        return on;
    }

    void install(PS2Runtime &runtime)
    {
        g_rdram = runtime.memory().getRDRAM();
        if ((g_origAddLight = runtime.lookupFunction(kAddLight)))
            runtime.replaceFunction(kAddLight, &addLight);
        else
            std::fprintf(stderr, "[rt] AddLight 0x%x not found: no lamps for the ray-traced lighting\n", kAddLight);
    }

    void flushPointLights()
    {
        // another area (CGame::currArea 0x489F7C: an interior, outdoors - the save starts in the barracks' interior,
        // in the same place as the yard outside): the rays drop what they kept from the last
        if (g_rdram)
        {
            uint32_t area;
            std::memcpy(&area, g_rdram + 0x00489F7Cu, 4);
            static uint32_t lastArea = ~0u;
            if (area != lastArea)
            {
                if (lastArea != ~0u)
                    rtl::dropKept();
                lastArea = area;
            }
        }
        if (!g_any.load(std::memory_order_acquire))
            return;
        static thread_local std::vector<GSRtLight> lights;
        {
            std::lock_guard<std::mutex> lock(g_mutex);
            lights.swap(g_pending);
            g_pending.clear();
            g_any.store(false, std::memory_order_relaxed);
        }
        if (lights.empty() || !rtl::recording())
            return;
        GSNativeDraw d;
        d.kind = GSNativeDraw::RtLights;
        d.vertices = lights.data();
        d.vertexStride = sizeof(GSRtLight);
        d.vertexCount = static_cast<uint32_t>(lights.size());
        if (GS *gs = ps2hle::gs())
            gs->submitRtGeometry(d);
        if (g_log > 0)
        {
            ++g_logFlushes;
            const auto now = std::chrono::steady_clock::now();
            if (now - g_logAt > std::chrono::seconds(5))
            {
                std::lock_guard<std::mutex> lock(g_mutex);
                std::fprintf(stderr, "[rt] game lights: %.1f AddLight calls a frame, %.1f kept (%llu frames)\n",
                             double(g_logCalls) / double(g_logFlushes), double(g_logKept) / double(g_logFlushes),
                             static_cast<unsigned long long>(g_logFlushes));
                g_logAt = now;
                g_logCalls = g_logKept = g_logFlushes = 0;
            }
        }
    }

    void registerSettings()
    {
        using settings::Type;
        auto unsupported = [] { return !rtl::supported(); };
        const char *note = "This graphics card or API can't run it (no compute shaders).";

        settings::Spec s;
        s.key = "display.rt_lighting";
        s.page = "Graphics";
        s.section = "Ray-traced lighting";
        s.label = "Ray-traced lighting";
        s.help = "Lights the 3D world with rays traced against its geometry, on any graphics card (no ray-tracing hardware "
                 "needed). Shadows & sky keeps the game's own lighting and adds real sun and moon shadows and sky "
                 "occlusion (darker corners, under cars and trees). Full replaces the game's lighting with ray-traced sun "
                 "and sky light in the game's own colours and brightness for the time of day, street lamps and headlights "
                 "that light the world and cast shadows at night, and sunlight bounced off walls and the street. Off is "
                 "the original. Costs GPU time.";
        s.type = Type::Choice;
        s.choices = {{"Off (original)", rtl::ModeOff}, {"Shadows & sky", rtl::ModeShadowsSky}, {"Full", rtl::ModeFull}};
        s.defaultValue = rtl::ModeOff;
        s.env = "VCS_RT";
        s.onChange = [](int v) { rtl::setMode(v); };
        s.locked = unsupported;
        s.lockedValue = rtl::ModeOff;
        s.lockedNote = note;
        settings::add(s);

        s = {};
        s.key = "display.rt_quality";
        s.page = "Graphics";
        s.section = "Ray-traced lighting";
        s.label = "Ray tracing quality";
        s.help = "How many rays and how far: Low and Medium trace a quarter of the pixels (the rest fill in over a few "
                 "frames) within 100 / 160 m; High and Ultra every pixel within 250 / 400 m. Beyond that the game's own "
                 "lighting fades back in. With Full, Medium and up also bounce light, and more of the lamps near a spot "
                 "cast shadows (1 / 1 / 2 / 3). High and Ultra are for fast graphics cards.";
        s.type = Type::Choice;
        s.choices = {{"Low", rtl::QualityLow}, {"Medium", rtl::QualityMedium}, {"High", rtl::QualityHigh}, {"Ultra", rtl::QualityUltra}};
        s.defaultValue = rtl::QualityMedium;
        s.env = "VCS_RT_QUALITY";
        s.onChange = [](int v) { rtl::setQuality(v); };
        s.locked = unsupported;
        s.lockedValue = rtl::QualityMedium;
        s.lockedNote = note;
        settings::add(s);

        s = {};
        s.key = "display.rt_original_light";
        s.page = "Graphics";
        s.section = "Ray-traced lighting";
        s.label = "Original light kept (Full)";
        s.help = "With Full: how much of the game's own lighting is mixed back in. It holds what the rays don't give: "
                 "lit windows and neon at night, interiors, light painted into the world.";
        s.type = Type::Integer;
        s.min = 0;
        s.max = 100;
        s.format = "%d%%";
        s.defaultValue = 25;
        s.env = "VCS_RT_ORIGINAL";
        s.onChange = [](int v) { rtl::setOriginalLight(v); };
        s.locked = unsupported;
        s.lockedValue = 25;
        s.lockedNote = note;
        settings::add(s);
    }
}
