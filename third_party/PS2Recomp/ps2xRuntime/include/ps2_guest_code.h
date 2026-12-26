#ifndef PS2_GUEST_CODE_H
#define PS2_GUEST_CODE_H
// [gta-recomp] What tools/ee_opt.py writes the generated code with: the guest's registers in locals, memory through a base
// register that was tested once, direct calls through a small table, small functions copied into their callers.
#include "ps2_runtime_macros.h"

// --- registers: rN / fN / s_NAME are locals; the context is brought up to date before anything that can see it ---
#define PS2_LU32(r) (static_cast<uint32_t>(r))
#define PS2_LS32(r) (static_cast<int32_t>(static_cast<uint32_t>(r)))
#define PS2_LU64(r) (r)
#define PS2_LS64(r) (static_cast<int64_t>(r))
#define PS2_SET_LU32(r, v) (r = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v))))
#define PS2_SET_LS32(r, v) (r = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v))))
#define PS2_SET_LZE32(r, v) (r = static_cast<uint64_t>(static_cast<uint32_t>(v)))
#define PS2_SET_LU64(r, v) (r = static_cast<uint64_t>(v))
#define PS2_SET_LS64(r, v) (r = static_cast<uint64_t>(v))
#define PS2_LOW(n) (reinterpret_cast<uint64_t *>(&ctx->r[n])[0])
#define PS2_HIGH(n) (reinterpret_cast<uint64_t *>(&ctx->r[n])[1])
#define PS2_LOAD_R(n) r##n = PS2_LOW(n)
#define PS2_SAVE_R(n) PS2_LOW(n) = r##n
#define PS2_LOAD_F(n) f##n = ctx->f[n]
#define PS2_SAVE_F(n) ctx->f[n] = f##n
#define PS2_LOAD_S(n) s_##n = ctx->n
#define PS2_SAVE_S(n) ctx->n = s_##n

// std::min / std::max as they are on values in memory. With a constant operand arm64 would use FMINNM / FMAXNM, which make a
// quiet NaN of the bit patterns IEEE calls signalling NaNs (large numbers on the PS2): the operands are hidden from that.
#if defined(__aarch64__)
#define PS2_HIDE_FLOAT(x) __asm__("" : "+w"(x))
#else
#define PS2_HIDE_FLOAT(x) ((void)0)
#endif
static inline float ps2_fmin(float a, float b) { PS2_HIDE_FLOAT(a); PS2_HIDE_FLOAT(b); return b < a ? b : a; }
static inline float ps2_fmax(float a, float b) { PS2_HIDE_FLOAT(a); PS2_HIDE_FLOAT(b); return a < b ? b : a; }

// --- memory: `base` is a register plus a constant (0 or negative), `at` the access's distance from it ---
// PS2_CHECK: `base` points into RAM, or on in the copy at `label`. What the accesses reach behind the end of RAM is the guard
// area (ps2writewatch::kGuardBytes): only a base in the last few KB, the stack's, comes near it, and the PS2 has nothing there.
#define PS2_CHECK(base, label)                                           \
    do                                                                   \
    {                                                                    \
        if ((base) >= runtime->m_guest.limit) [[unlikely]]               \
            goto label;                                                  \
    } while (0)

template <typename T>
[[gnu::always_inline]] inline T ps2BaseRead(const uint8_t *rdram, uint32_t base, uint32_t at)
{
    T value;
    std::memcpy(&value, rdram + base + at, sizeof(T));
    return value;
}
template <typename T>
[[gnu::always_inline]] inline void ps2BaseWrite(uint8_t *rdram, uint32_t base, uint32_t at, T value)
{
    std::memcpy(rdram + base + at, &value, sizeof(T));
}
#define PS2_RD8(base, at, pc) ps2BaseRead<uint8_t>(rdram, base, at)
#define PS2_RD16(base, at, pc) ps2BaseRead<uint16_t>(rdram, base, at)
#define PS2_RD32(base, at, pc) ps2BaseRead<uint32_t>(rdram, base, at)
#define PS2_RD64(base, at, pc) ps2BaseRead<uint64_t>(rdram, base, at)
#define PS2_WR8(base, at, pc, v) ps2BaseWrite<uint8_t>(rdram, base, at, static_cast<uint8_t>(v))
#define PS2_WR16(base, at, pc, v) ps2BaseWrite<uint16_t>(rdram, base, at, static_cast<uint16_t>(v))
#define PS2_WR32(base, at, pc, v) ps2BaseWrite<uint32_t>(rdram, base, at, static_cast<uint32_t>(v))
#define PS2_WR64(base, at, pc, v) ps2BaseWrite<uint64_t>(rdram, base, at, static_cast<uint64_t>(v))

// The copy's accesses: any address.
template <typename T>
[[gnu::noinline, gnu::cold]] inline T ps2SlowRead(uint8_t *rdram, R5900Context *ctx, PS2Runtime *runtime, uint32_t addr, uint32_t pc)
{
    return ps2Read<T>(rdram, ctx, runtime, addr, pc);
}
template <typename T>
[[gnu::noinline, gnu::cold]] inline void ps2SlowWrite(uint8_t *rdram, R5900Context *ctx, PS2Runtime *runtime, uint32_t addr, uint32_t pc, T value)
{
    ps2Write<T>(rdram, ctx, runtime, addr, value, pc);
}
#define PS2_SLOW_RD8(addr, pc) ps2SlowRead<uint8_t>(rdram, ctx, runtime, addr, pc)
#define PS2_SLOW_RD16(addr, pc) ps2SlowRead<uint16_t>(rdram, ctx, runtime, addr, pc)
#define PS2_SLOW_RD32(addr, pc) ps2SlowRead<uint32_t>(rdram, ctx, runtime, addr, pc)
#define PS2_SLOW_RD64(addr, pc) ps2SlowRead<uint64_t>(rdram, ctx, runtime, addr, pc)
#define PS2_SLOW_WR8(addr, pc, v) ps2SlowWrite<uint8_t>(rdram, ctx, runtime, addr, pc, static_cast<uint8_t>(v))
#define PS2_SLOW_WR16(addr, pc, v) ps2SlowWrite<uint16_t>(rdram, ctx, runtime, addr, pc, static_cast<uint16_t>(v))
#define PS2_SLOW_WR32(addr, pc, v) ps2SlowWrite<uint32_t>(rdram, ctx, runtime, addr, pc, static_cast<uint32_t>(v))
#define PS2_SLOW_WR64(addr, pc, v) ps2SlowWrite<uint64_t>(rdram, ctx, runtime, addr, pc, static_cast<uint64_t>(v))

// A store to a fixed address in RAM: only an armed debug watch wants to know.
#define PS2_PUT(T, bits, addr, v)                                                                                      \
    do                                                                                                                 \
    {                                                                                                                  \
        const T _value = static_cast<T>(v);                                                                            \
        if (runtime->m_guest.limit == 0u) [[unlikely]]                                                                 \
            ps2TraceGuestWrite(rdram, addr, sizeof(T), static_cast<uint64_t>(_value), 0u, "WRITE" #bits, ctx);         \
        FAST_WRITE##bits(addr, _value);                                                                                \
    } while (0)
#define PS2_PUT8(addr, v) PS2_PUT(uint8_t, 8, addr, v)
#define PS2_PUT16(addr, v) PS2_PUT(uint16_t, 16, addr, v)
#define PS2_PUT32(addr, v) PS2_PUT(uint32_t, 32, addr, v)
#define PS2_PUT64(addr, v) PS2_PUT(uint64_t, 64, addr, v)

// --- control flow ---
// The functions that are called directly, a slot each (register_functions.cpp); PS2Runtime::replaceFunction keeps them current.
extern __attribute__((visibility("hidden"))) PS2Runtime::RecompiledFunction g_ps2CallTargets[];
void ps2SetCallTargets(PS2Runtime::RecompiledFunction *targets, const uint32_t *addresses, uint32_t count, const uint32_t *inlined, uint32_t inlinedCount);

[[gnu::always_inline]] inline bool ps2Call(uint8_t *rdram, R5900Context *ctx, PS2Runtime *runtime, uint32_t slot, uint32_t target,
                                           uint32_t source, uint32_t fallthrough)
{
    if (!runtime->m_eeClock.tryAdvance(EeFastClock::kDispatchCycles)) [[unlikely]]
        return runtime->dispatchGuestBranchSlow(rdram, ctx, target, source, fallthrough, PS2Runtime::GuestBranchKind::DirectCall, "JAL");
    ctx->pc = target;
    g_ps2CallTargets[slot](rdram, ctx, runtime);
    if (ctx->pc == fallthrough && !runtime->m_eeClock.unwinding) [[likely]]
        return true;
    return runtime->guestCallEnded(ctx, target, fallthrough);
}
#define PS2_CALL(slot, target, source, fallthrough) ps2Call(rdram, ctx, runtime, slot, target, source, fallthrough)

// The function at `address` may run in place: no hook replaced it and nothing is due. The call's cycles are counted.
#define PS2_INLINE(slot, address) (runtime->m_guest.inlineOk[slot] && runtime->m_eeClock.tryAdvance(EeFastClock::kDispatchCycles))

// A loop's back edge (EeScheduler's checkpoint): true when the thread has to give way, ctx->pc then being the loop's start.
#define PS2_LOOP_DUE(target)                                                              \
    (!runtime->m_eeClock.tryAdvance(EeFastClock::kLoopCycles) &&                          \
     (ctx->pc = (target), runtime->eeCheckpointDueSlow(EeFastClock::kLoopCycles)))
#endif
