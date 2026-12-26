// check IMAGE PART PARTS SEEDS [NAME]: the plain and the lean version of every PARTS-th function on the same made-up inputs
// (tools/ee_opt_check.py builds and runs it)
#include "prelude.h"
#undef PS2Runtime
#include <csetjmp>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <sys/time.h>

const uint8_t *g_image;
uint32_t g_imageSize;
uint8_t g_seen[kCodeEnd >> 2];
GuestFn g_leaf[kCodeEnd >> 2];
extern const uint32_t g_leaves[]; // the functions the lean code has in place of calls; 0 ends the list

static std::vector<Item> &items()
{
    static std::vector<Item> all;
    return all;
}
Register::Register(const Item *i, uint32_t count) { items().insert(items().end(), i, i + count); }

uint32_t interesting(uint64_t h)
{
    static const float kFloats[] = {1.0f, -1.0f, 0.5f, 2.0f, 100.0f, -0.0f, 3.14159f, 0.01f, -7.5f, 1e6f, 1e-6f, 255.0f, 0.70710677f, -100.0f, 30.0f, 1e30f};
    uint32_t r = static_cast<uint32_t>(h >> 32);
    const uint32_t s = static_cast<uint32_t>(h >> 8);
    float f;
    switch (h & 31)
    {
    case 0: case 1: case 2: case 3: case 4: case 5: return 0;
    case 6: case 7: case 8: return 1;
    case 9: return 0xFFFFFFFFu;
    case 10: case 11: case 12: case 13: return s & 31;
    case 14: case 15: return s & 255;
    case 16: case 17: case 18: case 19: return 0x00500000u + (s % 0x1800000u & ~15u); // a pointer
    case 20: case 21: case 22: std::memcpy(&r, &kFloats[s & 15], 4); return r;
    case 23: case 24: case 25:
        f = (static_cast<float>(s & 0xFFFFFF) / 16777216.0f - 0.5f) * 200.0f;
        std::memcpy(&r, &f, 4);
        return r;
    case 26: return (s & 1) ? 0x80000000u : 0x7FFFFFFFu;
    case 27: return static_cast<uint32_t>(-static_cast<int32_t>(s & 255));
    default: return r;
    }
}

void MockRuntime::randomize(R5900Context *ctx, uint64_t s)
{
    uint64_t c = s;
    const auto next = [&] { return mix(c += 0x9E3779B97F4A7C15ull); };
    const auto general = [&]
    {
        const uint64_t h = next();
        return (h >> 60) == 0 ? mix(h) : static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(interesting(h))));
    };
    const auto put = [&](void *to)
    {
        const uint32_t v = interesting(next());
        std::memcpy(to, &v, 4);
    };
    uint64_t *r = reinterpret_cast<uint64_t *>(&ctx->r[0]);
    for (int i = 1; i < 32; ++i)
    {
        r[i * 2] = general();
        r[i * 2 + 1] = next();
    }
    for (int i = 0; i < 32; ++i)
        put(&ctx->f[i]);
    ctx->hi = general();
    ctx->lo = general();
    ctx->hi1 = general();
    ctx->lo1 = general();
    ctx->sa = static_cast<uint32_t>(next()) & 127;
    ctx->fcr31 = static_cast<uint32_t>(next()) & 0x0183C078u;
    put(&ctx->f_acc);
    for (int i = 1; i < 32; ++i)
        for (int k = 0; k < 4; ++k)
            put(reinterpret_cast<uint32_t *>(&ctx->vu0_vf[i]) + k);
    for (int i = 1; i < 16; ++i)
        ctx->vi[i] = static_cast<uint16_t>(next());
}

static MockRuntime rt[2]; // 0: plain, 1: lean
static R5900Context ctx[2];
static bool g_cut[2]; // stopped in the middle: the registers are wherever they were
static sigjmp_buf g_hang;
static volatile uint64_t g_run, g_lastRun;
static void onAlarm(int)
{
    if (g_run == g_lastRun)
        siglongjmp(g_hang, 1);
    g_lastRun = g_run;
}

static uint64_t run(const Item &item, int which, uint64_t seed, std::vector<Event> *log)
{
    MockRuntime &m = rt[which];
    R5900Context &c = ctx[which];
    m.begin(mix(seed) + item.start);
    m.log = log;
    std::memset(static_cast<void *>(&c), 0, sizeof(c));
    m.randomize(&c, mix(seed * 77 + item.start));
    const uint32_t entry = static_cast<uint32_t>(mix(seed + 5) % (item.count + 1)); // every other run starts somewhere inside
    c.pc = (seed & 1) && entry < item.count ? item.entries[entry] : item.start;
    g_cut[which] = false;
    if (setjmp(m.out))
    {
        g_cut[which] = true;
        return m.hash + 12345;
    }
    for (int again = 0; again < 12; ++again) // as the scheduler: back in where it left off
    {
        try
        {
            (which ? item.lean : item.plain)(nullptr, &c, &m);
        }
        catch (const std::exception &e) // an instruction the recompiler doesn't know
        {
            m.event(41, static_cast<uint32_t>(std::strlen(e.what())), 0, 0, m.registers(&c), 0);
            break;
        }
        m.event(40, c.pc, 0, 0, m.registers(&c), 0);
        if (m.stopped || (c.pc != item.start && std::find(item.entries, item.entries + item.count, c.pc) == item.entries + item.count))
            break;
    }
    return m.hash;
}

// Where two runs part: the events around it and the registers that differ there.
static void explain(const Item &item, uint64_t seed, bool details)
{
    std::vector<Event> log[2];
    run(item, 0, seed, &log[0]);
    run(item, 1, seed, &log[1]);
    size_t k = 0;
    while (k < log[0].size() && k < log[1].size() && !std::memcmp(&log[0][k], &log[1][k], sizeof(Event)))
        ++k;
    std::printf("DIFF %s seed %llu event %zu of %zu / %zu\n", item.name, static_cast<unsigned long long>(seed), k, log[0].size(), log[1].size());
    if (!details)
        return;
    for (int w = 0; w < 2; ++w)
    {
        rt[w].watch = static_cast<uint32_t>(k);
        rt[w].at = ctx[w];
        run(item, w, seed, nullptr);
        rt[w].watch = ~0u;
    }
    for (size_t q = k > 3 ? k - 3 : 0; q <= k; ++q)
        for (int w = 0; w < 2; ++w)
            if (q < log[w].size())
            {
                const Event &e = log[w][q];
                std::printf("   %s kind %u a %08x b %08x c %08x v %016llx %016llx\n", w ? "lean " : "plain", e.kind, e.a, e.b, e.c,
                            static_cast<unsigned long long>(e.v), static_cast<unsigned long long>(e.w));
            }
    const R5900Context &a = rt[0].at, &b = rt[1].at;
    for (int r = 0; r < 32; ++r)
        if (std::memcmp(&a.r[r], &b.r[r], 16))
            std::printf("   there r%d differs: %016llx %016llx\n", r, static_cast<unsigned long long>(reinterpret_cast<const uint64_t *>(&a.r[r])[0]),
                        static_cast<unsigned long long>(reinterpret_cast<const uint64_t *>(&b.r[r])[0]));
    if (a.hi != b.hi || a.lo != b.lo || a.hi1 != b.hi1 || a.lo1 != b.lo1 || a.sa != b.sa || a.fcr31 != b.fcr31)
        std::printf("   there hi / lo / sa / fcr31 differ\n");
    for (int r = 0; r < 32; ++r)
        if (std::memcmp(&a.f[r], &b.f[r], 4))
            std::printf("   there f%d differs: %08x %08x\n", r, reinterpret_cast<const uint32_t *>(a.f)[r], reinterpret_cast<const uint32_t *>(b.f)[r]);
}

int main(int argc, char **argv)
{
    if (argc < 5)
        return 2;
    std::vector<uint8_t> image;
    if (FILE *f = std::fopen(argv[1], "rb"))
    {
        std::fseek(f, 0, SEEK_END);
        image.resize(static_cast<size_t>(std::ftell(f)));
        std::rewind(f);
        if (std::fread(image.data(), 1, image.size(), f) != image.size())
            image.clear();
        std::fclose(f);
    }
    if (image.size() < 16)
        return std::puts("no image"), 2;
    g_image = image.data();
    g_imageSize = static_cast<uint32_t>(image.size());
    const size_t part = static_cast<size_t>(std::atoi(argv[2])), parts = static_cast<size_t>(std::atoi(argv[3]));
    const uint64_t seeds = static_cast<uint64_t>(std::atoll(argv[4]));
    const char *only = argc > 5 ? argv[5] : nullptr;

    auto &all = items();
    std::sort(all.begin(), all.end(), [](const Item &a, const Item &b) { return a.start < b.start; });
    for (const uint32_t *l = g_leaves; *l; ++l)
        for (const Item &x : all)
            if (x.start == *l)
                g_leaf[*l >> 2] = x.plain;
    signal(SIGALRM, onAlarm);
    const struct itimerval every = {{1, 0}, {1, 0}};
    setitimer(ITIMER_REAL, &every, nullptr);

    uint64_t differ = 0, runs = 0, hangs = 0, events = 0;
    size_t functions = 0;
    for (size_t i = part; i < all.size(); i += parts)
    {
        const Item &item = all[i];
        if (only && !std::strstr(item.name, only))
            continue;
        ++functions;
        for (uint64_t seed = 0; seed < seeds; ++seed)
        {
            ++g_run;
            ++runs;
            if (sigsetjmp(g_hang, 1))
            {
                if (++hangs < 4)
                    std::printf("hang %s seed %llu\n", item.name, static_cast<unsigned long long>(seed));
                break;
            }
            const uint64_t a = run(item, 0, seed, nullptr), b = run(item, 1, seed, nullptr);
            events += rt[0].events;
            if (rt[0].bad || rt[1].bad)
            {
                ++differ;
                std::printf("DIFF %s seed %llu: %s, pc %x base %x + %x\n", item.name, static_cast<unsigned long long>(seed),
                            rt[1].badPc ? "an access that was not tested" : "a small function that does not return", rt[1].badPc, rt[1].badBase, rt[1].badAt);
                break;
            }
            if (a == b && rt[0].events == rt[1].events && g_cut[0] == g_cut[1] && (g_cut[0] || !std::memcmp(&ctx[0], &ctx[1], sizeof(ctx[0]))))
                continue;
            explain(item, seed, ++differ <= 5);
            break;
        }
    }
    std::printf("part %zu: %zu functions, %llu runs, %llu events, %llu differ, %llu hangs\n", part, functions, static_cast<unsigned long long>(runs),
                static_cast<unsigned long long>(events), static_cast<unsigned long long>(differ), static_cast<unsigned long long>(hangs));
    if (!only)
    {
        char name[64];
        std::snprintf(name, sizeof(name), "seen_%zu.bin", part);
        if (FILE *f = std::fopen(name, "wb"))
        {
            std::fwrite(g_seen, 1, sizeof(g_seen), f);
            std::fclose(f);
        }
    }
    return differ || hangs ? 1 : 0;
}
