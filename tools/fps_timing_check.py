#!/usr/bin/env python3
"""Check emergency vehicle taps, radio timing, the forklift and Shakedown's clock (#209, #180, #135).

    python tools/fps_timing_check.py --step 144 --port 47635

Run at a fixed simulation step. The trace records every game frame, including the actual
duration of injected presses. Only a private copy of the rig save is used.
"""
import argparse
import struct
import tempfile
import time
from pathlib import Path

import rig


def bits(value):
    # The rig's trace prints RAM as floats. These counters are small integers (subnormals).
    return struct.unpack("<I", struct.pack("<f", value))[0]


def check(step, port):
    base = Path(rig.ROOT) / "build" / "fps_timing"
    base.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="%d-" % step, dir=base))
    print("Traces in", out)
    g = rig.Game.start(save=rig.default_save(), name="fps_timing_%d" % step, port=port,
                       data_dir=str(out / "data"), env={"VCS_TIMING": "1", "VCS_TIMESTEP": str(step),
                                                       "VCS_FPS": "0", "PS2X_INPUT": "injected"})
    failures = []

    def expect(name, actual, target, tolerance=0):
        good = abs(actual - target) <= tolerance
        print("[%d] %s  %g (expected %g)%s" % (step, name, actual, target, "" if good else " FAIL"))
        if not good:
            failures.append(name)

    def wait(ms):
        g.wait_frames(round(ms * step / 1000))

    def hold(key, ms):
        g.cmd("key %s down" % key)
        end = int(g.cmd("frames")) + max(1, round(ms * step / 1000))
        deadline = time.monotonic() + 60
        while int(g.cmd("frames")) < end:
            if time.monotonic() > deadline:
                raise RuntimeError("Game frames stalled while holding " + key)
            time.sleep(0.002)
        g.cmd("key %s up" % key)

    def spawn(model):
        g.teleport(-1600., -1450., -100., 0.)
        wait(500)
        g.cmd("trainer spawn %d" % model)
        wait(1500)
        car = g.u32(g.u32(0x4E4910) + 0x480)
        if int.from_bytes(g.peek(car + 0x56, 2), "little") != model:
            raise RuntimeError("Failed to enter model %d" % model)
        return car

    def trace(name, *addresses):
        path = out / (name + ".txt")
        g.cmd("trace %s %s" % (path, " ".join("0x%x 1" % addr for addr in addresses)))
        return path

    def read(path):
        g.cmd("trace off")
        return [list(map(float, line.split())) for line in path.read_text().splitlines()]

    try:
        g.wait_ingame(settle=1)
        g.prime()
        car = spawn(211)  # Sentinel
        initial = g.peek(car + 0x2BA, 1)[0]
        label_checked = False
        for key, expected in (("wheeldown", (initial + 1) % 10), ("wheelup", initial)):
            # Help text takes the label's place and clears its countdown. The hint can appear
            # before or during either retune. Require a full measurement without it at least once.
            deadline = time.monotonic() + 60
            while not label_checked and g.peek(0x486162, 1)[0]:
                if time.monotonic() > deadline:
                    raise RuntimeError("Radio label still blocked by HUD help")
                time.sleep(0.05)
            path = trace(key, 0x48613C, 0x486160, car + 0x2BA)
            hold(key, 60)
            wait(2400)
            rows = read(path)
            request = [r[1] for r in rows if r[3]]
            expect(key + " station", g.peek(car + 0x2BA, 1)[0], expected)
            expect(key + " retune ms", request[-1] - request[0] + 1000 / step if request else 0, 800, 50)
            if request and not any(bits(r[4]) & 0xFF0000 for r in rows if r[1] < request[0] + 2200):
                visible = [r[1] for r in rows if r[1] >= request[0] and 0 < (bits(r[4]) & 0xFFFF) <= 60]
                expect(key + " label ms", visible[-1] - visible[0] + 1000 / step if visible else 0, 2000, 50)
                label_checked = True
        if not label_checked:
            raise RuntimeError("Both radio labels were interrupted by HUD help")

        car = spawn(251)
        path = trace("forklift", car + 0x716)
        hold("up", 1500)
        wait(300)
        hold("down", 1000)
        wait(300)
        rows = read(path)
        for name, sign, rate in (("raise", 1, 480), ("lower", -1, 970)):
            changes = [(b[1] - a[1], sign * ((bits(b[3]) & 65535) - (bits(a[3]) & 65535)))
                       for a, b in zip(rows, rows[1:]) if bits(b[3]) & 65535]
            moving = [(dt, dh) for dt, dh in changes if dh > 0]
            speed = 1000 * sum(dh for _, dh in moving) / sum(dt for dt, _ in moving) if moving else 0
            expect("forks %s units/s" % name, speed, rate, rate * 0.02)

        for model in (227, 194):  # Ambulance, Fire Truck
            car = spawn(model)
            flag = car + 0x26A
            before = g.peek(flag, 1)[0] & 0x20
            path = trace("horn%d" % model, 0x5147A8 + 0x2E, car + 0x2B4)
            hold("c", 100)
            wait(350)
            tapped = g.peek(flag, 1)[0] & 0x20
            expect("%d tap toggled" % model, tapped != before, True)
            hold("c", 500)
            wait(350)
            rows = read(path)
            expect("%d hold left lights alone" % model, g.peek(flag, 1)[0] & 0x20, tapped)
            # Measure from the start of the uninterrupted press that triggered the horn.
            horn = next((i for i, row in enumerate(rows) if row[4]), None)
            if horn is None:
                raise RuntimeError("No horn on model %d" % model)
            start = horn
            while start > 0 and bits(rows[start - 1][3]) & 65535:
                start -= 1
            expect("%d horn ms" % model, rows[horn][1] - rows[start][1], 233, 40)

        g.teleport(-1600., -1450., -100.)
        wait(500)
        g.mission(50)
        path = trace("shakedown", 0x6F4540, 0x6F4540 + 0x114)
        deadline = time.monotonic() + 150
        while time.monotonic() < deadline:
            if g.u32(0x6F4540) & 65535 == 17 and g.peekf(0x6F4540 + 0x114, 1)[0] > 13000:
                break
            time.sleep(0.1)
        rows = [r for r in read(path) if bits(r[3]) & 65535 == 17 and r[4] > 100]
        if len(rows) <= 12 * step:
            raise RuntimeError("Shakedown did not run for 12 seconds")
        expect("cutscene ms in 12 s", rows[12 * step][4] - rows[0][4], 12000, 3)
    finally:
        g.quit()
    return not failures


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--step", type=int, default=144)
    parser.add_argument("--port", type=int, default=47635)
    args = parser.parse_args()
    raise SystemExit(0 if check(args.step, args.port) else 1)
