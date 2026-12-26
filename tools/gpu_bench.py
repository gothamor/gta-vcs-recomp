#!/usr/bin/env python3
"""What the graphics card needs per frame, by internal resolution (docs/PERFORMANCE.md 33).

    python tools/gpu_bench.py [OUT] [--scales 1,2,3,4] [--spots city,night] [--passes] [--seconds 4] [ENV=VAL ...]

One start per run: the Fort Baxter card copy, uncapped (frame-rate independent timing, no vertical sync), and at each spot
every internal resolution in turn, changed while the game runs. Prints per resolution the GPU's busy time a frame, the
frames shown a second, passes and what they move between the GPU and memory where the backend counts it (Metal), and
writes OUT/gpu_bench.json (OUT defaults to build/gpu_bench/<name>). --passes: the passes of each measurement too.

Read the times at the resolution where the GPU is the limit: below it the GPU waits for the CPU and runs at a lower clock.
A/B: the same command with a switch (PS2X_...=0), or VCS_EXE=<another build>. The picture is composed at --output (default
2560x1600) whatever the window, as in full screen.
"""
import argparse
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rig  # noqa: E402

ROOT = rig.ROOT
# name: x, y, heading, hour, weather
SPOTS = {
    "city": (-675.0, 1425.0, 90.0, 12, 0),
    "night": (-675.0, 1425.0, 90.0, 22, 0),
    "beach": (575.0, 175.0, 0.0, 12, 0),
    "rain": (1325.0, -325.0, 180.0, 21, 2),
    "west": (-1425.0, -575.0, 270.0, 19, 0),
}


def parse_perf(line):
    return {k: float(v) for k, v in re.findall(r"(\w+)=(-?[\d.]+)", line)}


def blocks(text):
    """The [gpu-timing] reports of a log's tail: [{busy, shown, passes, load, store, rows}]"""
    out = []
    for line in text.splitlines():
        if not line.startswith("[gpu-timing]"):
            continue
        body = line[len("[gpu-timing]"):].strip()
        m = re.match(r"(\d+) frames(?:, ([\d.]+) shown a second)?", body)
        if m:
            out.append({"frames": int(m.group(1)), "shown": float(m.group(2) or 0), "busy": 0.0, "rows": []})
            continue
        if not out:
            continue
        m = re.match(r"([\d.]+) ms busy\s+\(frame\): ([\d.]+) fragment, ([\d.]+) vertex, ([\d.]+) passes, ([\d.]+) / ([\d.]+) MB", body)
        if m:
            busy, frag, vert, passes, load, store = map(float, m.groups())
            out[-1].update(busy=busy, fragment=frag, vertex=vert, passes=passes, load=load, store=store)
            continue
        m = re.match(r"([\d.]+)\s+([\d.]+) ms\s+([\d.]+) spans\s+([\d.]+) /\s+([\d.]+) MB\s+(.*)", body)
        if m:
            out[-1]["rows"].append([float(v) for v in m.groups()[:5]] + [m.group(6)])
            continue
        m = re.match(r"([\d.]+) ms\s+([\d.]+) spans\s+(.*)", body)  # Vulkan, D3D11
        if m:
            if m.group(3) == "(frame)":
                out[-1]["busy"] = float(m.group(1))
            else:
                out[-1]["rows"].append([float(m.group(1)), 0.0, float(m.group(2)), 0.0, 0.0, m.group(3)])
    return [b for b in out if b["busy"]]


def tail(g, offset):
    with open(g.log_path, encoding="utf-8", errors="replace") as f:
        f.seek(offset)
        return f.read()


def measure(g, seconds, every):
    """Whole reports after the change, `seconds` of them"""
    offset = os.path.getsize(g.log_path)
    end = time.time() + seconds + 3 * every + 5
    want = 1 + max(1, int(round(seconds / every)))  # the first one holds frames from before the change
    got = []
    while len(got) < want and time.time() < end:
        time.sleep(0.2)
        got = blocks(tail(g, offset))
    got = got[1:] or got
    perf = parse_perf(g.cmd("perf"))
    if not got:
        return {"busy": 0.0, "shown": perf.get("host_fps", 0.0), "perf": perf, "rows": []}
    n = sum(b["frames"] for b in got)
    r = {k: sum(b.get(k, 0.0) * b["frames"] for b in got) / n for k in ("busy", "shown", "fragment", "vertex", "passes", "load", "store")}
    rows = {}
    for b in got:
        for *v, name in b["rows"]:
            t = rows.setdefault(name, [0.0] * 5)
            for i, x in enumerate(v):
                t[i] += x * b["frames"] / n
    r["rows"] = sorted(([*v, k] for k, v in rows.items()), key=lambda x: -x[0])
    r["perf"] = perf
    return r


def run(out, name, scales, spots, seconds, output, aspect, port, extra, passes=False, shots=False):
    env = {"VCS_ASPECT": aspect, "VCS_TIMING": "1", "VCS_FPS": "0", "VCS_VSYNC": "0", "VCS_HUD": "2", "PS2X_FRAME_STATS": "0",
           "PS2X_RHI_GPU_TIME": "2", "PS2X_HW_OUTPUT": output, "VCS_PERF_OVERLAY": "0", "PS2X_CAPTURE_SIZE": output,
           "VCS_MIN_STEP": "0.05"}  # the game's time step below 1/240 s, so 240 fps is not the ceiling
    env.update(extra)
    os.makedirs(out, exist_ok=True)
    g = rig.Game.start(save=rig.default_save(), name="gpu_" + name, port=port, env=env,
                       data_dir=os.path.join(ROOT, "build", "gpu_bench", "data_" + name))
    results = {}
    print("%-8s %5s %11s %8s %7s %7s %7s %7s %7s %7s" % ("spot", "scale", "drawn", "GPU ms", "shown", "fps", "game ms", "passes",
                                                          "load MB", "store MB"), flush=True)
    try:
        g.wait_ingame(settle=1.0)
        g.invincible()
        g.prime()
        for spot in spots:
            x, y, heading, hour, weather = SPOTS[spot]
            g.set_time(hour)
            g.weather(weather)
            g.teleport(x, y, -100.0, heading=heading)
            time.sleep(4.0)
            for scale in scales:
                g.cmd("setting display.scale %d" % scale)
                time.sleep(0.5)
                r = measure(g, seconds, int(env["PS2X_RHI_GPU_TIME"]))
                r["size"] = g.cmd("rendersize")
                results["%s_%d" % (spot, scale)] = r
                p = r["perf"]
                print("%-8s %5d %11s %8.2f %7.1f %7.1f %7.2f %7.1f %7.0f %7.0f" % (
                    spot, scale, r["size"], r["busy"], r["shown"], p.get("game_fps", 0), p.get("game_ms", 0), r.get("passes", 0),
                    r.get("load", 0), r.get("store", 0)), flush=True)
                if passes:
                    for frag, vert, n, load, store, what in r["rows"][:24]:
                        print("      %7.3f %6.3f ms %5.1fx %6.0f /%5.0f MB  %s" % (frag, vert, n, load, store, what), flush=True)
                if shots:
                    g.cmd("screenshot " + os.path.abspath(os.path.join(out, "%s_%d.png" % (spot, scale))))
    finally:
        g.quit()
    with open(os.path.join(out, "gpu_bench.json"), "w", encoding="utf-8") as f:
        json.dump({"env": env, "results": results}, f, indent=1)
    return results


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", nargs="?")
    ap.add_argument("--name", default="bench")
    ap.add_argument("--scales", default="1,2,3,4", help="internal resolutions (multiples of 640x448)")
    ap.add_argument("--spots", default="city,night", help=", ".join(SPOTS))
    ap.add_argument("--seconds", type=float, default=4.0, help="measured per resolution")
    ap.add_argument("--output", default="2560x1600", help="the size the picture is composed at")
    ap.add_argument("--aspect", default="1610", help="VCS_ASPECT: 43, 1610, 169, 219, 329")
    ap.add_argument("--port", type=int, default=47670)
    ap.add_argument("--passes", action="store_true", help="the passes of each measurement")
    ap.add_argument("--shots", action="store_true", help="a screenshot of each measurement")
    ap.add_argument("env", nargs="*", help="ENV=VAL for the game")
    a, rest = ap.parse_known_args()
    pairs = [p for p in a.env + rest if "=" in p]
    if a.out and "=" in a.out:
        pairs.append(a.out)
        a.out = None
    run(a.out or os.path.join(ROOT, "build", "gpu_bench", a.name), a.name, [int(s) for s in a.scales.split(",")], a.spots.split(","),
        a.seconds, a.output, a.aspect, a.port, dict(p.split("=", 1) for p in pairs), a.passes, a.shots)


if __name__ == "__main__":
    main()
