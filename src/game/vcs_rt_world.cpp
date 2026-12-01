// The ray-traced lighting's world feed - see game/vcs_rt_world.h.
#include "game/vcs_rt_world.h"

#include "game/vcs_hle_world.h"
#include "ps2_runtime.h"
#include "ps2_runtime_macros.h"
#include "render/rt/rt_lighting.h"
#include "runtime/gs/gs_backend.h"
#include "runtime/gs/gs_frontend.h"
#include "runtime/ps2_hle_survey.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <iterator>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace vcs::rtworld
{
    namespace
    {
        // The world (game-internals.md 6b / 6p): the level object (pointer at 0x48F4F8) has the current hex cell at
        // +0x248; the cell's draw lists at *(cell + 0x20) + 8: nine pointers bounding eight groups of 0x50-byte entries
        // (the walk's passes: groups 0-3, 4-5, 6-7). An entry: +0 its id (bit 15: hidden - the walk skips it; ids below
        // 0x20 are moving parts whose matrices the walk sets each frame), +2 its geometry resource (the table at
        // **(level + 0x1C), 12 bytes each, +0 the resource), +4..+0xA the bounding sphere as half floats (the map's
        // coordinates: centre x y z, radius), +0xC a matrix pointer (0: the matrix at +0x10 - 4 x 4 floats, relative to
        // the current cell's origin as the draws are). Its draw is FUN_00240ED8 -> FUN_002409C8.
        constexpr uint32_t kWorldWalk = 0x0023E748u;
        constexpr uint32_t kCameraPos = 0x006F4500u; // TheCamera (0x6F44D0) + 0x30: the map's coordinates
        constexpr uint32_t kCurrArea = 0x00489F7Cu;  // CGame::currArea
        constexpr uint32_t kRam = 0x02000000u;
        PS2Runtime::RecompiledFunction g_origWalk = nullptr;
        const uint8_t *g_ram = nullptr;

        uint32_t rd32(uint32_t a)
        {
            uint32_t v;
            std::memcpy(&v, g_ram + (a & 0x01FFFFFCu), 4);
            return v;
        }
        uint16_t rd16(uint32_t a)
        {
            uint16_t v;
            std::memcpy(&v, g_ram + (a & 0x01FFFFFEu), 2);
            return v;
        }
        float rdf(uint32_t a)
        {
            float v;
            std::memcpy(&v, g_ram + (a & 0x01FFFFFCu), 4);
            return v;
        }
        bool inRam(uint32_t a, uint32_t bytes) { return a >= 0x100000u && a < kRam && bytes <= kRam - a; }

        // the game's half -> float (FUN_00471E20): no denormals, no infinities
        float halfToFloat(uint16_t h)
        {
            uint32_t bits;
            if ((h & 0x7FFFu) == 0u)
                bits = static_cast<uint32_t>(h) << 16;
            else
                bits = (static_cast<uint32_t>(h >> 15) << 31) | ((((h >> 10) & 0x1Fu) + 0x70u) << 23) | (static_cast<uint32_t>(h & 0x3FFu) << 13);
            float f;
            std::memcpy(&f, &bits, 4);
            return f;
        }

        // ---- a geometry resource, decoded ------------------------------------------------------------------------------
        // FUN_002409C8's view of it: +0 the part count, +2 the data's offset from +4; the parts from +4, 0x18 bytes each:
        // +0 a word (qwc = word >> 5: the part's block, REFed by the world draw FUN_002F7EB0; bit 0 a depth bias), +4 the
        // material (a resource: a texture - +8 its pixels, the raster; +0xC log2 width / height in bits 0-5 / 6-11, clamp
        // u / v in bits 18 / 19), +6 / +8 the texture scale (half floats, doubled: FUN_0023C728 makes the texture matrix,
        // VU 44-46, from them), +0xC..+0x16 the part's box (shorts). A block is the world packets' VIF stream
        // (game-internals.md 6i "A world block"): per packet UNPACK V4-32 -> 0 (the header: count in z), STMASK / STROW,
        // UNPACK V3-16 -> 1 (positions, w from ROW), STMASK / STROW, UNPACK V2-8 -> 0x48 (texture coordinates, z / w from
        // ROW), UNPACK V4-5 -> 0x8F (colours), MSCAL 6 (the world program 0x0030).
        struct Packet
        {
            uint64_t key = 0;
            uint32_t count = 0, drawCount = 0;
            std::vector<uint8_t> vertices; // count x 32 bytes: vs_world's (float3 position, float3 uv, rgba, 0)
            uint32_t raster = 0;
            uint16_t texW = 0, texH = 0;
            float uvRows[9] = {};
            bool clampU = false, clampV = false;
        };
        struct Geometry
        {
            uint64_t hash = 0;
            uint32_t bytes = 0;
            bool ok = false;
            std::vector<Packet> packets;
        };

        uint64_t fnv(uint32_t a, uint32_t bytes)
        {
            uint64_t h = 0xCBF29CE484222325ull ^ bytes;
            const uint8_t *p = g_ram + a;
            uint32_t i = 0;
            for (; i + 8u <= bytes; i += 8u)
            {
                uint64_t w;
                std::memcpy(&w, p + i, 8);
                h = (h ^ w) * 0x100000001B3ull;
            }
            for (; i < bytes; ++i)
                h = (h ^ p[i]) * 0x100000001B3ull;
            return h;
        }

        // The geometry's extent in memory (header, parts, their blocks); 0: not a plausible geometry
        uint32_t geometryBytes(uint32_t geo)
        {
            if (!inRam(geo, 4u))
                return 0u;
            const uint32_t parts = rd16(geo), dataOff = rd16(geo + 2u);
            if (!parts || parts > 512u || dataOff < parts * 0x18u)
                return 0u;
            uint32_t bytes = 4u + dataOff;
            for (uint32_t p = 0; p < parts; ++p)
            {
                const uint32_t qwc = rd32(geo + 4u + p * 0x18u) >> 5;
                if (!qwc || qwc > 4096u)
                    return 0u;
                bytes += qwc * 16u;
            }
            return bytes <= (1u << 20) && inRam(geo, bytes) ? bytes : 0u;
        }

        // A part's VIF stream into VU memory (as the VIF does: masks, ROW, modes; cycles of one), a packet at each MSCAL.
        // Anything else - another program, an unmasked V2 / V3 (its untouched lanes would be whatever the VU held),
        // write-protected lanes, a cycle other than 1 / 1 - makes the geometry unusable (`false`).
        bool decodePart(uint32_t at, uint32_t bytes, const Packet &material, std::vector<Packet> &out)
        {
            static thread_local std::vector<int32_t> vu(1024u * 4u);
            int32_t row[4] = {}, col[4] = {};
            uint32_t mask = 0, mode = 0;
            uint32_t numPos = 0, numUv = 0, numCol = 0, addrPos = ~0u, addrUv = ~0u, addrCol = ~0u;
            const uint32_t end = at + bytes;
            uint32_t a = at;
            while (a + 4u <= end)
            {
                const uint32_t code = rd32(a);
                const uint32_t cmd = (code >> 24) & 0x7Fu, imm = code & 0xFFFFu;
                uint32_t num = (code >> 16) & 0xFFu;
                a += 4u;
                if ((cmd & 0x60u) == 0x60u) // UNPACK
                {
                    if (!num)
                        num = 256u;
                    const bool masked = (cmd & 0x10u) != 0u;
                    const uint32_t vn = (cmd >> 2) & 3u, vl = cmd & 3u;
                    if (vl == 3u && vn != 3u)
                        return false;
                    const uint32_t elemBits = vl == 3u ? 16u : (32u >> vl) * (vn + 1u);
                    const uint32_t dataBytes = (num * elemBits + 31u) / 32u * 4u;
                    if (a + dataBytes > end)
                        return false;
                    const uint32_t addr = imm & 0x3FFu;
                    const bool usn = (imm & 0x4000u) != 0u;
                    if ((vn == 1u || vn == 2u) && !masked)
                        return false;
                    for (uint32_t j = 0; j < num; ++j)
                    {
                        int32_t v[4] = {};
                        if (vl == 3u) // V4-5: RGBA 5551
                        {
                            const uint32_t w = rd16(a + j * 2u);
                            v[0] = static_cast<int32_t>((w & 0x1Fu) << 3);
                            v[1] = static_cast<int32_t>(((w >> 5) & 0x1Fu) << 3);
                            v[2] = static_cast<int32_t>(((w >> 10) & 0x1Fu) << 3);
                            v[3] = static_cast<int32_t>(((w >> 15) & 1u) << 7);
                        }
                        else
                        {
                            const uint32_t comps = vn + 1u, compBytes = 4u >> vl;
                            for (uint32_t k = 0; k < comps; ++k)
                            {
                                const uint32_t ea = a + (j * comps + k) * compBytes;
                                int32_t x;
                                if (vl == 0u)
                                    x = static_cast<int32_t>(rd32(ea));
                                else if (vl == 1u)
                                    x = usn ? static_cast<int32_t>(rd16(ea)) : static_cast<int32_t>(static_cast<int16_t>(rd16(ea)));
                                else
                                {
                                    const uint8_t b = g_ram[ea & 0x01FFFFFFu];
                                    x = usn ? static_cast<int32_t>(b) : static_cast<int32_t>(static_cast<int8_t>(b));
                                }
                                v[k] = x;
                            }
                            if (vn == 0u)
                                v[1] = v[2] = v[3] = v[0];
                        }
                        int32_t *q = &vu[((addr + j) & 0x3FFu) * 4u];
                        for (uint32_t k = 0; k < 4u; ++k)
                        {
                            const uint32_t m = masked ? (mask >> (k * 2u)) & 3u : 0u; // (cycles of one: the mask's first row)
                            if (m == 3u)
                                return false;
                            if (m == 1u)
                                q[k] = row[k];
                            else if (m == 2u)
                                q[k] = col[k];
                            else if (mode == 1u)
                                q[k] = v[k] + row[k];
                            else if (mode == 2u)
                                q[k] = row[k] = v[k] + row[k];
                            else
                                q[k] = v[k];
                        }
                    }
                    a += dataBytes;
                    if (vn == 2u && vl == 1u)
                        numPos = num, addrPos = addr;
                    else if (vn == 1u && vl == 2u)
                        numUv = num, addrUv = addr;
                    else if (vl == 3u)
                        numCol = num, addrCol = addr;
                    continue;
                }
                switch (cmd)
                {
                case 0x00: case 0x02: case 0x03: case 0x04: case 0x06: case 0x07: case 0x10: case 0x11: case 0x13:
                    break; // NOP, OFFSET, BASE, ITOP, MSKPATH3, MARK, FLUSHE, FLUSH, FLUSHA
                case 0x01: // STCYCL
                    if ((imm & 0xFFu) != ((imm >> 8) & 0xFFu))
                        return false;
                    break;
                case 0x05:
                    mode = imm & 3u;
                    break;
                case 0x20:
                    if (a + 4u > end)
                        return false;
                    mask = rd32(a);
                    a += 4u;
                    break;
                case 0x30:
                case 0x31:
                    if (a + 16u > end)
                        return false;
                    for (int k = 0; k < 4; ++k)
                        (cmd == 0x30 ? row : col)[k] = static_cast<int32_t>(rd32(a + 4u * k));
                    a += 16u;
                    break;
                case 0x14:
                case 0x15: // MSCAL / MSCALF: the world program (0x0030) draws the packet
                {
                    if (imm != 6u)
                        return false;
                    const int32_t *h = &vu[0];
                    const uint32_t count = static_cast<uint32_t>(h[2]);
                    if (count == 0u || count > 256u)
                        return false; // (the native draw takes none of these either)
                    if (addrPos != 1u || addrUv != 0x48u || addrCol != 0x8Fu || numPos != count || numUv != count || numCol != count)
                        return false;
                    Packet p = material;
                    p.count = count;
                    p.drawCount = std::min(static_cast<uint32_t>(h[3]), count);
                    const auto *qw = reinterpret_cast<const int32_t(*)[4]>(vu.data());
                    p.key = vcs::hleworld::worldMeshKey(qw + 1, qw + 0x48, qw + 0x8F, count);
                    p.vertices.resize(size_t(count) * 32u);
                    for (uint32_t i = 0; i < count; ++i)
                    {
                        const int32_t *pos = qw[1 + i], *uv = qw[0x48 + i], *c = qw[0x8F + i];
                        float f[6] = {static_cast<float>(pos[0]), static_cast<float>(pos[1]), static_cast<float>(pos[2]),
                                      static_cast<float>(uv[0]),  static_cast<float>(uv[1]),  static_cast<float>(uv[2])};
                        uint8_t *v = p.vertices.data() + size_t(i) * 32u;
                        std::memcpy(v, f, 24);
                        const uint32_t rgba = (uint32_t(c[0]) & 0xFFu) | ((uint32_t(c[1]) & 0xFFu) << 8) | ((uint32_t(c[2]) & 0xFFu) << 16) |
                                              ((uint32_t(c[3]) & 0xFFu) << 24);
                        std::memcpy(v + 24, &rgba, 4);
                        std::memset(v + 28, 0, 4);
                    }
                    if (p.drawCount >= 3u)
                        out.push_back(std::move(p));
                    numPos = numUv = numCol = 0;
                    break;
                }
                default:
                    return false; // MPG, DIRECT, ... - not a world block
                }
            }
            return true;
        }

        std::shared_ptr<const Geometry> decode(uint32_t geo, uint32_t resTable, uint32_t bytes, uint64_t hash)
        {
            auto g = std::make_shared<Geometry>();
            g->hash = hash;
            g->bytes = bytes;
            const uint32_t parts = rd16(geo), dataOff = rd16(geo + 2u);
            uint32_t data = geo + 4u + dataOff;
            float inv255;
            const uint32_t inv255Bits = 0x3B808081u; // (as the native draw scales the texture rows)
            std::memcpy(&inv255, &inv255Bits, 4);
            g->ok = true;
            for (uint32_t pi = 0; pi < parts && g->ok; ++pi)
            {
                const uint32_t pa = geo + 4u + pi * 0x18u;
                const uint32_t qwc = rd32(pa) >> 5;
                // the material: its raster, size, clamping; the texture matrix FUN_0023C728 makes (scale s, offset
                // -floor(s / 2) unless clamped), as the native draw's texture rows (/ 255)
                Packet material;
                const uint16_t mat = rd16(pa + 4u);
                const uint32_t tex = mat != 0xFFFFu ? rd32(resTable + mat * 0xCu) : 0u;
                if (tex && inRam(tex, 16u))
                {
                    const uint32_t flags = rd32(tex + 0xCu);
                    const uint32_t lw = flags & 0x3Fu, lh = (flags >> 6) & 0x3Fu;
                    if (lw <= 11u && lh <= 11u)
                    {
                        material.raster = rd32(tex + 8u);
                        material.texW = static_cast<uint16_t>(1u << lw);
                        material.texH = static_cast<uint16_t>(1u << lh);
                        material.clampU = ((flags >> 18) & 1u) != 0u;
                        material.clampV = ((flags >> 19) & 1u) != 0u;
                        const float hu = halfToFloat(rd16(pa + 6u)), hv = halfToFloat(rd16(pa + 8u));
                        const float su = hu + hu, sv = hv + hv;
                        const float ou = material.clampU ? 0.0f : -std::floor(su * 0.5f);
                        const float ov = material.clampV ? 0.0f : -std::floor(sv * 0.5f);
                        const float rows[9] = {su, 0.0f, 0.0f, 0.0f, sv, 0.0f, ou, ov, 1.0f};
                        for (int k = 0; k < 9; ++k)
                            material.uvRows[k] = rows[k] * inv255;
                    }
                }
                g->ok = decodePart(data, qwc * 16u, material, g->packets);
                data += qwc * 16u;
            }
            if (!g->ok)
                g->packets.clear();
            return g;
        }

        // ---- the feed --------------------------------------------------------------------------------------------------
        struct Fed
        {
            float world[12];
            std::shared_ptr<const Geometry> geo; // null: drop the object at `world`
        };
        std::mutex g_mutex;
        std::vector<Fed> g_pending; // game thread -> GS stage
        std::atomic<bool> g_any{false};

        // the world program's scale / offset (VU 42 / 43) from a world draw (GS stage -> game thread)
        std::mutex g_scaleMutex;
        bool g_haveScale = false;
        float g_scale[4] = {}, g_offset[4] = {};

        struct Scheduled // an entry fed while within reach
        {
            double fedAt = 0.0, seenAt = 0.0;
            float world[12] = {};
        };

        struct State
        {
            std::unordered_map<uint32_t, std::shared_ptr<const Geometry>> geometry; // by guest address
            std::unordered_map<uint64_t, Scheduled> scheduled;                    // by entry, geometry and matrix
            uint32_t area = ~0u;
            double cleanedAt = 0.0;
            // VCS_RT_LOG
            double loggedAt = 0.0;
            uint64_t walks = 0, entries = 0, inReach = 0, fed = 0, packets = 0, decodes = 0, unusable = 0, drops = 0;
            double ms = 0.0, maxMs = 0.0; // the game thread's time in the feed
        } g_state;

        bool enabled()
        {
            static const bool on = !(std::getenv("VCS_RT_WORLD") && std::getenv("VCS_RT_WORLD")[0] == '0');
            return on;
        }
        bool logOn()
        {
            static const bool on = std::getenv("VCS_RT_LOG") && std::atoi(std::getenv("VCS_RT_LOG")) > 0;
            return on;
        }

        uint64_t entryKey(uint32_t e, uint32_t geo, const float rows[16])
        {
            uint64_t h = (static_cast<uint64_t>(geo) << 32 | e) * 0x9E3779B97F4A7C15ull;
            uint32_t bits[16];
            std::memcpy(bits, rows, sizeof(bits));
            for (uint32_t b : bits)
                h = (h ^ b) * 0x100000001B3ull;
            return h;
        }

        void feed(uint32_t level)
        {
            State &st = g_state;
            const double now = std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
            const uint32_t area = rd32(kCurrArea);
            if (!rtl::recording() || area != st.area)
            {
                st.scheduled.clear(); // (turned on again, another area: everything anew - the rays dropped what they kept)
                st.area = area;
                if (!rtl::recording())
                    return;
            }
            float scale[4], offset[4];
            {
                std::lock_guard<std::mutex> lock(g_scaleMutex);
                if (!g_haveScale)
                    return; // no world draw yet
                std::memcpy(scale, g_scale, sizeof(scale));
                std::memcpy(offset, g_offset, sizeof(offset));
            }
            if (!inRam(level, 0x260u))
                return;
            const uint32_t cell = rd32(level + 0x248u), tablePtr = rd32(level + 0x1Cu);
            if (!inRam(cell, 0x24u) || !inRam(tablePtr, 4u))
                return;
            const uint32_t resTable = rd32(tablePtr), header = rd32(cell + 0x20u);
            if (!inRam(resTable, 12u) || !inRam(header, 0x2Cu))
                return;
            float cam[3];
            for (int k = 0; k < 3; ++k)
                cam[k] = rdf(kCameraPos + 4u * k);
            // within the rays' reach, and a margin: a tall building just beyond it still shades the ground within
            const float reach = rtl::reach() + 60.0f;
            // a few seconds apart per entry (the rays keep an object 10 s); a burst - a teleport, a new cell - spreads out
            // over frames (each new packet is a mesh to mirror and, until its object is rebuilt, a small BLAS of its own:
            // 1500 a frame doubled the hitches of a fast flight over the city)
            constexpr double kRefeed = 4.0;
            constexpr uint32_t kMaxDecodes = 8, kMaxPackets = 400;
            uint32_t decodes = 0, packets = 0;
            std::vector<Fed> out;
            ++st.walks;
            for (uint32_t grp = 0; grp < 8u; ++grp)
            {
                const uint32_t first = rd32(header + 8u + grp * 4u), last = rd32(header + 12u + grp * 4u);
                if (!first || last < first || (last - first) % 0x50u || !inRam(first, last - first))
                    continue;
                for (uint32_t e = first; e < last; e += 0x50u)
                {
                    ++st.entries;
                    const uint16_t id = rd16(e), res = rd16(e + 2u);
                    if ((id & 0x7FFFu) < 0x20u || !res)
                        continue; // a moving part (the walk sets its matrix: drawn every frame), or nothing
                    const float c[3] = {halfToFloat(rd16(e + 4u)), halfToFloat(rd16(e + 6u)), halfToFloat(rd16(e + 8u))};
                    const float r = halfToFloat(rd16(e + 0xAu));
                    if (!(r < 500.0f)) // the level's far model (a radius of 1800 m): drawn anyway, and not for near shadows
                        continue;
                    const float dx = c[0] - cam[0], dy = c[1] - cam[1], dz = c[2] - cam[2];
                    if (!(std::sqrt(dx * dx + dy * dy + dz * dz) - r < reach))
                        continue;
                    const uint32_t geo = rd32(resTable + res * 0xCu);
                    const uint32_t ov = rd32(e + 0xCu), m = ov ? ov : e + 0x10u;
                    if (!geo || !inRam(m, 64u))
                        continue;
                    float rows[16];
                    std::memcpy(rows, g_ram + m, sizeof(rows));
                    const uint64_t key = entryKey(e, geo, rows);
                    auto sit = st.scheduled.find(key);
                    if (id & 0x8000u) // hidden (a level of detail swapped out): what was fed of it goes
                    {
                        if (sit != st.scheduled.end())
                        {
                            Fed f{};
                            std::memcpy(f.world, sit->second.world, sizeof(f.world));
                            out.push_back(std::move(f));
                            st.scheduled.erase(sit);
                            ++st.drops;
                        }
                        continue;
                    }
                    ++st.inReach;
                    if (sit != st.scheduled.end())
                    {
                        sit->second.seenAt = now;
                        if (now - sit->second.fedAt < kRefeed)
                            continue;
                    }
                    if (packets >= kMaxPackets)
                        continue;
                    // the geometry, decoded once while its bytes stay the same (cells stream into the same memory)
                    const uint32_t bytes = geometryBytes(geo);
                    if (!bytes)
                        continue;
                    const uint64_t hash = fnv(geo, bytes);
                    auto git = st.geometry.find(geo);
                    if (git == st.geometry.end() || git->second->hash != hash || git->second->bytes != bytes)
                    {
                        if (decodes >= kMaxDecodes)
                            continue;
                        ++decodes;
                        ++st.decodes;
                        auto g = decode(geo, resTable, bytes, hash);
                        if (!g->ok)
                            ++st.unusable;
                        git = st.geometry.insert_or_assign(geo, std::move(g)).first;
                    }
                    if (!git->second->ok || git->second->packets.empty())
                        continue;
                    Fed f;
                    if (!vcs::hleworld::worldMatrix(rows, scale, offset, f.world))
                        continue;
                    f.geo = git->second;
                    packets += static_cast<uint32_t>(f.geo->packets.size());
                    Scheduled &s = st.scheduled[key];
                    s.fedAt = s.seenAt = now;
                    std::memcpy(s.world, f.world, sizeof(s.world));
                    out.push_back(std::move(f));
                    ++st.fed;
                    st.packets += git->second->packets.size();
                }
            }
            // entries no longer listed or within reach: forgotten (the rays let their objects go by themselves)
            if (now - st.cleanedAt > 2.0)
            {
                st.cleanedAt = now;
                for (auto it = st.scheduled.begin(); it != st.scheduled.end();)
                    it = now - it->second.seenAt > 8.0 ? st.scheduled.erase(it) : std::next(it);
                if (st.geometry.size() > 4096u)
                    st.geometry.clear();
            }
            if (!out.empty())
            {
                std::lock_guard<std::mutex> lock(g_mutex);
                if (g_pending.size() < 8192u)
                    for (Fed &f : out)
                        g_pending.push_back(std::move(f));
                g_any.store(true, std::memory_order_release);
            }
            if (logOn() && now - st.loggedAt > 5.0)
            {
                const double w = st.walks ? static_cast<double>(st.walks) : 1.0;
                std::fprintf(stderr, "[rt] world feed: %.0f entries a frame, %.0f within reach; %.1f fed a frame (%.0f packets), %llu "
                                     "geometries decoded (%llu unusable), %llu hidden ones dropped; %zu scheduled; game thread %.3f ms a "
                                     "frame (at most %.2f)\n",
                             double(st.entries) / w, double(st.inReach) / w, double(st.fed) / w, double(st.packets) / w,
                             static_cast<unsigned long long>(st.decodes), static_cast<unsigned long long>(st.unusable),
                             static_cast<unsigned long long>(st.drops), st.scheduled.size(), st.ms / w, st.maxMs);
                st.loggedAt = now;
                st.walks = st.entries = st.inReach = st.fed = st.packets = st.decodes = st.unusable = st.drops = 0;
                st.ms = st.maxMs = 0.0;
            }
        }

        PS2_GUEST_CC void worldWalk(uint8_t *rdram, R5900Context *ctx, PS2Runtime *runtime)
        {
            if (GPR_U32(ctx, 5) == 0u) // the first of the frame's three passes
            {
                const auto t0 = std::chrono::steady_clock::now();
                feed(GPR_U32(ctx, 4));
                if (logOn())
                {
                    const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
                    g_state.ms += ms;
                    g_state.maxMs = std::max(g_state.maxMs, ms);
                }
            }
            g_origWalk(rdram, ctx, runtime);
        }
    }

    void install(PS2Runtime &runtime)
    {
        g_ram = runtime.memory().getRDRAM();
        if (!enabled())
            return;
        if ((g_origWalk = runtime.lookupFunction(kWorldWalk)))
            runtime.replaceFunction(kWorldWalk, &worldWalk);
        else
            std::fprintf(stderr, "[rt] world walk 0x%x not found: the rays see only what the game draws\n", kWorldWalk);
    }

    void noteScaleOffset(const float scale[4], const float offset[4])
    {
        std::lock_guard<std::mutex> lock(g_scaleMutex);
        g_haveScale = true;
        std::memcpy(g_scale, scale, sizeof(g_scale));
        std::memcpy(g_offset, offset, sizeof(g_offset));
    }

    namespace
    {
        // VCS_RT_LOG (GS stage only): where the feed put each mesh, against the game's own draws of it
        struct FedAt
        {
            std::array<float, 12> world;
            uint64_t bytesHash;
        };
        std::unordered_map<uint64_t, FedAt> g_fedAt;
        uint64_t g_drawn = 0, g_drawnFed = 0, g_drawnSame = 0, g_drawnSameBytes = 0;
        uint64_t bytesHash(const void *p, size_t n)
        {
            uint64_t h = 0xCBF29CE484222325ull;
            for (size_t i = 0; i < n; ++i)
                h = (h ^ static_cast<const uint8_t *>(p)[i]) * 0x100000001B3ull;
            return h;
        }
        auto g_drawnLogAt = std::chrono::steady_clock::now();
    }

    void noteDrawn(uint64_t meshKey, const float world[12], const void *vertices, uint32_t bytes)
    {
        ++g_drawn;
        auto it = g_fedAt.find(meshKey);
        if (it != g_fedAt.end())
        {
            ++g_drawnFed;
            bool same = true;
            for (int k = 0; k < 12 && same; ++k) // (to a millimetre, as the rays' objects are keyed)
                same = std::llround(static_cast<double>(it->second.world[k]) * 1024.0) == std::llround(static_cast<double>(world[k]) * 1024.0);
            g_drawnSame += same ? 1u : 0u; // (a mesh several entries place - instanced - counts as elsewhere)
            g_drawnSameBytes += vertices && bytesHash(vertices, bytes) == it->second.bytesHash ? 1u : 0u;
        }
        const auto now = std::chrono::steady_clock::now();
        if (now - g_drawnLogAt > std::chrono::seconds(5))
        {
            g_drawnLogAt = now;
            std::fprintf(stderr, "[rt] world feed vs the game's draws: %llu world packets drawn, %.1f %% of them fed too, %.1f %% of those at "
                                 "the same place, %.1f %% with the same vertices\n",
                         static_cast<unsigned long long>(g_drawn), g_drawn ? 100.0 * double(g_drawnFed) / double(g_drawn) : 0.0,
                         g_drawnFed ? 100.0 * double(g_drawnSame) / double(g_drawnFed) : 0.0,
                         g_drawnFed ? 100.0 * double(g_drawnSameBytes) / double(g_drawnFed) : 0.0);
            g_drawn = g_drawnFed = g_drawnSame = g_drawnSameBytes = 0;
        }
    }

    void flush()
    {
        if (!g_any.load(std::memory_order_acquire))
            return;
        static thread_local std::vector<Fed> batch;
        {
            std::lock_guard<std::mutex> lock(g_mutex);
            batch.swap(g_pending);
            g_pending.clear();
            g_any.store(false, std::memory_order_relaxed);
        }
        GS *gs = ps2hle::gs();
        if (!gs || !rtl::recording())
        {
            batch.clear();
            return;
        }
        for (const Fed &f : batch)
        {
            GSNativeDraw d;
            d.kind = GSNativeDraw::VcsWorld;
            d.hasWorld = true;
            std::memcpy(d.world, f.world, sizeof(d.world));
            d.rtFed = true;
            if (!f.geo)
            {
                d.rtDrop = true;
                gs->submitRtGeometry(d);
                continue;
            }
            d.vertexStride = 32;
            for (const Packet &p : f.geo->packets)
            {
                d.meshKey = p.key;
                d.vertexCount = p.count;
                d.drawCount = p.drawCount;
                d.vertices = p.vertices.data();
                d.rtRaster = p.raster;
                d.rtTexW = p.texW;
                d.rtTexH = p.texH;
                std::memcpy(d.rtUvRows, p.uvRows, sizeof(d.rtUvRows));
                d.rtClampU = p.clampU;
                d.rtClampV = p.clampV;
                gs->submitRtGeometry(d);
                if (logOn())
                {
                    if (g_fedAt.size() > 200000u)
                        g_fedAt.clear();
                    FedAt &w = g_fedAt[p.key];
                    std::memcpy(w.world.data(), f.world, sizeof(f.world));
                    w.bytesHash = bytesHash(p.vertices.data(), p.vertices.size());
                }
            }
        }
        batch.clear();
    }
}
