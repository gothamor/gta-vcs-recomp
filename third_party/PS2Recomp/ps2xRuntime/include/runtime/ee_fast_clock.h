// [gta-recomp] The EE scheduler's clock, shared with the inline fast paths of generated code (PS2Runtime::dispatchGuestBranch /
// eeCheckpointDue, ps2_guest_code.h), so that a guest call or a loop's back edge with nothing due costs a few instructions
// instead of out-of-line calls into the scheduler (~15% of the game thread). It is the first member of PS2Runtime.
//
// The scheduler works out how far guest code may run before something is due (EeScheduler::refreshClock: the end of the time
// slice, the next event, the timers' and the IOP's next batch of cycles) and the fast path only adds and compares. Every
// decision falls on the same cycle as when each call compared all of them.
#pragma once

#include <atomic>
#include <cstdint>

struct EeFastClock
{
    static constexpr uint32_t kDispatchCycles = 8u; // EeScheduler::kGuestDispatchCycles
    static constexpr uint32_t kLoopCycles = 32u;    // EeScheduler::kGeneratedCheckpointCycles
    static constexpr uint64_t kFeedCycles = 512u;   // timers and the IOP get their cycles in batches of at least this
    static constexpr uint32_t kMaxFastShift = 3u;   // a call's 8 cycles still count as at least one

    // --- what generated code touches (EE executor thread; `room` is set to 0 from any thread) ---
    uint32_t raw = 0u;              // guest cycles since `cycle` was settled, before chargeShift
    std::atomic<uint32_t> room{0u}; // nothing is due while raw stays below this; 0: everything goes to the scheduler
    bool unwinding = false;         // a checkpoint asked the guest call chain to unwind to the scheduler

    // --- the scheduler's (EE executor thread) ---
    // Guest work is charged cycles >> chargeShift (dispatches, loop back-edges; not idle time or the top-up to real time).
    // 0 = as estimated (8 per call, 32 per loop iteration). EeScheduler::setGuestChargeShift.
    uint32_t chargeShift = 0u;
    uint64_t cycle = 0u;    // EE cycles accounted, without `raw` (now() is the clock)
    uint64_t sliceEnd = 0u; // the running thread's time slice ends here
    uint64_t fedCycle = 0u; // timers / IOP have been given the cycles up to here

    [[nodiscard]] uint64_t now() const noexcept { return cycle + (raw >> chargeShift); }
    void settle() noexcept
    {
        cycle = now();
        raw = 0u;
    }

    // True: `cycles` (a multiple of 8) passed with nothing due - counted, as EeScheduler::checkpointDue would. False: nothing
    // changed; the scheduler's checkpointDue decides.
    [[gnu::always_inline]] bool tryAdvance(uint32_t cycles) noexcept
    {
        const uint32_t next = raw + cycles;
        if (next >= room.load(std::memory_order_relaxed)) [[unlikely]]
            return false;
        raw = next;
        return true;
    }
};
