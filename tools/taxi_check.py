#!/usr/bin/env python3
"""Taxi's tip meter (mission 19, #208). Run from a Fort Baxter copy at a fixed game time step.

    python tools/taxi_check.py [--step 144] [--port 47635]

Compare both legs of a fare and the tailing penalty with the PS2 rates. A hit should still
cost a fifth of the starting tip at any frame rate. VCS_SCRIPT_TIMESTEP=0 restores the old rates.
"""
import argparse
import os
import sys
import time

import rig


def check(step, port):
    S = rig.Scm
    g = rig.Game.start(save=rig.default_save(), name="taxi_check_%d" % step, port=port,
                       data_dir=os.path.join(rig.ROOT, "build", "taxi_check", "data_%d" % port),
                       env={"VCS_TIMING": "1", "VCS_TIMESTEP": str(step), "VCS_FPS": "0", "PS2X_INPUT": "injected"})
    try:
        g.wait_ingame()
        g.prime()
        g.teleport(-958.2, 85.6, -100.0)  # Little Haiti, with pedestrians for the first fare
        time.sleep(1.5)
        g.cmd("trainer mission 19")
        space = g.u32(0x48741C)

        def gv(n):
            return bytes([0xCD + (n >> 8), n & 255])

        def wait_state(state):
            for _ in range(300):
                if g.u32(space + 4 * 0x14EE) == state:
                    return
                time.sleep(0.1)
            raise RuntimeError("Taxi never reached state %d" % state)

        wait_state(2)
        taxi = gv(0x156A)
        g.scm(S.op(S.WARP_CHAR_INTO_CAR_AS_PASSENGER, gv(0x156C), taxi, S.i(0)))
        wait_state(5)
        # Set the same starting amount for every destination (game-internals.md 11f).
        g.scm(b"".join(S.op(0x0005, gv(n), S.f(1000.0)) for n in (0x1530, 0x1531, 0x1532)))

        def remaining():
            return g.peekf(space + 4 * 0x1532, 1)[0]

        def drain():
            start, before = g.u32(0x4CD104), remaining()
            while g.u32(0x4CD104) - start < 2500:
                time.sleep(0.05)
            end, after = g.u32(0x4CD104), remaining()
            return (before - after) * 1000 / (end - start)

        first = drain()
        g.scm(S.op(0x0004, gv(0x1500), S.i(0)))  # second leg
        second = drain()
        # State 10 runs the tailing routine. Skip the target car and control the proximity warning.
        g.scm(S.op(0x0004, gv(0x14EE), S.i(10)) + S.op(0x0004, gv(0x1510), S.i(1)) +
              S.op(0x0004, gv(0x1518), S.i(0)))
        steady = remaining()
        g.wait_frames(10)
        idle = steady - remaining()
        g.scm(S.op(0x014C, taxi, S.i(800)))  # SET_CAR_HEALTH, one hit while the timer is idle
        g.wait_frames(10)
        hit = steady - remaining()
        g.scm(S.op(0x0004, gv(0x1518), S.i(1)))
        close = drain()
    finally:
        g.quit()

    ok = True
    for name, actual, expected in (("first/s", first, 12), ("second/s", second, 12), ("idle", idle, 0),
                                   ("hit", hit, 200), ("too close/s", close, 60)):
        good = abs(actual - expected) <= expected * 0.05
        print("[taxi %d] %-12s %8.3f (PS2 %d)%s" % (step, name, actual, expected, "" if good else " FAIL"))
        ok &= good
    return ok


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--step", type=int, default=144)
    parser.add_argument("--port", type=int, default=47635)
    args = parser.parse_args()
    sys.exit(0 if check(args.step, args.port) else 1)
