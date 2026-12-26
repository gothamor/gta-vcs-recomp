// check RUNS: the game's native VU0 programs (src/game/vcs_vu0_native.cpp) with their quick paths against the same programs
// without them (VCS_VU0_EXACT): the same registers and VU memory, bit for bit? tools/vu0_check.py builds and runs it.
#include "ps2_runtime.h"
#include "runtime/ps2_vu0_native.h"
#include <atomic>
#include <cfenv>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <thread>
#include <vector>

// The file is compiled twice, its calls to ps2RegisterVu0Native renamed to these.
static std::map<std::string, Ps2Vu0NativeFn> &programs(int which)
{
    static std::map<std::string, Ps2Vu0NativeFn> tables[2];
    return tables[which];
}
void registerExact(uint32_t, uint32_t, uint64_t, Ps2Vu0NativeFn f, const char *name) { programs(0)[name] = f; }
void registerExactRange(uint32_t, uint32_t, uint32_t, uint64_t, Ps2Vu0NativeFn f, const char *name) { programs(0)[name] = f; }
void registerQuick(uint32_t, uint32_t, uint64_t, Ps2Vu0NativeFn f, const char *name) { programs(1)[name] = f; }
void registerQuickRange(uint32_t, uint32_t, uint32_t, uint64_t, Ps2Vu0NativeFn f, const char *name) { programs(1)[name] = f; }

static uint64_t mix(uint64_t x)
{
    x ^= x >> 32;
    x *= 0xd6e8feb86659fd93ull;
    x ^= x >> 32;
    x *= 0xd6e8feb86659fd93ull;
    return x ^ (x >> 32);
}

enum Kind { Game, Edges, AnyBits };

static uint32_t value(uint64_t h, Kind kind)
{
    // zeros, ones, infinities and NaNs (ordinary large numbers to a VU), the ends of the range, the bounds of Tame
    static const uint32_t kEdges[] = {0u, 0x80000000u, 0x3F800000u, 0xBF800000u, 0x7F800000u, 0xFF800000u, 0x7FFFFFFFu, 0xFFFFFFFFu, 0x00800000u,
                                      0x80800000u, 0x007FFFFFu, 1u, 0x7F7FFFFFu, 0xFF7FFFFFu, 0x2B800000u, 0x2B7FFFFFu, 0xAB800000u, 0x5D7FFFFFu,
                                      0x5D800000u, 0xDD7FFFFFu, 0x33BBBD2Eu, 0xB33BBD2Eu, 0x7FC00000u, 0x7F812345u, 0x40490FDBu};
    const uint32_t s = static_cast<uint32_t>(h >> 32), r = static_cast<uint32_t>(h);
    const float part = static_cast<float>(s) / 4294967296.0f - 0.5f;
    float f = 0.0f;
    if (kind == AnyBits)
        return s;
    if (kind == Edges)
        switch (r & 7)
        {
        case 0: case 1: case 2: return kEdges[s % std::size(kEdges)];
        case 3: case 4: return (s & 0x807FFFFFu) | ((60u + (r >> 8) % 130u) << 23);
        case 5: return (s & 0x80000000u) | ((85u + (r >> 8) % 5u) << 23) | ((r >> 16) & 1 ? 0u : 0x7FFFFFu);
        default: f = static_cast<float>(static_cast<int32_t>(s % 5) - 2); break;
        }
    else
        switch (r & 7)
        {
        case 0: return 0u;
        case 1: return (r & 8) ? 0x3F800000u : 0xBF800000u;
        case 2: case 3: f = part * 2.0f; break;
        case 4: case 5: f = part * 5000.0f; break;
        case 6: f = static_cast<float>(static_cast<int32_t>(s) >> 20); break;
        default: f = part * 1e-7f; break; // a cosine that should have been zero
        }
    uint32_t bits;
    std::memcpy(&bits, &f, 4);
    return bits;
}

static void fill(R5900Context &ctx, uint8_t *data, uint64_t run, uint64_t salt)
{
    uint64_t c = mix(run * 1234577 + salt);
    const auto next = [&] { return mix(c += 0x9E3779B97F4A7C15ull); };
    const Kind kind = run % 5 < 3 ? Game : run % 5 == 3 ? Edges : AnyBits;
    const bool mostly = (run >> 4) & 1; // a game's numbers and one odd one
    const auto put = [&](void *to, Kind k)
    {
        const uint32_t v = value(next(), k);
        std::memcpy(to, &v, 4);
    };
    ctx = R5900Context{};
    for (int r = 0; r < 32; ++r)
        for (int k = 0; k < 4; ++k)
            put(reinterpret_cast<uint32_t *>(&ctx.vu0_vf[r]) + k, mostly ? Game : kind);
    for (int k = 0; k < 4; ++k)
        put(reinterpret_cast<uint32_t *>(&ctx.vu0_acc) + k, kind);
    for (int k = 0; k < 1024; ++k)
        put(data + k * 4, mostly ? Game : kind);
    for (int k = 0; k < 16; ++k)
        ctx.vi[k] = static_cast<uint16_t>(next());
    ctx.vi[15] = static_cast<uint16_t>(next() % ((run & 32) ? 280 : 200)); // the matrices' address: up to where reads wrap round
    if (mostly && kind != Game)
    {
        const uint32_t at = static_cast<uint32_t>(next() % 700);
        if (at < 128)
            put(reinterpret_cast<uint32_t *>(&ctx.vu0_vf[0]) + at, kind);
        else
            put(data + (ctx.vi[15] * 16u + (at - 128) * 4u) % 4096u, kind);
    }
    put(&ctx.vu0_q, kind);
    put(&ctx.vu0_i, kind);
    ctx.vu0_clip_flags = static_cast<uint32_t>(next()) & 0xFFFFFF;
}

static std::string whereTheyDiffer(const R5900Context &a, const R5900Context &b, bool data)
{
    std::string where;
    for (int r = 0; r < 32; ++r)
        if (std::memcmp(&a.vu0_vf[r], &b.vu0_vf[r], 16))
            where += " vf" + std::to_string(r);
    for (int r = 0; r < 16; ++r)
        if (a.vi[r] != b.vi[r])
            where += " vi" + std::to_string(r);
    if (std::memcmp(&a.vu0_acc, &b.vu0_acc, 16))
        where += " acc";
    return where + (data ? " data" : "");
}

int main(int argc, char **argv)
{
    const uint64_t runs = argc > 1 ? std::strtoull(argv[1], nullptr, 10) : 1000000;
    if (programs(0).empty() || programs(0).size() != programs(1).size())
        return std::puts("the programs did not register"), 2;
    std::atomic<uint64_t> differ{0};
    const unsigned workers = std::max(1u, std::thread::hardware_concurrency());
    std::vector<std::thread> threads;
    for (unsigned w = 0; w < workers; ++w)
        threads.emplace_back(
            [&, w]
            {
                std::fesetround(FE_TOWARDZERO); // as the runtime does around a VU0 program
                static thread_local uint8_t before[4096], data[2][4096];
                auto start = std::make_unique<R5900Context>(), a = std::make_unique<R5900Context>(), b = std::make_unique<R5900Context>();
                for (const auto &[name, exact] : programs(0))
                    for (uint64_t i = w; i < runs; i += workers)
                    {
                        fill(*start, before, i, name.size());
                        std::memcpy(static_cast<void *>(a.get()), start.get(), sizeof(*a));
                        std::memcpy(static_cast<void *>(b.get()), start.get(), sizeof(*b));
                        std::memcpy(data[0], before, sizeof(before));
                        std::memcpy(data[1], before, sizeof(before));
                        exact(a.get(), data[0], sizeof(before));
                        programs(1)[name](b.get(), data[1], sizeof(before));
                        const bool memory = std::memcmp(data[0], data[1], sizeof(before)) != 0;
                        if ((memory || std::memcmp(a.get(), b.get(), sizeof(*a))) && differ++ < 8)
                            std::printf("DIFF %s, run %llu:%s\n", name.c_str(), static_cast<unsigned long long>(i), whereTheyDiffer(*a, *b, memory).c_str());
                    }
            });
    for (std::thread &t : threads)
        t.join();
    std::printf("%llu runs of each of %zu programs: %llu differ\n", static_cast<unsigned long long>(runs), programs(0).size(),
                static_cast<unsigned long long>(differ.load()));

    std::fesetround(FE_TOWARDZERO);
    static R5900Context start, ctx;
    static uint8_t data[4096];
    fill(start, data, 0, 5); // (a game's numbers)
    for (const auto &[name, exact] : programs(0))
    {
        double ns[2];
        for (int k = 0; k < 2; ++k)
        {
            const Ps2Vu0NativeFn f = k ? programs(1)[name] : exact;
            std::memcpy(static_cast<void *>(&ctx), &start, sizeof(ctx));
            const auto from = std::chrono::steady_clock::now();
            for (int i = 0; i < 200000; ++i)
            {
                std::memcpy(static_cast<void *>(ctx.vu0_vf), start.vu0_vf, 14 * 16);
                ctx.vi[15] = 100;
                f(&ctx, data, sizeof(data));
            }
            ns[k] = std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now() - from).count() / 200000;
        }
        std::printf("  %-52s %6.1f ns, quick %6.1f ns\n", name.c_str(), ns[0], ns[1]);
    }
    return differ != 0;
}
