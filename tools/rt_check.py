#!/usr/bin/env python3
"""The ray-traced lighting (docs/RAY_TRACED_LIGHTING.md) at a few spots and times: screenshots of every mode (and the
debug views with --debug), the perf line and - with --gpu-timing - the GPU time per pass. Standard library only.

    python tools/rt_check.py [OUT] [--quality 1] [--hours 12,18,22] [--spots N] [--debug] [--car] [--gpu-timing]
                             [--visible] [--env NAME=VALUE ...]

OUT (default build/rt/check) gets <spot>_<hh>_<mode>.png (mode off / shadows / full, debug views dbg1..dbg6) and
report.txt: per shot the perf line (frame / render ms), per spot the frame time in each mode. --car puts the player in a
car at each spot (its headlights: the lamps of Full at night); debug views dbg7 / dbg8 / dbg9 are the lamps' light, the
bounce and what the rays see. The run starts from the rig's card copy (rig.default_save), hidden, and switches the
option with the control channel's `rt` command (vcs.ini untouched).
"""
import argparse
import os
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rig  # noqa: E402

ROOT = rig.ROOT
# (name, x, y, heading): the barracks yard (sun on open ground, buildings, a fence), city streets (bench.py's spots)
SPOTS = [
    ("fortbaxter", -1620.0, -230.0, 45.0),
    ("city_575_175", 575.0, 175.0, 0.0),
    ("city_-675_1425", -675.0, 1425.0, 90.0),
    ("city_1325_-325", 1325.0, -325.0, 180.0),
]
MODES = [("off", 0), ("shadows", 1), ("full", 2)]


def perf(g):
    out = {}
    for item in g.cmd("perf").split():
        key, sep, value = item.partition("=")
        if sep:
            try:
                out[key] = float(value)
            except ValueError:
                pass
    return out


def settle(g, frames=45):
    g.wait_frames(frames)
    time.sleep(0.5)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", nargs="?", default=os.path.join(ROOT, "build", "rt", "check"))
    ap.add_argument("--quality", type=int, default=1)
    ap.add_argument("--hours", default="12,18,22")
    ap.add_argument("--spots", type=int, default=len(SPOTS))
    ap.add_argument("--debug", action="store_true", help="also the debug views (sun, sky, normals, albedo, baked, coverage, lamps, bounce, what the rays see)")
    ap.add_argument("--car", action="store_true", help="the player in a car at each spot (headlights)")
    ap.add_argument("--gpu-timing", action="store_true", help="PS2X_GPU_TIMING=1: GPU ms per pass in the log")
    ap.add_argument("--visible", action="store_true")
    ap.add_argument("--env", action="append", default=[], help="NAME=VALUE for the game (e.g. PS2X_HW_SCALE=3)")
    a = ap.parse_args()
    out = os.path.abspath(a.out)
    if os.path.isdir(out):
        shutil.rmtree(out)
    os.makedirs(out)
    env = {"VCS_RT_LOG": "1"}
    if a.gpu_timing:
        env["PS2X_GPU_TIMING"] = "1"
    if a.visible:
        env["VCS_TEST_VISIBLE"] = "1"
    for item in a.env:
        name, _, value = item.partition("=")
        env[name] = value
    report = []
    g = rig.Game.start(save=rig.default_save(), name="rt_check", env=env)
    try:
        g.wait_ingame()
        g.prime()
        g.weather(0)
        g.invincible()
        supported = g.cmd("rt 0 %d 0" % a.quality).split()[3] == "1"
        report.append("supported: %s" % supported)
        for name, x, y, heading in SPOTS[: a.spots]:
            g.teleport(x, y, -100.0, heading=heading)
            settle(g, 90)
            if a.car and name == SPOTS[0][0]:  # once: the next teleports take the car along
                g.spawn_car(211)
                settle(g, 60)
            for hour in [int(h) for h in a.hours.split(",") if h]:
                g.set_time(hour, 0)
                settle(g, 30)
                times = {}
                for label, mode in MODES:
                    g.cmd("rt %d %d 0" % (mode, a.quality))
                    settle(g)
                    shot = os.path.join(out, "%s_%02d_%s.png" % (name, hour, label))
                    g.cmd("screenshot " + shot)
                    p = perf(g)
                    times[label] = p.get("frame_ms", 0.0)
                    report.append("%s %02d:00 %-8s frame %.2f ms render %.2f ms draws %.0f" % (
                        name, hour, label, p.get("frame_ms", 0.0), p.get("render_ms", 0.0), p.get("draws", 0.0)))
                if a.debug:
                    for view in range(1, 10):
                        g.cmd("rt %d %d %d" % (2 if view >= 7 else 1, a.quality, view))
                        settle(g, 20)
                        g.cmd("screenshot " + os.path.join(out, "%s_%02d_dbg%d.png" % (name, hour, view)))
                    g.cmd("rt 0 %d 0" % a.quality)
                report.append("%s %02d:00 frame ms: %s" % (name, hour, ", ".join("%s %.2f" % kv for kv in times.items())))
        time.sleep(6.0)  # one more VCS_RT_LOG / gpu-timing report
    finally:
        g.quit()
    lines = []
    log = os.path.join(rig.tc.BUILD, "run", "rt_check.log")  # run.py's (the build folder's run/)
    with open(log if os.path.isfile(log) else g.log_path, encoding="utf-8", errors="replace") as f:
        for line in f:
            if line.startswith("[rt]") or line.startswith("[gpu-timing]") or "error" in line.lower() and "[rhi]" in line:
                lines.append(line.rstrip())
    with open(os.path.join(out, "report.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(report + ["", "log:"] + lines[-200:]) + "\n")
    print("\n".join(report))
    print("[rt_check] %s" % out)


if __name__ == "__main__":
    main()
