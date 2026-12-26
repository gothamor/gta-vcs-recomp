// tools/ee_opt_check.py compiles generated game code against this instead of the real runtime. Memory is made up from a seed,
// and every access, call, checkpoint and trap of a function is an event that goes into a hash: two versions of a function do
// the same when their events and their registers at the end are the same.
#pragma once
#include <algorithm>
#include <csetjmp>
#include <cstring>
#include <stdexcept>
#include <vector>

#include "ps2_runtime_macros.h"
#include "ps2_runtime.h"
#include "ps2_syscalls.h"
#include "ps2_stubs.h"
#include "ps2_log.h"
#include "ps2_guest_code.h"
#include "runtime/ps2_write_watch.h"
#define PS2_RECOMPILED_FUNCTIONS_H // the generated headers: not needed
#define PS2_RECOMPILED_STUBS_H

constexpr uint32_t kImageBase = 0x100000u;
constexpr uint32_t kCodeEnd = 0x500000u; // above the game's last function

static inline uint64_t mix(uint64_t x)
{
    x ^= x >> 32;
    x *= 0xd6e8feb86659fd93ull;
    x ^= x >> 32;
    x *= 0xd6e8feb86659fd93ull;
    return x ^ (x >> 32);
}

struct Event
{
    uint32_t kind, a, b, c;
    uint64_t v, w;
};
extern const uint8_t *g_image; // the executable from kImageBase on: jump tables, constants
extern uint32_t g_imageSize;
extern uint8_t g_seen[]; // program counters whose access or call was reached
uint32_t interesting(uint64_t h); // a number of the kind games use, or an edge case

struct MockRuntime;
typedef void (*GuestFn)(uint8_t *, R5900Context *, MockRuntime *);
extern GuestFn g_leaf[]; // by address / 4: the plain version of the functions the lean code may run in place

struct MockRuntime
{
    enum class GuestBranchKind { DirectJump, DirectCall, IndirectJump, IndirectCall, Return };

    struct Slot
    {
        uint32_t addr, stamp;
        uint64_t v;
    };

    uint64_t seed = 0, hash = 0;
    uint32_t events = 0;
    static constexpr uint32_t kSoftLimit = 300;   // from here on calls and checkpoints end the run
    static constexpr uint32_t kHardLimit = 20000; // a loop without either
    std::vector<Event> *log = nullptr;
    jmp_buf out;
    bool stopped = false;
    uint32_t watch = ~0u; // copy the registers at this event ...
    R5900Context at;      // ... to here

    void begin(uint64_t s)
    {
        seed = coin = s;
        hash = mix(s);
        events = used = 0;
        ++stamp;
        bad = stopped = false;
        failMode = static_cast<uint32_t>(mix(s + 9) & 3);
    }

    void event(uint32_t kind, uint32_t a, uint32_t b, uint32_t c, uint64_t v, uint64_t w)
    {
        hash = mix(hash ^ (uint64_t(kind) << 56 | uint64_t(a) << 24 | b)) + mix(v ^ (uint64_t(c) << 32)) * 3 +
               mix(w + 0x9E3779B97F4A7C15ull) * 5;
        if (log)
            log->push_back({kind, a, b, c, v, w});
        if (++events >= kHardLimit)
            longjmp(out, 1);
    }

    // --- PS2_CHECK. A test may fail whatever the address (random numbers of its own): the checked copy has to do the same.
    // The accesses that follow a test that passed must lie in what it covers.
    uint64_t coin = 0;
    uint32_t failMode = 0; // 0: never, 1: one in 8, 2: every other, 3: always
    bool bad = false;
    uint32_t badPc = 0, badBase = 0, badAt = 0;
    Slot spans[65536];

    Slot &span(uint32_t base)
    {
        uint32_t i = static_cast<uint32_t>(mix(base)) & 65535;
        while (spans[i].stamp == stamp && spans[i].addr != base)
            i = (i + 1) & 65535;
        return spans[i];
    }
    bool check(uint32_t base)
    {
        coin = mix(coin + 0x9E3779B97F4A7C15ull);
        if (failMode == 3 || (failMode && (coin & (failMode == 1 ? 7 : 1)) == 0))
            return true;
        span(base) = {base, stamp, 0};
        return false;
    }
    void covered(uint32_t base, uint32_t offset, uint32_t size, uint32_t pc)
    {
        const Slot &s = span(base);
        if ((s.stamp != stamp || s.addr != base || offset + size > ps2writewatch::kGuardBytes) && !bad)
            bad = true, badPc = pc, badBase = base, badAt = offset;
    }

    // --- memory: the image, made-up values elsewhere, and what the function wrote
    Slot slots[4096];
    uint32_t stamp = 0, used = 0;

    uint64_t initial(uint32_t a8) const
    {
        if (a8 - kImageBase < g_imageSize - 8u)
        {
            uint64_t v;
            std::memcpy(&v, g_image + (a8 - kImageBase), 8);
            return v;
        }
        return uint64_t(interesting(mix(seed * 31 + a8))) | uint64_t(interesting(mix(seed * 31 + a8 + 4))) << 32;
    }
    Slot *find(uint32_t a8, bool make)
    {
        for (uint32_t i = static_cast<uint32_t>(mix(a8)) & 4095;; i = (i + 1) & 4095)
        {
            if (slots[i].stamp != stamp)
            {
                if (!make)
                    return nullptr;
                if (++used > 4000)
                    longjmp(out, 2);
                slots[i] = {a8, stamp, initial(a8)};
                return &slots[i];
            }
            if (slots[i].addr == a8)
                return &slots[i];
        }
    }
    static void saw(uint32_t pc)
    {
        if (pc - kImageBase < kCodeEnd - kImageBase)
            g_seen[pc >> 2] = 1;
    }
    template <typename T>
    T rd(uint32_t addr, uint32_t pc)
    {
        saw(pc);
        uint8_t bytes[24];
        const uint32_t first = addr & ~7u;
        for (uint32_t i = 0; i < 3 && (i == 0 || (addr & 7) + sizeof(T) > i * 8); ++i)
        {
            const Slot *s = find(first + i * 8, false);
            const uint64_t v = s ? s->v : initial(first + i * 8);
            std::memcpy(bytes + i * 8, &v, 8);
        }
        T value;
        std::memcpy(&value, bytes + (addr & 7), sizeof(T));
        uint64_t v[2] = {0, 0};
        std::memcpy(v, &value, sizeof(T));
        event(1, addr, pc, sizeof(T), v[0], v[1]);
        return value;
    }
    template <typename T>
    void wr(uint32_t addr, T value, uint32_t pc)
    {
        saw(pc);
        uint64_t v[2] = {0, 0};
        std::memcpy(v, &value, sizeof(T));
        event(2, addr, pc, sizeof(T), v[0], v[1]);
        const uint8_t *bytes = reinterpret_cast<const uint8_t *>(&value);
        for (uint32_t i = 0; i < sizeof(T);)
        {
            Slot *s = find((addr + i) & ~7u, true);
            const uint32_t o = (addr + i) & 7, n = std::min<uint32_t>(8 - o, sizeof(T) - i);
            std::memcpy(reinterpret_cast<uint8_t *>(&s->v) + o, bytes + i, n);
            i += n;
        }
    }

    // --- calls: whoever is called may change every register, and may not come back
    uint64_t registers(const R5900Context *ctx)
    {
        if (events == watch)
            at = *ctx;
        uint64_t h = 1;
        const uint64_t *p = reinterpret_cast<const uint64_t *>(ctx);
        for (size_t i = 0; i < sizeof(*ctx) / 8; ++i)
        {
            h = (h ^ p[i]) * 0x9E3779B97F4A7C15ull;
            h ^= h >> 29;
        }
        return h;
    }
    void randomize(R5900Context *ctx, uint64_t s);
    bool inPlace(uint32_t target) { return g_leaf[target >> 2] && (mix(hash ^ 0x1F1F) & 7) != 0; }

    bool dispatchGuestBranch(uint8_t *, R5900Context *ctx, uint32_t target, uint32_t source, uint32_t fallthrough,
                             GuestBranchKind kind, const char * = "")
    {
        saw(source);
        if (kind == GuestBranchKind::DirectCall && target < kCodeEnd && inPlace(target))
        {
            ctx->pc = target; // the lean code has it in place: the plain code runs it here
            g_leaf[target >> 2](nullptr, ctx, this);
            if (ctx->pc != fallthrough)
                bad = true;
            return true;
        }
        ctx->pc = 0; // (whatever was stored last: the callee gets its own)
        event(3 + static_cast<uint32_t>(kind), target, source, fallthrough, registers(ctx), 0);
        const uint64_t h = mix(hash ^ 77);
        randomize(ctx, h);
        ctx->pc = fallthrough;
        stopped = events > kSoftLimit;
        return !stopped && (h & 15) != 0;
    }
    bool eeCheckpointDue(uint32_t cycles = 32)
    {
        event(10, cycles, 0, 0, 0, 0);
        if (events > kSoftLimit)
            return stopped = true;
        return (mix(hash ^ 99) & 15) == 0;
    }

    // --- the accesses the recompiler sends through the runtime
    uint8_t Load8(uint8_t *, R5900Context *ctx, uint32_t a) { return rd<uint8_t>(a, ctx->pc); }
    uint16_t Load16(uint8_t *, R5900Context *ctx, uint32_t a) { return rd<uint16_t>(a, ctx->pc); }
    uint32_t Load32(uint8_t *, R5900Context *ctx, uint32_t a) { return rd<uint32_t>(a, ctx->pc); }
    uint64_t Load64(uint8_t *, R5900Context *ctx, uint32_t a) { return rd<uint64_t>(a, ctx->pc); }
    __m128i Load128(uint8_t *, R5900Context *ctx, uint32_t a) { return rd<__m128i>(a, ctx->pc); }
    void Store8(uint8_t *, R5900Context *ctx, uint32_t a, uint8_t v) { wr<uint8_t>(a, v, ctx->pc); }
    void Store16(uint8_t *, R5900Context *ctx, uint32_t a, uint16_t v) { wr<uint16_t>(a, v, ctx->pc); }
    void Store32(uint8_t *, R5900Context *ctx, uint32_t a, uint32_t v) { wr<uint32_t>(a, v, ctx->pc); }
    void Store64(uint8_t *, R5900Context *ctx, uint32_t a, uint64_t v) { wr<uint64_t>(a, v, ctx->pc); }
    void Store128(uint8_t *, R5900Context *ctx, uint32_t a, __m128i v) { wr<__m128i>(a, v, ctx->pc); }

    // --- what sees the whole register file and may change it
    void outside(uint32_t kind, R5900Context *ctx, uint32_t a)
    {
        event(kind, a, 0, 0, registers(ctx), 0);
        randomize(ctx, mix(hash ^ 55));
        ctx->pc = a;
    }
    void handleBreak(uint8_t *, R5900Context *ctx) { outside(20, ctx, ctx->pc); }
    void handleTrap(uint8_t *, R5900Context *ctx) { outside(21, ctx, ctx->pc); }
    void handleSyscall(uint8_t *, R5900Context *ctx, uint32_t n = 0) { outside(22, ctx, n); }
    template <typename E>
    void SignalException(R5900Context *ctx, E e) { outside(23, ctx, static_cast<uint32_t>(e)); }
    void executeVU0Microprogram(uint8_t *, R5900Context *ctx, uint32_t a) { outside(24, ctx, a); }
    void vu0StartMicroProgram(uint8_t *, R5900Context *ctx, uint32_t a) { outside(25, ctx, a); }
    void handleTLBP(uint8_t *, R5900Context *ctx) { outside(26, ctx, 0); }
    void tail(uint32_t a, R5900Context *ctx) // a function that runs on into another one (ee_opt_check.py puts this there)
    {
        event(27, a, 0, 0, registers(ctx), 0);
        randomize(ctx, mix(hash ^ 56));
        ctx->pc = static_cast<uint32_t>(mix(hash ^ 57));
    }
    void clearLLBit(R5900Context *ctx) { ctx->llbit = 0; }
};

struct Item
{
    const char *name;
    uint32_t start, end;
    GuestFn plain, lean;
    const uint32_t *entries; // where it can be resumed
    uint32_t count;
};
struct Register
{
    Register(const Item *items, uint32_t count);
};

#define ps2ReportUnlistedResume(ctx, start) runtime->event(30, start, (ctx)->pc, 0, 0, 0)
#define ps2TraceGuestWrite(...) ((void)0)

#undef READ8
#undef READ16
#undef READ32
#undef READ64
#undef READ128
#undef WRITE8
#undef WRITE16
#undef WRITE32
#undef WRITE64
#undef WRITE128
#undef FAST_READ8
#undef FAST_READ16
#undef FAST_READ32
#undef FAST_READ64
#undef FAST_READ128
#undef FAST_WRITE8
#undef FAST_WRITE16
#undef FAST_WRITE32
#undef FAST_WRITE64
#undef FAST_WRITE128
#define READ8(addr) runtime->rd<uint8_t>((uint32_t)(addr), ps2AccessPc)
#define READ16(addr) runtime->rd<uint16_t>((uint32_t)(addr), ps2AccessPc)
#define READ32(addr) runtime->rd<uint32_t>((uint32_t)(addr), ps2AccessPc)
#define READ64(addr) runtime->rd<uint64_t>((uint32_t)(addr), ps2AccessPc)
#define READ128(addr) runtime->rd<__m128i>((uint32_t)(addr), ps2AccessPc)
#define WRITE8(addr, val) runtime->wr<uint8_t>((uint32_t)(addr), (uint8_t)(val), ps2AccessPc)
#define WRITE16(addr, val) runtime->wr<uint16_t>((uint32_t)(addr), (uint16_t)(val), ps2AccessPc)
#define WRITE32(addr, val) runtime->wr<uint32_t>((uint32_t)(addr), (uint32_t)(val), ps2AccessPc)
#define WRITE64(addr, val) runtime->wr<uint64_t>((uint32_t)(addr), (uint64_t)(val), ps2AccessPc)
#define WRITE128(addr, val) runtime->wr<__m128i>((uint32_t)(addr), (val), ps2AccessPc)
#define FAST_READ8(addr) READ8(addr)
#define FAST_READ16(addr) READ16(addr)
#define FAST_READ32(addr) READ32(addr)
#define FAST_READ64(addr) READ64(addr)
#define FAST_READ128(addr) READ128(addr)
#define FAST_WRITE8(addr, val) WRITE8(addr, val)
#define FAST_WRITE16(addr, val) WRITE16(addr, val)
#define FAST_WRITE32(addr, val) WRITE32(addr, val)
#define FAST_WRITE64(addr, val) WRITE64(addr, val)
#define FAST_WRITE128(addr, val) WRITE128(addr, val)

// ps2_guest_code.h's macros
#undef PS2_CHECK
#undef PS2_RD8
#undef PS2_RD16
#undef PS2_RD32
#undef PS2_RD64
#undef PS2_WR8
#undef PS2_WR16
#undef PS2_WR32
#undef PS2_WR64
#undef PS2_SLOW_RD8
#undef PS2_SLOW_RD16
#undef PS2_SLOW_RD32
#undef PS2_SLOW_RD64
#undef PS2_SLOW_WR8
#undef PS2_SLOW_WR16
#undef PS2_SLOW_WR32
#undef PS2_SLOW_WR64
#undef PS2_PUT
#undef PS2_CALL
#undef PS2_INLINE
#undef PS2_LOOP_DUE
#define PS2_CHECK(base, label)                       \
    do                                               \
    {                                                \
        if (runtime->check((uint32_t)(base)))        \
            goto label;                              \
    } while (0)
#define PS2_CHECKED_RD(T, base, at, pc) (runtime->covered((uint32_t)(base), at, sizeof(T), pc), runtime->rd<T>((uint32_t)(base) + (at), pc))
#define PS2_CHECKED_WR(T, base, at, pc, v) (runtime->covered((uint32_t)(base), at, sizeof(T), pc), runtime->wr<T>((uint32_t)(base) + (at), (T)(v), pc))
#define PS2_RD8(base, at, pc) PS2_CHECKED_RD(uint8_t, base, at, pc)
#define PS2_RD16(base, at, pc) PS2_CHECKED_RD(uint16_t, base, at, pc)
#define PS2_RD32(base, at, pc) PS2_CHECKED_RD(uint32_t, base, at, pc)
#define PS2_RD64(base, at, pc) PS2_CHECKED_RD(uint64_t, base, at, pc)
#define PS2_WR8(base, at, pc, v) PS2_CHECKED_WR(uint8_t, base, at, pc, v)
#define PS2_WR16(base, at, pc, v) PS2_CHECKED_WR(uint16_t, base, at, pc, v)
#define PS2_WR32(base, at, pc, v) PS2_CHECKED_WR(uint32_t, base, at, pc, v)
#define PS2_WR64(base, at, pc, v) PS2_CHECKED_WR(uint64_t, base, at, pc, v)
#define PS2_SLOW_RD8(addr, pc) runtime->rd<uint8_t>((uint32_t)(addr), pc)
#define PS2_SLOW_RD16(addr, pc) runtime->rd<uint16_t>((uint32_t)(addr), pc)
#define PS2_SLOW_RD32(addr, pc) runtime->rd<uint32_t>((uint32_t)(addr), pc)
#define PS2_SLOW_RD64(addr, pc) runtime->rd<uint64_t>((uint32_t)(addr), pc)
#define PS2_SLOW_WR8(addr, pc, v) runtime->wr<uint8_t>((uint32_t)(addr), (uint8_t)(v), pc)
#define PS2_SLOW_WR16(addr, pc, v) runtime->wr<uint16_t>((uint32_t)(addr), (uint16_t)(v), pc)
#define PS2_SLOW_WR32(addr, pc, v) runtime->wr<uint32_t>((uint32_t)(addr), (uint32_t)(v), pc)
#define PS2_SLOW_WR64(addr, pc, v) runtime->wr<uint64_t>((uint32_t)(addr), (uint64_t)(v), pc)
#define PS2_PUT(T, bits, addr, v) runtime->wr<T>(addr, (T)(v), ~0u)
#define PS2_CALL(slot, target, source, fallthrough) \
    runtime->dispatchGuestBranch(rdram, ctx, target, source, fallthrough, MockRuntime::GuestBranchKind::DirectCall)
#define PS2_INLINE(slot, address) runtime->inPlace(address)
#define PS2_LOOP_DUE(target) (ctx->pc = (target), runtime->eeCheckpointDue())
#define PS2Runtime MockRuntime
#undef PS2_GUEST_CC
#define PS2_GUEST_CC
