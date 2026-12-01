// See rt_lighting.h (and docs/RAY_TRACED_LIGHTING.md).
#include "render/rt/rt_lighting.h"

#include "render/rt/rt_bvh.h"
#include "render/rt/rt_shaders.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <unordered_map>
#include <unordered_set>

namespace rtl
{
    namespace
    {
        std::atomic<int> g_mode{ModeOff};
        std::atomic<int> g_quality{QualityMedium};
        std::atomic<int> g_original{25};
        std::atomic<bool> g_supported{true};
        std::atomic<int> g_debugView{-1}; // -1: VCS_RT_DEBUG
        std::atomic<int> g_ablate{-1};    // -1: VCS_RT_ABLATE
        std::atomic<bool> g_dropKept{false};
        std::atomic<float> g_camera[3];

        int envInt(const char *name, int fallback)
        {
            const char *e = std::getenv(name);
            return e && *e ? std::atoi(e) : fallback;
        }

        using Clock = std::chrono::steady_clock;
        double msSince(Clock::time_point t) { return std::chrono::duration<double, std::milli>(Clock::now() - t).count(); }

        // ---- small double-precision matrices (row vectors: v' = v * M) ----------------------------------------------
        struct M4
        {
            double m[4][4] = {};
        };

        M4 mul(const M4 &a, const M4 &b)
        {
            M4 r;
            for (int i = 0; i < 4; ++i)
                for (int j = 0; j < 4; ++j)
                {
                    double s = 0.0;
                    for (int k = 0; k < 4; ++k)
                        s += a.m[i][k] * b.m[k][j];
                    r.m[i][j] = s;
                }
            return r;
        }

        bool invert(const M4 &in, M4 &out)
        {
            double a[4][8];
            for (int i = 0; i < 4; ++i)
                for (int j = 0; j < 8; ++j)
                    a[i][j] = j < 4 ? in.m[i][j] : (j - 4 == i ? 1.0 : 0.0);
            for (int c = 0; c < 4; ++c)
            {
                int p = c;
                for (int r = c + 1; r < 4; ++r)
                    if (std::fabs(a[r][c]) > std::fabs(a[p][c]))
                        p = r;
                if (std::fabs(a[p][c]) < 1e-14)
                    return false;
                if (p != c)
                    for (int j = 0; j < 8; ++j)
                        std::swap(a[p][j], a[c][j]);
                const double d = 1.0 / a[c][c];
                for (int j = 0; j < 8; ++j)
                    a[c][j] *= d;
                for (int r = 0; r < 4; ++r)
                    if (r != c && a[r][c] != 0.0)
                    {
                        const double f = a[r][c];
                        for (int j = 0; j < 8; ++j)
                            a[r][j] -= f * a[c][j];
                    }
            }
            for (int i = 0; i < 4; ++i)
                for (int j = 0; j < 4; ++j)
                    out.m[i][j] = a[i][j + 4];
            return true;
        }

        M4 fromWorld(const float w[12]) // the object -> world rows as a 4x4 (w column 0, 0, 0, 1)
        {
            M4 r;
            for (int i = 0; i < 4; ++i)
            {
                for (int k = 0; k < 3; ++k)
                    r.m[i][k] = w[i * 3 + k];
                r.m[i][3] = i == 3 ? 1.0 : 0.0;
            }
            return r;
        }

        void transformPoint(const float w[12], const float p[3], float out[3])
        {
            for (int k = 0; k < 3; ++k)
                out[k] = p[0] * w[k] + p[1] * w[3 + k] + p[2] * w[6 + k] + w[9 + k];
        }

        // ---- the shaders' constants (rt.hlsl cbuffer RtFrame) ----------------------------------------------------
        struct FrameConstants
        {
            float pixelToWorld[16];
            float worldToPrev[16];
            float camera[4];
            float prevCamera[4];
            float sunDir[4];
            float sunColour[4];
            float ambient[4];
            uint32_t sizes[4];
            uint32_t params[4];
            float tune[4];
            float tune2[4];
            uint32_t lightInfo[4];
            float tune3[4];
            float tune4[4];
        };

        struct GpuLight // rt.hlsl Light
        {
            float posRadius[4];
            float colour[4];
            float dir[4];
        };
        static_assert(sizeof(GpuLight) == 48);

        struct GpuInstance // rt.hlsl Instance
        {
            float toObject[12];
            uint32_t root;
            uint32_t pad[3];
        };
        static_assert(sizeof(GpuInstance) == 64);

        // ---- a pool of fixed-size slots per power-of-two size class (BLAS nodes / triangles) ---------------------
        class SlotPool
        {
        public:
            explicit SlotPool(uint32_t capacity) : m_capacity(capacity) {}
            static uint32_t sizeClass(uint32_t n)
            {
                uint32_t c = 0;
                while ((16u << c) < n)
                    ++c;
                return c;
            }
            // the first item of a run of at least n, or ~0u
            uint32_t alloc(uint32_t n)
            {
                const uint32_t c = sizeClass(n);
                if (c >= kClasses)
                    return ~0u;
                if (!m_free[c].empty())
                {
                    const uint32_t at = m_free[c].back();
                    m_free[c].pop_back();
                    m_used += 16u << c;
                    return at;
                }
                if (m_top + (16u << c) > m_capacity)
                    return ~0u;
                const uint32_t at = m_top;
                m_top += 16u << c;
                m_used += 16u << c;
                return at;
            }
            void free(uint32_t at, uint32_t n)
            {
                const uint32_t c = sizeClass(n);
                m_free[c].push_back(at);
                m_used -= 16u << c;
            }
            uint32_t used() const { return m_used; }
            uint32_t capacity() const { return m_capacity; }

        private:
            static constexpr uint32_t kClasses = 18; // 16 .. 2M (an object's BLAS: a whole world sector)
            uint32_t m_capacity, m_top = 0, m_used = 0;
            std::vector<uint32_t> m_free[kClasses];
        };

        struct Mesh
        {
            std::vector<float> positions; // float3 per vertex, in the mesh's own order
            std::vector<uint32_t> colours; // RGBA8 per vertex (the prelit world's), or none
            std::vector<float> uvs3;       // the texture coordinates as the vertex program takes them (float3), or none
            Aabb extent;                   // the positions' box (object space)
            uint32_t builtCutout = 0;      // the alpha mask word its BLAS was built with
            // the BLAS (built at the first instance that needs it, for that strip length)
            bool built = false, failed = false;
            uint32_t builtCount = 0;
            uint32_t nodeAt = ~0u, nodeCount = 0, triAt = ~0u, triCount = 0;
            Aabb bounds;
            uint64_t lastUsed = 0;
        };

        // A static object: the world packets drawn with one world matrix (a sector of the world, a building), merged into
        // one BLAS - the draws share a handful of matrices (a city frame: ~20 for ~300 draws), and one BVH over an
        // object's triangles is far better than a TLAS over its overlapping packets. Kept while seen in the last
        // seconds (shadows of what just left the view), its packets with it. Built on the worker thread; packets new
        // since its last build are traced as their own instances until the next.
        struct Object
        {
            struct Member
            {
                uint64_t meshKey;
                uint32_t drawCount;
                uint32_t cutoutWord = 0; // its alpha mask (BvhTri e1[3]; 0 solid)
                Cutout cutout;           // where its texture coordinates come from (texture pointer not kept)
            };
            float world[12] = {};
            std::unordered_map<uint64_t, Member> members; // by meshKey ^ drawCount
            std::unordered_set<uint64_t> built;           // the members in the BLAS
            uint64_t version = 0, builtVersion = ~0ull;
            bool building = false;
            uint32_t nodeAt = ~0u, nodeCount = 0, triAt = ~0u, triCount = 0;
            Aabb bounds;
            double seen = 0.0;
        };

        struct Preset
        {
            uint32_t scale;    // traced pixels: 1 per scale x scale block
            float radius;      // rays only within this distance of the camera
            float skyRange;    // the sky rays' length
            uint32_t filterSteps;
            uint32_t lampShadows; // Full: the lamps with a shadow ray per pixel (the strongest there)
            float bounceRange;    // Full: the bounce rays' length (0: no bounce)
            float pedRange;       // peds (rebuilt every frame) within this distance
        };
        Preset preset(int q)
        {
            switch (q)
            {
            case QualityLow: return {2, 100.0f, 4.0f, 1, 1, 0.0f, 30.0f};
            case QualityHigh: return {1, 250.0f, 8.0f, 2, 2, 20.0f, 60.0f};
            case QualityUltra: return {1, 400.0f, 10.0f, 2, 3, 30.0f, 60.0f};
            default: return {2, 160.0f, 6.0f, 2, 1, 12.0f, 40.0f};
            }
        }

        class LightingImpl final : public Lighting
        {
        public:
            explicit LightingImpl(rhi::Device &dev) : m_dev(dev), m_nodes(0), m_tris(0)
            {
                m_worker = std::thread([this] { work(); });
            }

            ~LightingImpl() override
            {
                {
                    std::lock_guard<std::mutex> lock(m_jobMutex);
                    m_stop = true;
                }
                m_jobCv.notify_all();
                if (m_worker.joinable())
                    m_worker.join();
            }

            bool init()
            {
                const render::RtShaders &sh = render::rtShaders(m_dev.backend());
                if (!m_dev.supportsCompute() || !sh.trace[0].data)
                    return false;
                const int mb = std::clamp(envInt("VCS_RT_POOL_MB", 96), 16, 2048);
                // triangles (64 B) and nodes (32 B) in equal numbers, a tenth of each for the frame's transient meshes
                const uint32_t items = static_cast<uint32_t>((static_cast<uint64_t>(mb) << 20) / 96u);
                m_transientItems = std::max(16384u, items / 10u);
                m_staticItems = items - m_transientItems;
                m_nodes = SlotPool(m_staticItems);
                m_tris = SlotPool(m_staticItems);
                rhi::BufferDesc bd;
                bd.usage = rhi::BufferUsage::Storage;
                bd.dynamic = false;
                bd.stride = sizeof(BvhNode);
                bd.size = static_cast<size_t>(items) * sizeof(BvhNode);
                bd.name = "rt blas nodes";
                m_nodeBuffer = m_dev.createBuffer(bd);
                bd.stride = sizeof(BvhTri);
                bd.size = static_cast<size_t>(items) * sizeof(BvhTri);
                bd.name = "rt triangles";
                m_triBuffer = m_dev.createBuffer(bd);
                bd.stride = 4;
                bd.size = 16;
                bd.writable = true;
                bd.name = "rt exposure";
                m_exposure = m_dev.createBuffer(bd);
                {
                    // the alpha masks: kMaskTiles tiles of 128 x 128 bits, solid until baked
                    bd.size = static_cast<size_t>(kMaskTiles) * kMaskWords * 4u;
                    bd.name = "rt alpha masks";
                    const std::vector<uint32_t> solid(bd.size / 4u, 0xFFFFFFFFu);
                    m_masks = m_dev.createBuffer(bd, solid.data());
                }
                bd.writable = false;
                bd.size = sizeof(FrameConstants);
                bd.usage = rhi::BufferUsage::Constant;
                bd.dynamic = true;
                bd.stride = 0;
                bd.name = "rt frame constants";
                m_constants = m_dev.createBuffer(bd);
                for (auto &fcb : m_filterConstants)
                    fcb = m_dev.createBuffer(bd);
                rhi::ComputePipelineDesc cd;
                cd.groupSize[0] = cd.groupSize[1] = 8;
                for (int ms = 0; ms < 2; ++ms)
                {
                    cd.compute = sh.trace[ms];
                    cd.name = "rt trace";
                    m_trace[ms] = m_dev.createComputePipeline(cd);
                    cd.compute = sh.bounce[ms];
                    cd.name = "rt bounce";
                    m_bounce[ms] = m_dev.createComputePipeline(cd);
                    cd.compute = sh.temporal[ms];
                    cd.name = "rt temporal";
                    m_temporal[ms] = m_dev.createComputePipeline(cd);
                }
                cd.compute = sh.filter;
                cd.name = "rt filter";
                m_filter = m_dev.createComputePipeline(cd);
                cd.compute = sh.mask;
                cd.name = "rt alpha mask";
                cd.groupSize[0] = 64;
                cd.groupSize[1] = 1;
                m_mask = m_dev.createComputePipeline(cd);
                cd.groupSize[0] = cd.groupSize[1] = 8;
                for (auto &mc : m_maskConstants)
                {
                    rhi::BufferDesc cb;
                    cb.size = 256;
                    cb.usage = rhi::BufferUsage::Constant;
                    cb.dynamic = true;
                    cb.name = "rt alpha mask constants";
                    mc = m_dev.createBuffer(cb);
                }
                // the composite: multiply, add, subtract, debug view (alpha kept: the GS's later blends read it)
                for (int mode = 0; mode < 4; ++mode)
                    for (int ms = 0; ms < 2; ++ms)
                    {
                        rhi::PipelineDesc pd;
                        pd.vertex = sh.fullscreenVS;
                        pd.pixel = sh.composite[mode][ms];
                        pd.topology = rhi::Topology::Triangles;
                        pd.blend.writeMask = 7;
                        pd.blend.enable = mode != 3;
                        if (mode == 0)
                        {
                            pd.blend.srcColor = rhi::BlendFactor::Zero;
                            pd.blend.dstColor = rhi::BlendFactor::SrcColor;
                        }
                        else if (mode == 1 || mode == 2)
                        {
                            pd.blend.srcColor = rhi::BlendFactor::One;
                            pd.blend.dstColor = rhi::BlendFactor::One;
                            pd.blend.colorOp = mode == 1 ? rhi::BlendOp::Add : rhi::BlendOp::ReverseSubtract;
                        }
                        pd.name = "rt composite";
                        m_composite[mode][ms] = m_dev.createPipeline(pd);
                    }
                rhi::SamplerDesc sd;
                sd.filter = rhi::Filter::Linear;
                m_linear = m_dev.createSampler(sd);
                bool ok = m_nodeBuffer && m_triBuffer && m_exposure && m_masks && m_constants && m_filter && m_linear && m_mask;
                for (int i = 0; i < 2; ++i)
                    ok = ok && m_trace[i] && m_bounce[i] && m_temporal[i];
                for (auto &row : m_composite)
                    for (auto &p : row)
                        ok = ok && p;
                if (!ok)
                    std::fprintf(stderr, "[rt] the ray-traced lighting could not be set up on this device\n");
                else
                    std::fprintf(stderr, "[rt] ray-traced lighting ready (%s): BVH pool %d MB, %u triangles\n",
                                 rhi::backendName(m_dev.backend()), mb, items);
                m_log = envInt("VCS_RT_LOG", 0) != 0;
                return ok;
            }

            // ---- the mesh mirror ------------------------------------------------------------------------------------
            void meshCreated(uint64_t key, uint32_t stride, uint32_t count, const uint8_t *bytes) override
            {
                if (!bytes || stride < 12 || !count)
                    return;
                Mesh &m = m_meshes[key];
                releaseBlas(m);
                m.built = m.failed = false;
                m.positions.resize(static_cast<size_t>(count) * 3u);
                for (uint32_t i = 0; i < count; ++i)
                    std::memcpy(&m.positions[i * 3u], bytes + static_cast<size_t>(i) * stride, 12);
                m.extent = Aabb{};
                for (uint32_t i = 0; i < count; ++i)
                    m.extent.grow(&m.positions[i * 3u]);
                m.uvs3.clear();
                if (stride == 32 || stride == 48) // a native mesh (gs_draw.hlsl WorldIn / LitIn): float3 at 12
                {
                    m.uvs3.resize(static_cast<size_t>(count) * 3u);
                    for (uint32_t i = 0; i < count; ++i)
                        std::memcpy(&m.uvs3[i * 3u], bytes + static_cast<size_t>(i) * stride + 12u, 12);
                }
                m.colours.clear();
                if (stride == 32) // the prelit world (gs_draw.hlsl WorldIn: the colour's bytes at 24)
                {
                    m.colours.resize(count);
                    for (uint32_t i = 0; i < count; ++i)
                        std::memcpy(&m.colours[i], bytes + static_cast<size_t>(i) * stride + 24u, 4);
                }
            }

            void meshDeleted(uint64_t key) override
            {
                auto it = m_meshes.find(key);
                if (it == m_meshes.end())
                    return;
                releaseBlas(it->second);
                m_meshes.erase(it);
            }

            size_t meshCount() const override { return m_meshes.size(); }

            // ---- the frame -----------------------------------------------------------------------------------------
            bool begin(FrameView &view) override
            {
                if (!view.color || !view.depth || !view.haveCamera)
                    return false;
                const uint32_t w = view.color->desc().width, h = view.color->desc().height;
                // the scene's window matrix through the reference draw's world: world -> window (row vectors)
                M4 win;
                for (int i = 0; i < 4; ++i)
                    for (int j = 0; j < 4; ++j)
                        win.m[i][j] = view.window[i * 4 + j];
                M4 worldInv;
                if (!invert(fromWorld(view.world), worldInv))
                    return false;
                const M4 cam = mul(worldInv, win);
                // target pixel (centre +0.5), depth -> the window position (x, y in PS2 pixels, z the GS Z)
                const double sx = view.targetPs2[0] / static_cast<double>(w), sy = view.targetPs2[1] / static_cast<double>(h);
                M4 pix;
                pix.m[0][0] = sx;
                pix.m[1][1] = sy;
                pix.m[2][2] = 1.0 / view.zScale;
                pix.m[3][0] = view.xyOffset[0] - view.pixelOffset;
                pix.m[3][1] = view.xyOffset[1] - view.pixelOffset;
                pix.m[3][3] = 1.0;
                M4 camInv, pixInv;
                if (!invert(cam, camInv) || !invert(pix, pixInv))
                    return false;
                m_pixelToWorld = mul(pix, camInv);
                m_worldToPixel = mul(cam, pixInv);
                // the camera: where the window x, y and w are all 0
                {
                    double a[3][4];
                    const int cols[3] = {0, 1, 3};
                    for (int r = 0; r < 3; ++r)
                    {
                        for (int k = 0; k < 3; ++k)
                            a[r][k] = cam.m[k][cols[r]];
                        a[r][3] = -cam.m[3][cols[r]];
                    }
                    // Cramer
                    auto det3 = [](double m00, double m01, double m02, double m10, double m11, double m12, double m20, double m21, double m22) {
                        return m00 * (m11 * m22 - m12 * m21) - m01 * (m10 * m22 - m12 * m20) + m02 * (m10 * m21 - m11 * m20);
                    };
                    const double D = det3(a[0][0], a[0][1], a[0][2], a[1][0], a[1][1], a[1][2], a[2][0], a[2][1], a[2][2]);
                    if (std::fabs(D) < 1e-20)
                        return false;
                    for (int k = 0; k < 3; ++k)
                    {
                        double c[3][3];
                        for (int r = 0; r < 3; ++r)
                            for (int j = 0; j < 3; ++j)
                                c[r][j] = j == k ? a[r][3] : a[r][j];
                        m_camera[k] = det3(c[0][0], c[0][1], c[0][2], c[1][0], c[1][1], c[1][2], c[2][0], c[2][1], c[2][2]) / D;
                    }
                }
                if (!std::isfinite(m_camera[0] + m_camera[1] + m_camera[2]))
                    return false;
                ensureTargets(w, h);
                return true;
            }

            bool wantsReplay() const override
            {
                const int v = debugView();
                return mode() == ModeFull || (v >= 3 && v <= 8);
            }

            GBuffer gbuffer() override
            {
                GBuffer g;
                g.albedo = m_albedo.get();
                g.baked = m_baked.get();
                g.normal = m_normal.get();
                g.depth = m_gbDepth.get();
                return g;
            }

            ReplayConstants replayConstants(const float world[12], float depthBias) const override
            {
                ReplayConstants c{};
                for (int r = 0; r < 4; ++r)
                    for (int k = 0; k < 3; ++k)
                        c.world[r][k] = world[r * 3 + k];
                for (int k = 0; k < 3; ++k)
                    c.camera[k] = static_cast<float>(m_camera[k]);
                c.camera[3] = depthBias;
                return c;
            }

            bool replayWanted(uint64_t meshKey, const float world[12]) const override
            {
                auto it = m_meshes.find(meshKey);
                if (it == m_meshes.end() || !it->second.extent.valid())
                    return true;
                return distanceTo(worldBounds(it->second.extent, world)) <= preset(quality()).radius;
            }

            void relight(FrameView &view) override
            {
                const auto t0 = Clock::now();
                ++m_frame;
                const Preset ps = preset(quality());
                const uint32_t w = view.color->desc().width, h = view.color->desc().height;
                const bool ms = view.depth->desc().samples > 1u;
                buildScene(view, ps);
                if (!m_maskBakes.empty())
                {
                    m_dev.pushMarker("rt alpha masks");
                    bakeMasks();
                    m_dev.popMarker();
                }
                const bool full = mode() == ModeFull;
                const uint32_t lights = full ? buildLights(view) : 0u;
                if (!m_lightBuffer) // bound either way
                    upload(m_lightBuffer, sizeof(GpuLight), nullptr, 0, "rt lights");
                const double sceneMs = msSince(t0);

                // ---- constants ----
                FrameConstants fc{};
                for (int i = 0; i < 4; ++i)
                    for (int j = 0; j < 4; ++j)
                    {
                        fc.pixelToWorld[i * 4 + j] = static_cast<float>(m_pixelToWorld.m[i][j]);
                        fc.worldToPrev[i * 4 + j] = static_cast<float>(m_havePrev ? m_prevWorldToPixel.m[i][j] : m_worldToPixel.m[i][j]);
                    }
                for (int k = 0; k < 3; ++k)
                {
                    fc.camera[k] = static_cast<float>(m_camera[k]);
                    fc.prevCamera[k] = static_cast<float>(m_havePrev ? m_prevCamera[k] : m_camera[k]);
                }
                fc.camera[3] = ps.radius;
                lightConstants(view.lights, fc);
                fc.ambient[3] = ps.skyRange;
                const uint32_t tw = (w + ps.scale - 1u) / ps.scale, th = (h + ps.scale - 1u) / ps.scale;
                fc.sizes[0] = w;
                fc.sizes[1] = h;
                fc.sizes[2] = tw;
                fc.sizes[3] = th;
                fc.params[0] = static_cast<uint32_t>(m_frame);
                fc.params[1] = ps.scale;
                fc.params[2] = view.depth->desc().samples;
                const int debug = debugView();
                fc.params[3] = static_cast<uint32_t>(debug);
                fc.tune[0] = 0.85f;                                  // sky occlusion strength
                fc.tune[1] = static_cast<float>(originalLight()) / 100.0f;
                fc.tune[2] = static_cast<float>(mode());
                fc.tune[3] = 4.0f / 16777216.0f;                     // depth tolerance: 4 Z24 units
                fc.tune2[0] = 10.0f;                                 // history samples: sun (moves with cars, peds)
                fc.tune2[1] = 20.0f;                                 // ... sky
                fc.tune2[2] = 1.0f;
                fc.tune2[3] = 0.04f;                                 // ray bias (world units, grows with distance)
                fc.lightInfo[0] = lights;
                fc.lightInfo[1] = std::min<uint32_t>(ps.lampShadows, 4u);
                fc.lightInfo[2] = full && ps.bounceRange > 0.0f ? 1u : 0u;
                // a bounce ray for one full-resolution pixel of each 4 x 4 a frame, whatever the trace scale
                fc.lightInfo[3] = (((ablate() & 16) ? 8u : 4u) / ps.scale) | (static_cast<uint32_t>(ablate()) << 8);
                fc.tune3[0] = ps.bounceRange;
                fc.tune3[1] = 1.0f;                                  // bounce strength
                fc.tune3[2] = 4.0f;                                  // history samples: the lamps (headlights move)
                fc.tune3[3] = 8.0f;                                  // ... the bounce, in its samples (one every 4 frames)
                fc.tune4[0] = static_cast<float>(1u << (ps.filterSteps - 1u)); // the largest step for sun / sky / lamps
                m_dev.updateBuffer(*m_constants, &fc, sizeof(fc));
                ensureTraceTargets(tw, th);

                // ---- rays, history, filter ----
                m_dev.pushMarker("rt lighting");
                rhi::ComputeBindings b;
                b.constants[0] = m_constants.get();
                b.textures[0] = view.depth;
                b.textures[1] = m_albedo.get();
                b.textures[2] = m_baked.get();
                b.textures[3] = m_normal.get();
                rhi::Texture *gbDepth = view.replayOnSceneDepth ? view.depth : m_gbDepth.get();
                b.textures[4] = gbDepth;
                b.buffers[0] = m_nodeBuffer.get();
                b.buffers[1] = m_triBuffer.get();
                b.buffers[2] = m_instBuffer.get();
                b.buffers[3] = m_tlasBuffer.get();
                b.buffers[4] = m_lightBuffer.get();
                b.buffers[5] = m_masks.get();
                b.storageTextures[0] = m_traced.get();
                b.storageTextures[1] = m_tracedLocal.get();
                b.storageTextures[2] = m_tracedBounce.get();
                b.storageBuffers[0] = m_exposure.get();
                {
                    const uint32_t zero[2] = {0u, 0u};
                    m_dev.updateBufferRange(*m_exposure, 0, zero, sizeof(zero));
                }
                const uint32_t gx = (tw + 7u) / 8u, gy = (th + 7u) / 8u;
                m_dev.pushMarker("rt trace");
                m_dev.dispatch(*m_trace[ms ? 1 : 0], b, gx, gy);
                m_dev.popMarker();
                if (fc.lightInfo[2] && !(ablate() & 8))
                {
                    b.storageBuffers[0] = nullptr; // (cs_bounce has no exposure sums)
                    const uint32_t block = std::max(1u, fc.lightInfo[3] & 0xFFu);
                    const uint32_t bw = (tw + block - 1u) / block, bh = (th + block - 1u) / block;
                    m_dev.pushMarker("rt bounce");
                    m_dev.dispatch(*m_bounce[ms ? 1 : 0], b, (bw + 7u) / 8u, (bh + 7u) / 8u);
                    m_dev.popMarker();
                }
                rhi::ComputeBindings t;
                t.constants[0] = m_constants.get();
                t.textures[0] = view.depth;
                t.textures[1] = m_tracedLocal.get();
                t.textures[2] = m_historyLocal[m_historyIndex ^ 1].get();
                t.textures[3] = m_tracedBounce.get();
                t.textures[4] = m_historyBounce[m_historyIndex ^ 1].get();
                t.textures[5] = m_traced.get();
                t.textures[6] = m_history[m_historyIndex ^ 1].get();
                t.samplers[0] = m_linear.get();
                t.storageTextures[0] = m_history[m_historyIndex].get();
                t.storageTextures[1] = m_historyLocal[m_historyIndex].get();
                t.storageTextures[2] = m_historyBounce[m_historyIndex].get();
                m_dev.pushMarker("rt temporal");
                m_dev.dispatch(*m_temporal[ms ? 1 : 0], t, gx, gy);
                m_dev.popMarker();
                rhi::Texture *src = m_history[m_historyIndex].get();
                rhi::Texture *srcLocal = m_historyLocal[m_historyIndex].get();
                rhi::Texture *srcBounce = m_historyBounce[m_historyIndex].get();
                m_historyIndex ^= 1;
                m_dev.pushMarker("rt filter");
                // the bounce gets one step more than the rest (it is the noisiest)
                const uint32_t steps = ps.filterSteps + (fc.lightInfo[2] ? 1u : 0u);
                for (uint32_t i = 0; i < steps; ++i)
                {
                    FrameConstants f2 = fc;
                    f2.tune2[2] = static_cast<float>(1u << i);
                    m_dev.updateBuffer(*m_filterConstants[i % 3u], &f2, sizeof(f2));
                    rhi::ComputeBindings fb;
                    fb.constants[0] = m_filterConstants[i % 3u].get();
                    fb.textures[5] = src;
                    fb.textures[6] = srcLocal;
                    fb.textures[7] = srcBounce;
                    fb.storageTextures[0] = m_filtered[i & 1].get();
                    fb.storageTextures[1] = m_filteredLocal[i & 1].get();
                    fb.storageTextures[2] = m_filteredBounce[i & 1].get();
                    m_dev.dispatch(*m_filter, fb, gx, gy);
                    src = m_filtered[i & 1].get();
                    srcLocal = m_filteredLocal[i & 1].get();
                    srcBounce = m_filteredBounce[i & 1].get();
                }
                m_dev.popMarker();

                // ---- the composite into the scene target ----
                rhi::PassDesc pass;
                pass.color = view.color;
                pass.name = "rt composite";
                m_dev.beginPass(pass);
                m_dev.setConstants(0, *m_constants);
                m_dev.setTexture(0, view.depth, nullptr);
                m_dev.setTexture(1, m_albedo.get(), nullptr);
                m_dev.setTexture(2, m_baked.get(), nullptr);
                m_dev.setTexture(3, m_normal.get(), nullptr);
                m_dev.setTexture(4, gbDepth, nullptr);
                m_dev.setTexture(5, src, nullptr);
                m_dev.setTexture(6, srcLocal, nullptr);
                m_dev.setTexture(7, srcBounce, nullptr);
                m_dev.setBuffer(5, m_exposure.get()); // t13
                auto composite = [&](int k) {
                    m_dev.setPipeline(*m_composite[k][ms ? 1 : 0]);
                    m_dev.draw(3, 0);
                };
                if (debug > 0)
                    composite(3);
                else
                {
                    composite(0);
                    if (mode() == ModeFull)
                    {
                        composite(1);
                        composite(2);
                    }
                }
                m_dev.endPass();
                m_dev.setBuffer(5, nullptr); // (written by the next frame's trace)
                m_dev.popMarker();

                for (int k = 0; k < 3; ++k)
                    g_camera[k].store(static_cast<float>(m_camera[k]), std::memory_order_relaxed);
                m_prevWorldToPixel = m_worldToPixel;
                for (int k = 0; k < 3; ++k)
                    m_prevCamera[k] = m_camera[k];
                m_havePrev = true;
                if (m_log)
                {
                    m_statScene += sceneMs;
                    m_statTotal += msSince(t0);
                    ++m_statFrames;
                    if (Clock::now() - m_statAt > std::chrono::seconds(5))
                    {
                        m_statAt = Clock::now();
                        std::fprintf(stderr, "[rt] this frame's draws: %zu, %zu world matrices (the most draws on one: %u); lights: "
                                             "%zu from the game, %u traced (%zu lamps kept)\n",
                                     view.instances.size(), m_lastMatrices, m_lastBiggest, view.pointLights.size(), lights,
                                     m_keptLamps.size());
                        std::fprintf(stderr, "[rt] alpha masks: %u textures (%u new since)\n", m_maskNext, m_statMasks);
                        m_statMasks = 0;
                        std::fprintf(stderr, "[rt] peds (transient): %.0f packets in %.0f BLASes, %.0f triangles a frame, their BLAS %.2f ms; the draws' "
                                             "loop %.2f ms a frame\n",
                                     double(m_statTransientPackets) / double(m_statFrames),
                                     double(m_statTransientGroups) / double(m_statFrames), double(m_statTransientTris) / double(m_statFrames),
                                     m_statTransientBuildMs / double(m_statFrames), m_statTransientMs / double(m_statFrames));
                        m_statTransientPackets = m_statTransientTris = m_statTransientGroups = 0;
                        m_statTransientMs = m_statTransientBuildMs = 0.0;
                        std::fprintf(stderr, "[rt] %llu frames: %zu instances (%zu objects), %zu meshes, %u BLAS built, BVH pool %u / %u "
                                             "triangles, CPU %.2f ms scene + %.2f ms submit per frame; camera %.1f %.1f %.1f; sun %.2f %.2f %.2f\n",
                                     static_cast<unsigned long long>(m_statFrames), m_lastInstances, m_objects.size(), m_meshes.size(),
                                     m_statBuilt, m_tris.used(), m_tris.capacity(), m_statScene / m_statFrames,
                                     (m_statTotal - m_statScene) / m_statFrames, m_camera[0], m_camera[1], m_camera[2], fc.sunDir[0],
                                     fc.sunDir[1], fc.sunDir[2]);
                        {
                            size_t built = 0, stale = 0, inReach = 0;
                            for (const auto &[k, o] : m_objects)
                            {
                                built += o.nodeAt != ~0u ? 1u : 0u;
                                stale += o.version != o.builtVersion ? 1u : 0u;
                                inReach += o.nodeAt != ~0u && distanceTo(worldBounds(o.bounds, o.world)) < preset(quality()).radius ? 1u : 0u;
                            }
                            std::fprintf(stderr, "[rt] objects: %zu built (%zu within reach), %zu waiting for a (re)build; %u builds done, %u "
                                                 "submitted since; %.1f fed packets a frame, %llu objects dropped (hidden)\n",
                                         built, inReach, stale, m_statObjects, m_statSubmits, double(m_statFed) / double(m_statFrames),
                                         static_cast<unsigned long long>(m_statFedDrops));
                            m_statObjects = m_statSubmits = 0;
                            m_statFed = m_statFedDrops = 0;
                        }
                        m_statScene = m_statTotal = 0.0;
                        m_statFrames = 0;
                        m_statBuilt = 0;
                    }
                }
            }

        private:
            void lightConstants(const Lights &in, FrameConstants &fc)
            {
                if (in.valid)
                    m_lights = in;
                const Lights &L = m_lights;
                float d[3] = {L.dir[0], L.dir[1], L.dir[2]};
                // night: the game's light 0 points below the horizon; its opposite stands for the moon
                if (d[2] < 0.0f)
                    for (float &v : d)
                        v = -v;
                // never flatter than ~15 degrees (endless shadows at dawn / dusk)
                const float minZ = 0.26f;
                const float len = std::sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
                if (len > 1e-6f)
                    for (float &v : d)
                        v /= len;
                else
                    d[0] = 0.0f, d[1] = 0.0f, d[2] = 1.0f;
                if (d[2] < minZ)
                {
                    const float h = std::sqrt(std::max(1e-6f, d[0] * d[0] + d[1] * d[1]));
                    const float s = std::sqrt(1.0f - minZ * minZ) / h;
                    d[0] *= s;
                    d[1] *= s;
                    d[2] = minZ;
                }
                for (int k = 0; k < 3; ++k)
                {
                    fc.sunDir[k] = d[k];
                    fc.sunColour[k] = L.colour[k];
                    fc.ambient[k] = L.ambient[k];
                }
                fc.sunDir[3] = 0.99985f; // a cone of ~1 degree: soft shadow edges
                fc.sunColour[3] = (L.colour[0] + L.colour[1] + L.colour[2]) > 10.0f ? 1.0f : 0.0f;
            }

            rhi::Texture *makeTarget(std::unique_ptr<rhi::Texture> &t, uint32_t w, uint32_t h, rhi::Format f, uint32_t usage, const char *name)
            {
                if (!t || t->desc().width != w || t->desc().height != h)
                {
                    rhi::TextureDesc d;
                    d.width = w;
                    d.height = h;
                    d.format = f;
                    d.usage = usage;
                    d.name = name;
                    t = m_dev.createTexture(d);
                    m_reset = true;
                }
                return t.get();
            }

            void ensureTargets(uint32_t w, uint32_t h)
            {
                const uint32_t rt = rhi::UsageRenderTarget | rhi::UsageSampled;
                makeTarget(m_albedo, w, h, rhi::Format::RGBA8, rt, "rt gbuffer albedo");
                makeTarget(m_baked, w, h, rhi::Format::RGBA8, rt, "rt gbuffer baked");
                makeTarget(m_normal, w, h, rhi::Format::RG16F, rt, "rt gbuffer normal");
                makeTarget(m_gbDepth, w, h, rhi::Format::D32F, rhi::UsageDepth | rhi::UsageSampled, "rt gbuffer depth");
            }

            void ensureTraceTargets(uint32_t tw, uint32_t th)
            {
                const uint32_t st = rhi::UsageStorage | rhi::UsageSampled;
                makeTarget(m_traced, tw, th, rhi::Format::RGBA16F, st, "rt traced");
                makeTarget(m_tracedLocal, tw, th, rhi::Format::RGBA16F, st, "rt traced lamps");
                makeTarget(m_tracedBounce, tw, th, rhi::Format::RGBA16F, st, "rt traced bounce");
                for (int i = 0; i < 2; ++i)
                {
                    makeTarget(m_history[i], tw, th, rhi::Format::RGBA16F, st, "rt history");
                    makeTarget(m_historyLocal[i], tw, th, rhi::Format::RGBA16F, st, "rt history lamps");
                    makeTarget(m_historyBounce[i], tw, th, rhi::Format::RGBA16F, st, "rt history bounce");
                    makeTarget(m_filtered[i], tw, th, rhi::Format::RGBA16F, st, "rt filtered");
                    makeTarget(m_filteredLocal[i], tw, th, rhi::Format::RGBA16F, st, "rt filtered lamps");
                    makeTarget(m_filteredBounce[i], tw, th, rhi::Format::RGBA16F, st, "rt filtered bounce");
                }
                if (m_reset)
                {
                    // the history starts empty (w = 0 samples): cs_temporal takes nothing from it
                    std::vector<uint16_t> zeros(static_cast<size_t>(tw) * th * 4u, 0);
                    m_dev.updateTexture(*m_history[0], 0, 0, tw, th, zeros.data());
                    m_dev.updateTexture(*m_history[1], 0, 0, tw, th, zeros.data());
                    m_reset = false;
                }
            }

            // ---- object BLASes, built on the worker ----------------------------------------------------------------
            struct Job
            {
                uint64_t key = 0, version = 0;
                std::vector<float> tris9;
                std::vector<uint64_t> members;
            };
            struct Done
            {
                uint64_t key = 0, version = 0;
                Blas blas;
                std::vector<uint64_t> members;
                bool ok = false;
            };

            void work()
            {
                for (;;)
                {
                    Job job;
                    {
                        std::unique_lock<std::mutex> lock(m_jobMutex);
                        m_jobCv.wait(lock, [this] { return m_stop || !m_jobs.empty(); });
                        if (m_stop)
                            return;
                        job = std::move(m_jobs.front());
                        m_jobs.pop_front();
                    }
                    Done done;
                    done.key = job.key;
                    done.version = job.version;
                    done.members = std::move(job.members);
                    done.ok = buildBlas(job.tris9, done.blas);
                    std::lock_guard<std::mutex> lock(m_jobMutex);
                    m_done.push_back(std::move(done));
                }
            }

            static uint64_t matrixKey(const float w[12])
            {
                uint64_t h = 0xCBF29CE484222325ull;
                for (int i = 0; i < 12; ++i) // to a millimetre: the same object before and after a world cell change
                    h = (h ^ static_cast<uint64_t>(std::llround(static_cast<double>(w[i]) * 1024.0))) * 0x100000001B3ull;
                return h;
            }

            void freeSlots(uint32_t &nodeAt, uint32_t &nodeCount, uint32_t &triAt, uint32_t &triCount)
            {
                if (nodeAt != ~0u)
                    m_nodes.free(nodeAt, nodeCount);
                if (triAt != ~0u)
                    m_tris.free(triAt, triCount);
                nodeAt = triAt = ~0u;
                nodeCount = triCount = 0;
            }

            // finished builds into the pool
            void takeBuilds()
            {
                std::vector<Done> done;
                {
                    std::lock_guard<std::mutex> lock(m_jobMutex);
                    done.swap(m_done);
                }
                for (Done &d : done)
                {
                    --m_jobsInFlight;
                    auto it = m_objects.find(d.key);
                    if (it == m_objects.end())
                        continue;
                    Object &o = it->second;
                    o.building = false;
                    if (!d.ok)
                        continue;
                    uint32_t nodeAt, triAt;
                    if (!reserve(static_cast<uint32_t>(d.blas.nodes.size()), static_cast<uint32_t>(d.blas.tris.size()), nodeAt, triAt))
                        continue;
                    freeSlots(o.nodeAt, o.nodeCount, o.triAt, o.triCount);
                    relocate(d.blas.nodes, nodeAt, triAt);
                    m_dev.updateBufferRange(*m_nodeBuffer, static_cast<size_t>(nodeAt) * sizeof(BvhNode), d.blas.nodes.data(),
                                            d.blas.nodes.size() * sizeof(BvhNode));
                    m_dev.updateBufferRange(*m_triBuffer, static_cast<size_t>(triAt) * sizeof(BvhTri), d.blas.tris.data(),
                                            d.blas.tris.size() * sizeof(BvhTri));
                    o.nodeAt = nodeAt;
                    o.nodeCount = static_cast<uint32_t>(d.blas.nodes.size());
                    o.triAt = triAt;
                    o.triCount = static_cast<uint32_t>(d.blas.tris.size());
                    o.bounds = d.blas.bounds;
                    o.built.clear();
                    o.built.insert(d.members.begin(), d.members.end());
                    o.builtVersion = d.version;
                    ++m_statObjects;
                }
            }

            // an object's triangles to the worker (its members' meshes, all in the object's space)
            void submitBuild(uint64_t key, Object &o)
            {
                Job job;
                job.key = key;
                job.version = o.version;
                std::vector<float> one;
                for (const auto &[mk, m] : o.members)
                {
                    auto mesh = m_meshes.find(m.meshKey);
                    if (mesh == m_meshes.end())
                        continue;
                    const uint32_t n = std::min<uint32_t>(m.drawCount, static_cast<uint32_t>(mesh->second.positions.size() / 3u));
                    const float *uvs = m.cutoutWord ? texCoords(mesh->second, m.cutout, n, m_uvScratch) : nullptr;
                    stripTriangles(reinterpret_cast<const uint8_t *>(mesh->second.positions.data()), 12, n, one,
                                   mesh->second.colours.empty() ? nullptr : mesh->second.colours.data(), uvs, m.cutoutWord);
                    job.tris9.insert(job.tris9.end(), one.begin(), one.end());
                    job.members.push_back(mk);
                }
                if (job.tris9.empty())
                    return;
                o.building = true;
                ++m_jobsInFlight;
                {
                    std::lock_guard<std::mutex> lock(m_jobMutex);
                    m_jobs.push_back(std::move(job));
                }
                m_jobCv.notify_one();
            }

            // ---- alpha masks (fences, leaves): a texture's alpha as a mask tile, baked on the GPU (cs_mask) --------------
            static constexpr uint32_t kMaskTiles = 2048, kMaskWords = 128u * 128u / 32u, kMaskBakesPerFrame = 64;
            struct MaskBake
            {
                uint32_t tile;
                Cutout cutout;
            };

            // the alpha mask word for a draw's triangles (0: solid - no mask, or none yet: the tiles are full, or this
            // frame's bakes are)
            uint32_t maskWord(const Cutout &c)
            {
                if (!c.texKey || !c.texture || !c.texW || !c.texH)
                    return 0;
                const uint64_t key = c.texKey ^ (static_cast<uint64_t>(c.test) << 56) ^ (static_cast<uint64_t>(c.aref) << 48);
                uint32_t tile;
                auto it = m_maskTiles.find(key);
                if (it != m_maskTiles.end())
                    tile = it->second;
                else
                {
                    if (m_maskNext >= kMaskTiles || m_maskBakes.size() >= kMaskBakesPerFrame)
                    {
                        if (m_maskNext >= kMaskTiles && !m_maskFullSaid)
                        {
                            m_maskFullSaid = true;
                            std::fprintf(stderr, "[rt] alpha masks full (%u textures): the next ones are solid for the rays\n", kMaskTiles);
                        }
                        return 0;
                    }
                    tile = m_maskNext++;
                    m_maskTiles.emplace(key, tile);
                    if (m_log && tile < 40)
                        std::fprintf(stderr, "[rt] alpha mask %u: texture %016llx %ux%u (made %ux%u) test %u aref %u fst %d clamp %d %d rows %.4f %.4f %.4f / %.4f %.4f %.4f / %.4f %.4f %.4f\n",
                                     tile, static_cast<unsigned long long>(c.texKey), c.texW, c.texH, c.texture->desc().width,
                                     c.texture->desc().height, c.test, c.aref, c.fst ? 1 : 0, c.clampU ? 1 : 0, c.clampV ? 1 : 0,
                                     c.uvRows[0], c.uvRows[1], c.uvRows[2], c.uvRows[3], c.uvRows[4], c.uvRows[5], c.uvRows[6],
                                     c.uvRows[7], c.uvRows[8]);
                    m_maskBakes.push_back({tile, c}); // (baked this frame, before the rays: the texture lives until then)
                }
                return (tile + 1u) | (c.clampU ? kCutoutClampU : 0u) | (c.clampV ? kCutoutClampV : 0u);
            }

            // the mesh's vertices' texture coordinates (0..1 over the texture) as the draw's vertex program makes them
            const float *texCoords(const Mesh &m, const Cutout &c, uint32_t n, std::vector<float> &out) const
            {
                if (m.uvs3.size() < static_cast<size_t>(n) * 3u)
                    return nullptr;
                out.resize(static_cast<size_t>(n) * 2u);
                const float *r = c.uvRows;
                for (uint32_t i = 0; i < n; ++i)
                {
                    const float x = m.uvs3[i * 3u], y = m.uvs3[i * 3u + 1u], z = m.uvs3[i * 3u + 2u];
                    const float sv = x * r[0] + y * r[3] + z * r[6], tv = x * r[1] + y * r[4] + z * r[7], q = x * r[2] + y * r[5] + z * r[8];
                    if (c.fst)
                    {
                        out[i * 2u] = sv / static_cast<float>(c.texW);
                        out[i * 2u + 1u] = tv / static_cast<float>(c.texH);
                    }
                    else
                    {
                        const float iq = std::fabs(q) > 1e-12f ? 1.0f / q : 0.0f;
                        out[i * 2u] = sv * iq;
                        out[i * 2u + 1u] = tv * iq;
                    }
                }
                return out.data();
            }

            // this frame's new masks (rt.hlsl cs_mask): the texture's alpha through the draw's test, 128 x 128 bits
            void bakeMasks()
            {
                uint32_t i = 0;
                for (const MaskBake &b : m_maskBakes)
                {
                    if (!b.cutout.texture)
                        continue;
                    const uint32_t p[8] = {b.tile, b.cutout.texture->desc().width, b.cutout.texture->desc().height,
                                           b.cutout.test, b.cutout.aref, 0u, 0u, 0u};
                    rhi::Buffer &cb = *m_maskConstants[i++ % kMaskBakesPerFrame];
                    m_dev.updateBuffer(cb, p, sizeof(p));
                    rhi::ComputeBindings mb;
                    mb.constants[1] = &cb;
                    mb.textures[0] = b.cutout.texture;
                    mb.storageBuffers[0] = m_masks.get();
                    m_dev.dispatch(*m_mask, mb, kMaskWords / 64u, 1u);
                }
                m_statMasks += static_cast<uint32_t>(m_maskBakes.size());
                m_maskBakes.clear();
            }

            void releaseBlas(Mesh &m)
            {
                if (m.nodeAt != ~0u)
                    m_nodes.free(m.nodeAt, m.nodeCount);
                if (m.triAt != ~0u)
                    m_tris.free(m.triAt, m.triCount);
                m.nodeAt = m.triAt = ~0u;
                m.nodeCount = m.triCount = 0;
                m.built = false;
            }

            // Space for n nodes / triangles: the least recently used BLASes go until there is
            bool reserve(uint32_t nodes, uint32_t tris, uint32_t &nodeAt, uint32_t &triAt)
            {
                for (int attempt = 0; attempt < 2; ++attempt)
                {
                    nodeAt = m_nodes.alloc(nodes);
                    triAt = nodeAt != ~0u ? m_tris.alloc(tris) : ~0u;
                    if (nodeAt != ~0u && triAt != ~0u)
                        return true;
                    if (nodeAt != ~0u)
                        m_nodes.free(nodeAt, nodes);
                    // evict a quarter of the built BLASes not used this frame, oldest first
                    std::vector<std::pair<uint64_t, Mesh *>> byAge;
                    for (auto &[key, m] : m_meshes)
                        if (m.built && m.lastUsed + 1 < m_frame)
                            byAge.push_back({m.lastUsed, &m});
                    if (byAge.empty())
                        return false;
                    std::sort(byAge.begin(), byAge.end(), [](const auto &a, const auto &b) { return a.first < b.first; });
                    const size_t n = std::max<size_t>(1, byAge.size() / 4);
                    for (size_t i = 0; i < n; ++i)
                        releaseBlas(*byAge[i].second);
                }
                return false;
            }

            // the mesh's BLAS in the pool (built now if it isn't; false: it can't be)
            bool ensureBlas(Mesh &m, uint32_t drawCount, uint32_t cutoutWord = 0, const Cutout *cutout = nullptr)
            {
                m.lastUsed = m_frame;
                // (a mask only ever comes in: a draw of the mesh without one - the second pass of the PS2's two-pass
                // alpha - keeps it)
                const bool maskNew = cutoutWord && m.builtCutout != cutoutWord;
                if (m.built && m.builtCount == drawCount && !maskNew)
                    return true;
                if (m.failed && m.builtCount == drawCount && !maskNew)
                    return false;
                if (m_buildBudget <= 0)
                    return m.built; // next frame (the old BLAS meanwhile)
                const uint32_t word = cutoutWord ? cutoutWord : (m.builtCount == drawCount ? m.builtCutout : 0u);
                releaseBlas(m);
                m.builtCount = drawCount;
                m.builtCutout = word;
                const uint32_t n = std::min<uint32_t>(drawCount, static_cast<uint32_t>(m.positions.size() / 3u));
                const float *uvs = word && cutout ? texCoords(m, *cutout, n, m_uvScratch) : nullptr;
                stripTriangles(reinterpret_cast<const uint8_t *>(m.positions.data()), 12, n, m_tris9,
                               m.colours.empty() ? nullptr : m.colours.data(), uvs, uvs ? word : 0u);
                Blas blas;
                if (!buildBlas(m_tris9, blas))
                {
                    m.failed = true;
                    return false;
                }
                uint32_t nodeAt, triAt;
                if (!reserve(static_cast<uint32_t>(blas.nodes.size()), static_cast<uint32_t>(blas.tris.size()), nodeAt, triAt))
                    return false;
                relocate(blas.nodes, nodeAt, triAt);
                m_dev.updateBufferRange(*m_nodeBuffer, static_cast<size_t>(nodeAt) * sizeof(BvhNode), blas.nodes.data(),
                                        blas.nodes.size() * sizeof(BvhNode));
                m_dev.updateBufferRange(*m_triBuffer, static_cast<size_t>(triAt) * sizeof(BvhTri), blas.tris.data(),
                                        blas.tris.size() * sizeof(BvhTri));
                m.nodeAt = nodeAt;
                m.nodeCount = static_cast<uint32_t>(blas.nodes.size());
                m.triAt = triAt;
                m.triCount = static_cast<uint32_t>(blas.tris.size());
                m.bounds = blas.bounds;
                m.built = true;
                m.failed = false;
                --m_buildBudget;
                ++m_statBuilt;
                return true;
            }

            static bool toObject(const float w[12], float out[12])
            {
                M4 inv;
                if (!invert(fromWorld(w), inv))
                    return false;
                // object = world * inv (row vector): row k of the shader's matrix is column k of inv
                for (int k = 0; k < 3; ++k)
                {
                    out[k * 4 + 0] = static_cast<float>(inv.m[0][k]);
                    out[k * 4 + 1] = static_cast<float>(inv.m[1][k]);
                    out[k * 4 + 2] = static_cast<float>(inv.m[2][k]);
                    out[k * 4 + 3] = static_cast<float>(inv.m[3][k]);
                }
                return true;
            }

            static Aabb worldBounds(const Aabb &b, const float w[12])
            {
                Aabb out;
                for (int c = 0; c < 8; ++c)
                {
                    const float p[3] = {(c & 1) ? b.hi[0] : b.lo[0], (c & 2) ? b.hi[1] : b.lo[1], (c & 4) ? b.hi[2] : b.lo[2]};
                    float q[3];
                    transformPoint(w, p, q);
                    out.grow(q);
                }
                return out;
            }

            float distanceTo(const Aabb &b) const
            {
                double d2 = 0.0;
                for (int k = 0; k < 3; ++k)
                {
                    const double v = m_camera[k] < b.lo[k] ? b.lo[k] - m_camera[k] : m_camera[k] > b.hi[k] ? m_camera[k] - b.hi[k] : 0.0;
                    d2 += v * v;
                }
                return static_cast<float>(std::sqrt(d2));
            }

            static uint64_t placementKey(uint64_t meshKey, const float w[12])
            {
                uint64_t h = meshKey ^ 0x9E3779B97F4A7C15ull;
                uint32_t bits[12];
                std::memcpy(bits, w, sizeof(bits));
                for (uint32_t b : bits)
                    h = (h ^ b) * 0x100000001B3ull;
                return h;
            }

            void addInstance(const float world[12], uint32_t root, const Aabb &objectBounds, float radius)
            {
                const Aabb wb = worldBounds(objectBounds, world);
                if (!wb.valid() || distanceTo(wb) > radius)
                    return;
                GpuInstance gi{};
                if (!toObject(world, gi.toObject))
                    return;
                gi.root = root;
                m_gpuInstances.push_back(gi);
                m_instanceBoxes.push_back(wb);
            }

            void buildScene(FrameView &view, const Preset &ps)
            {
                m_gpuInstances.clear();
                m_instanceBoxes.clear();
                m_buildBudget = 400; // BLAS builds a frame at most (a burst after a teleport spreads over frames)
                takeBuilds();
                const double now = std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
                // the transient meshes (skinned peds): built every frame into the pool's tail
                m_transientNodes.clear();
                m_transientTris.clear();
                std::unordered_set<uint64_t> placed;
                const auto tTransient = Clock::now();
                for (const Instance &in : view.instances)
                {
                    if (in.drop) // an entry the game hid (a level of detail swapped): its object goes
                    {
                        auto it = m_objects.find(matrixKey(in.world));
                        if (it != m_objects.end() && !it->second.building)
                        {
                            freeSlots(it->second.nodeAt, it->second.nodeCount, it->second.triAt, it->second.triCount);
                            m_objects.erase(it);
                            ++m_statFedDrops;
                        }
                        continue;
                    }
                    if (in.fed && (ablate() & 128)) // (checking the feed: its packets left out)
                        continue;
                    if (in.fed)
                        ++m_statFed;
                    else if (in.persistent && (ablate() & 64)) // (checking the feed: the drawn world left out)
                        continue;
                    if (!in.meshKey)
                    {
                        if (!in.vertices || in.stride < 12)
                            continue;
                        // within reach: the first vertex is enough to tell
                        float p[3], q[3];
                        std::memcpy(p, in.vertices, 12);
                        transformPoint(in.world, p, q);
                        const double dx = q[0] - m_camera[0], dy = q[1] - m_camera[1], dz = q[2] - m_camera[2];
                        if (dx * dx + dy * dy + dz * dz > static_cast<double>(ps.pedRange) * ps.pedRange)
                            continue;
                        // into the group of the packets before it when they are one ped's (the same matrix - skinned
                        // peds all share one - and within 3 m of the group's first): a small BLAS per ped, built below.
                        // A BLAS per packet was a thousand builds a frame in a crowd and as many TLAS leaves; one over
                        // all the peds a box over the whole street that every ray had to enter.
                        const uint64_t mk = matrixKey(in.world);
                        bool join = m_transientUsed > 0 && m_transientGroups[m_transientUsed - 1].key == mk;
                        if (join)
                        {
                            const float *f = m_transientGroups[m_transientUsed - 1].first;
                            const float ex = q[0] - f[0], ey = q[1] - f[1], ez = q[2] - f[2];
                            join = ex * ex + ey * ey + ez * ez < 9.0f;
                        }
                        if (!join)
                        {
                            if (m_transientUsed == m_transientGroups.size())
                                m_transientGroups.emplace_back();
                            TransientGroup &fresh = m_transientGroups[m_transientUsed++]; // (its vectors reused)
                            fresh.key = mk;
                            fresh.tris.clear();
                            std::memcpy(fresh.world, in.world, sizeof(fresh.world));
                            std::memcpy(fresh.first, q, sizeof(fresh.first));
                        }
                        TransientGroup &grp = m_transientGroups[m_transientUsed - 1];
                        stripTriangles(in.vertices, in.stride, in.drawCount, m_tris9);
                        grp.tris.insert(grp.tris.end(), m_tris9.begin(), m_tris9.end());
                        ++m_statTransientPackets;
                        continue;
                    }
                    auto it = m_meshes.find(in.meshKey);
                    if (it == m_meshes.end())
                        continue;
                    if (in.persistent) // static: a member of its object
                    {
                        const uint64_t ok = matrixKey(in.world);
                        Object &o = m_objects[ok];
                        if (o.members.empty())
                            std::memcpy(o.world, in.world, sizeof(o.world));
                        o.seen = now;
                        const uint64_t mk = in.meshKey ^ (static_cast<uint64_t>(in.drawCount) << 52);
                        auto [member, fresh] = o.members.try_emplace(mk, Object::Member{in.meshKey, in.drawCount});
                        // a mask comes in (never goes: see ensureBlas); a fed packet's (its texture's alpha, the world's
                        // usual test) only while the member has none - a draw's own test wins
                        const uint32_t word = !in.fed || member->second.cutoutWord == 0 ? maskWord(in.cutout) : 0u;
                        if (word && member->second.cutoutWord != word)
                        {
                            member->second.cutoutWord = word;
                            member->second.cutout = in.cutout;
                            member->second.cutout.texture = nullptr;
                            fresh = true;
                        }
                        if (fresh)
                            ++o.version;
                        continue;
                    }
                    const uint64_t pk = placementKey(in.meshKey, in.world);
                    if (!placed.insert(pk).second)
                        continue; // the same packet at the same place (drawn twice)
                    Mesh &m = it->second;
                    if (ensureBlas(m, in.drawCount, maskWord(in.cutout), &in.cutout))
                        addInstance(in.world, m.nodeAt, m.bounds, ps.radius);
                }
                const auto tBuilds = Clock::now();
                for (size_t gi = 0; gi < m_transientUsed; ++gi)
                {
                    TransientGroup &grp = m_transientGroups[gi];
                    if (grp.tris.empty())
                        continue;
                    m_statTransientTris += grp.tris.size() / kTriFloats;
                    Blas blas;
                    const bool ok = buildBlasFast(grp.tris, blas);
                    grp.tris.clear();
                    if (!ok)
                        continue;
                    const uint32_t nodeAt = m_staticItems + static_cast<uint32_t>(m_transientNodes.size());
                    const uint32_t triAt = m_staticItems + static_cast<uint32_t>(m_transientTris.size());
                    if (m_transientNodes.size() + blas.nodes.size() > m_transientItems ||
                        m_transientTris.size() + blas.tris.size() > m_transientItems)
                        continue;
                    relocate(blas.nodes, nodeAt, triAt);
                    m_transientNodes.insert(m_transientNodes.end(), blas.nodes.begin(), blas.nodes.end());
                    m_transientTris.insert(m_transientTris.end(), blas.tris.begin(), blas.tris.end());
                    addInstance(grp.world, nodeAt, blas.bounds, ps.radius);
                }
                m_statTransientGroups += m_transientUsed;
                m_transientUsed = 0;
                m_statTransientBuildMs += msSince(tBuilds);
                m_statTransientMs += msSince(tTransient);
                // the static objects seen in the last seconds (also those behind the camera, off to the side)
                // Seen in the last 10 s, or - while the pool is less than three quarters full - still within the rays'
                // reach: a building that left the view minutes ago still casts its shadow when the camera turns back
                const double keep = 10.0;
                // (at most 45 s: what the game stopped drawing for good - a far LOD, an object gone - must not stay; and
                // nothing from another area: dropKept)
                const double keepInReach = 45.0;
                const bool roomy = m_tris.used() < m_tris.capacity() / 4u * 3u;
                const bool drop = g_dropKept.exchange(false, std::memory_order_acq_rel);
                if (drop)
                    m_keptLamps.clear();
                for (auto it = m_objects.begin(); it != m_objects.end();)
                {
                    Object &o = it->second;
                    const bool inReach = roomy && o.nodeAt != ~0u && now - o.seen < keepInReach &&
                                         distanceTo(worldBounds(o.bounds, o.world)) < ps.radius;
                    if ((now - o.seen > keep && !o.building && !inReach) || (drop && !o.building))
                    {
                        freeSlots(o.nodeAt, o.nodeCount, o.triAt, o.triCount);
                        it = m_objects.erase(it);
                        continue;
                    }
                    if (o.nodeAt != ~0u)
                        addInstance(o.world, o.nodeAt, o.bounds, ps.radius);
                    // packets not in its BLAS yet: on their own
                    for (const auto &[mk, m] : o.members)
                        if (!o.built.count(mk))
                        {
                            auto mesh = m_meshes.find(m.meshKey);
                            if (mesh != m_meshes.end() && ensureBlas(mesh->second, m.drawCount, m.cutoutWord, &m.cutout))
                                addInstance(o.world, mesh->second.nodeAt, mesh->second.bounds, ps.radius);
                        }
                    if (o.version != o.builtVersion && !o.building && m_jobsInFlight < 2)
                    {
                        submitBuild(it->first, o);
                        ++m_statSubmits;
                    }
                    ++it;
                }
                if (!m_transientNodes.empty())
                {
                    m_dev.updateBufferRange(*m_nodeBuffer, static_cast<size_t>(m_staticItems) * sizeof(BvhNode), m_transientNodes.data(),
                                            m_transientNodes.size() * sizeof(BvhNode));
                    m_dev.updateBufferRange(*m_triBuffer, static_cast<size_t>(m_staticItems) * sizeof(BvhTri), m_transientTris.data(),
                                            m_transientTris.size() * sizeof(BvhTri));
                }
                // the TLAS over the instances (leaves of up to 2)
                Bvh tlas;
                buildBvh(m_instanceBoxes, 2, tlas);
                if (tlas.nodes.empty()) // nothing to hit: a root leaf with no instances and an empty box
                {
                    BvhNode empty{};
                    for (int k = 0; k < 3; ++k)
                        empty.bmin[k] = 1e30f, empty.bmax[k] = -1e30f;
                    empty.b = kLeaf;
                    tlas.nodes.push_back(empty);
                }
                std::vector<GpuInstance> ordered(m_gpuInstances.size());
                for (size_t i = 0; i < ordered.size(); ++i)
                    ordered[i] = m_gpuInstances[tlas.order[i]];
                m_lastInstances = ordered.size();
                if (m_log)
                {
                    std::unordered_map<uint64_t, uint32_t> byMatrix;
                    for (const Instance &in : view.instances)
                        ++byMatrix[placementKey(0, in.world)];
                    uint32_t biggest = 0;
                    for (auto &[k, n] : byMatrix)
                        biggest = std::max(biggest, n);
                    m_lastMatrices = byMatrix.size();
                    m_lastBiggest = biggest;
                }
                upload(m_instBuffer, sizeof(GpuInstance), ordered.data(), ordered.size(), "rt instances");
                upload(m_tlasBuffer, sizeof(BvhNode), tlas.nodes.data(), tlas.nodes.size(), "rt tlas");
            }

            // The game's lights as the rays' lamps: the frame's, and the street lamps seen in the last seconds (the game
            // adds a lamp's light only while the lamp is drawn: one just behind the camera still lights the street).
            // Those that reach into the traced radius, nearest first, at most kMaxLights. Returns how many.
            uint32_t buildLights(const FrameView &view)
            {
                constexpr size_t kMaxLights = 128;
                constexpr double kKeep = 8.0;
                const double now = std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
                std::vector<const PointLight *> all;
                for (const PointLight &l : view.pointLights)
                {
                    if (l.flags & 1u) // a lamp: kept by where it is (to 10 cm)
                    {
                        uint64_t key = 0xCBF29CE484222325ull;
                        for (float v : l.pos)
                            key = (key ^ static_cast<uint64_t>(std::llround(static_cast<double>(v) * 10.0))) * 0x100000001B3ull;
                        KeptLamp &k = m_keptLamps[key];
                        k.light = l;
                        k.seen = now;
                    }
                    else
                        all.push_back(&l);
                }
                for (auto it = m_keptLamps.begin(); it != m_keptLamps.end();)
                {
                    if (now - it->second.seen > kKeep)
                        it = m_keptLamps.erase(it);
                    else
                        all.push_back(&(it++)->second.light);
                }
                const float reach = preset(quality()).radius;
                std::vector<std::pair<float, const PointLight *>> near;
                for (const PointLight *l : all)
                {
                    const float c = l->colour[0] + l->colour[1] + l->colour[2];
                    if (l->radius <= 0.0f || c <= 0.01f || !std::isfinite(c + l->pos[0] + l->pos[1] + l->pos[2]))
                        continue;
                    double d2 = 0.0;
                    for (int k = 0; k < 3; ++k)
                        d2 += (l->pos[k] - m_camera[k]) * (l->pos[k] - m_camera[k]);
                    const float d = static_cast<float>(std::sqrt(d2));
                    if (d - l->radius > reach)
                        continue;
                    near.push_back({d, l});
                }
                std::sort(near.begin(), near.end(), [](const auto &a, const auto &b) { return a.first < b.first; });
                if (near.size() > kMaxLights)
                    near.resize(kMaxLights);
                m_gpuLights.clear();
                // light units (0..255, 128 = the GS's 1.0) at the light: the game's 0..1 colour x 255 x strength - street
                // lamps 0.9, headlights 0.35, a vehicle's other lights (tail, brake: small, close to the body) 0.25
                for (const auto &[d, l] : near)
                {
                    const float strength = (l->flags & 1u) ? 0.9f : l->type == 1u ? 0.35f : 0.25f;
                    GpuLight g{};
                    for (int k = 0; k < 3; ++k)
                    {
                        g.posRadius[k] = l->pos[k];
                        g.colour[k] = l->colour[k] * 255.0f * strength;
                    }
                    g.posRadius[3] = l->radius;
                    const float dl = std::sqrt(l->dir[0] * l->dir[0] + l->dir[1] * l->dir[1] + l->dir[2] * l->dir[2]);
                    if (l->type == 1u && dl > 1e-3f) // a headlight: the game puts it at the car's centre; from the front
                    {
                        for (int k = 0; k < 3; ++k)
                        {
                            g.dir[k] = l->dir[k] / dl;
                            g.posRadius[k] += g.dir[k] * 2.6f;
                        }
                        g.colour[3] = 1.0f;
                        g.dir[3] = 0.6f; // the cone's edge (~53 degrees off its axis)
                    }
                    m_gpuLights.push_back(g);
                }
                upload(m_lightBuffer, sizeof(GpuLight), m_gpuLights.data(), m_gpuLights.size(), "rt lights");
                return static_cast<uint32_t>(m_gpuLights.size());
            }

            // A per-frame structured buffer, grown in steps (the shader follows the TLAS from its root: the tail is never read)
            void upload(std::unique_ptr<rhi::Buffer> &buf, size_t stride, const void *data, size_t count, const char *name)
            {
                const size_t bytes = std::max<size_t>(count, 1) * stride;
                if (!buf || buf->desc().size < bytes)
                {
                    rhi::BufferDesc bd;
                    bd.usage = rhi::BufferUsage::Storage;
                    bd.dynamic = true;
                    bd.stride = static_cast<uint32_t>(stride);
                    bd.size = std::max<size_t>(bytes + bytes / 2, 4096 * stride);
                    bd.name = name;
                    buf = m_dev.createBuffer(bd);
                }
                if (count)
                    m_dev.updateBuffer(*buf, data, count * stride);
                else
                {
                    std::vector<uint8_t> zero(stride, 0);
                    m_dev.updateBuffer(*buf, zero.data(), stride);
                }
            }

            rhi::Device &m_dev;
            uint64_t m_frame = 0;
            bool m_log = false;
            std::unordered_map<uint64_t, Mesh> m_meshes;
            std::unordered_map<uint64_t, Object> m_objects;
            std::thread m_worker;
            std::mutex m_jobMutex;
            std::condition_variable m_jobCv;
            std::deque<Job> m_jobs;
            std::vector<Done> m_done;
            bool m_stop = false;
            int m_jobsInFlight = 0;
            uint32_t m_statObjects = 0, m_statSubmits = 0;
            SlotPool m_nodes, m_tris;
            uint32_t m_staticItems = 0, m_transientItems = 0;
            int m_buildBudget = 0;
            std::vector<float> m_tris9;
            std::vector<BvhNode> m_transientNodes;
            std::vector<BvhTri> m_transientTris;
            std::vector<GpuInstance> m_gpuInstances;
            std::vector<Aabb> m_instanceBoxes;
            std::unique_ptr<rhi::Buffer> m_nodeBuffer, m_triBuffer, m_instBuffer, m_tlasBuffer, m_lightBuffer, m_exposure, m_constants,
                m_filterConstants[3];
            std::unique_ptr<rhi::Pipeline> m_trace[2], m_bounce[2], m_temporal[2], m_filter, m_composite[4][2];
            std::unique_ptr<rhi::Sampler> m_linear;
            std::unique_ptr<rhi::Texture> m_albedo, m_baked, m_normal, m_gbDepth;
            std::unique_ptr<rhi::Texture> m_traced, m_history[2], m_filtered[2];
            std::unique_ptr<rhi::Texture> m_tracedLocal, m_historyLocal[2], m_filteredLocal[2];
            std::unique_ptr<rhi::Texture> m_tracedBounce, m_historyBounce[2], m_filteredBounce[2];
            struct KeptLamp
            {
                PointLight light;
                double seen = 0.0;
            };
            std::unordered_map<uint64_t, KeptLamp> m_keptLamps; // street lamps seen lately (by position)
            std::vector<GpuLight> m_gpuLights;
            std::unordered_map<uint64_t, uint32_t> m_maskTiles; // texture + test -> tile
            std::vector<MaskBake> m_maskBakes;
            uint32_t m_maskNext = 0, m_statMasks = 0;
            bool m_maskFullSaid = false;
            std::unique_ptr<rhi::Buffer> m_masks, m_maskConstants[kMaskBakesPerFrame];
            std::unique_ptr<rhi::Pipeline> m_mask;
            std::vector<float> m_uvScratch;
            struct TransientGroup
            {
                uint64_t key = 0;     // its matrix's
                float world[12] = {};
                float first[3] = {};  // its first packet's first vertex (world)
                std::vector<float> tris;
            };
            std::vector<TransientGroup> m_transientGroups; // this frame's: the first m_transientUsed
            size_t m_transientUsed = 0;
            uint64_t m_statTransientGroups = 0;
            uint64_t m_statFed = 0, m_statFedDrops = 0; // packets rebuilt from the game's world list; objects it hid
            uint64_t m_statTransientPackets = 0, m_statTransientTris = 0;
            double m_statTransientMs = 0.0, m_statTransientBuildMs = 0.0;
            int m_historyIndex = 0;
            bool m_reset = true;
            Lights m_lights;
            M4 m_pixelToWorld, m_worldToPixel, m_prevWorldToPixel;
            double m_camera[3] = {}, m_prevCamera[3] = {};
            bool m_havePrev = false;
            // VCS_RT_LOG
            size_t m_lastInstances = 0, m_lastMatrices = 0;
            uint32_t m_lastBiggest = 0;
            uint32_t m_statBuilt = 0;
            double m_statScene = 0.0, m_statTotal = 0.0;
            uint64_t m_statFrames = 0;
            Clock::time_point m_statAt = Clock::now();
        };
    }

    void setMode(int m) { g_mode.store(std::clamp(m, 0, 2), std::memory_order_relaxed); }
    int mode() { return g_mode.load(std::memory_order_relaxed); }
    void setQuality(int q) { g_quality.store(std::clamp(q, 0, 3), std::memory_order_relaxed); }
    int quality() { return g_quality.load(std::memory_order_relaxed); }
    void setOriginalLight(int p) { g_original.store(std::clamp(p, 0, 100), std::memory_order_relaxed); }
    int originalLight() { return g_original.load(std::memory_order_relaxed); }
    bool supported() { return g_supported.load(std::memory_order_relaxed); }
    float reach() { return preset(quality()).radius; }
    void dropKept() { g_dropKept.store(true, std::memory_order_release); }
    void lastCamera(float out[3])
    {
        for (int k = 0; k < 3; ++k)
            out[k] = g_camera[k].load(std::memory_order_relaxed);
    }
    void setDebugView(int v) { g_debugView.store(std::clamp(v, 0, 9), std::memory_order_relaxed); }
    void setAblate(int mask) { g_ablate.store(std::clamp(mask, 0, 255), std::memory_order_relaxed); }
    int ablate()
    {
        const int v = g_ablate.load(std::memory_order_relaxed);
        return v >= 0 ? v : std::clamp(envInt("VCS_RT_ABLATE", 0), 0, 255);
    }
    int debugView()
    {
        const int v = g_debugView.load(std::memory_order_relaxed);
        return v >= 0 ? v : std::clamp(envInt("VCS_RT_DEBUG", 0), 0, 9);
    }

    std::unique_ptr<Lighting> Lighting::create(rhi::Device &device)
    {
        auto l = std::make_unique<LightingImpl>(device);
        const bool ok = device.backend() != rhi::Backend::Null && l->init();
        g_supported.store(ok, std::memory_order_relaxed);
        if (!ok)
            return nullptr;
        return l;
    }
}
