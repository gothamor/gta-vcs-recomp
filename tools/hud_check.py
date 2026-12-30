#!/usr/bin/env python3
"""HUD "Screen edges" check (src/game/vcs_hud.cpp, game-internals.md 6f "Radar and text"): the radar stays at the left
edge and centred text lines in the middle. Also check the free-aim circle at 16:9, 21:9 and 32:9 (#168).

    python tools/hud_check.py [OUT] [--port 47630]

From the Fort Baxter card with the HUD at the screen edges (VCS_HUD=2; hidden), aim a pistol at the airport and
measure the ring in screenshots. Then at 16:9 throw a car into the air three times to show stunt texts
("Distance: ... Height: ...", "INSANE STUNT BONUS") under the help texts the card still has. The anchors come
from VCS_TRACE_HUDANCHOR. Passes when every
radar primitive went to the left edge and every centred line to the middle (its box centred on x 320 of 640, the stunt
lines' right-shifted rect moved there too), in enough frames with a centred line. What broke (reported by the user,
2026-11-01): the radar's map tiles reach far past its circle, so bottom text near it was grouped with the radar and
the pair flipped between the left edge and the middle as the map turned. Results: OUT/result.json and screenshots
(default OUT: build/hud_check/<date-time>). Exit code 0 = pass.
"""
import argparse
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rig  # noqa: E402
import toolchain as tc  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AIRPORT = (-1400.0, -1150.0)  # the apron at Escobar International: room to land a jump
CAR_MOVE_SPEED = 0x140        # the vehicle's move speed (game units per frame; 1.0 = 50 m/s)
ASPECTS = (169, 219, 329)
ELEMENT = re.compile(r"\[hud-anchor\]\s+x\s+(-?\d+)\.\.\s*(-?\d+) y\s+(-?\d+)\.\.\s*(-?\d+) prims\s+\d+ part (\d)( menu)? -> (\w+)")


def read_anchors(log):
    """[(frame index, part, x0, x1, anchor)] from the VCS_TRACE_HUDANCHOR lines"""
    out, frame = [], -1
    with open(log, errors="replace") as f:
        for line in f:
            if line.startswith("[hud-anchor] frame"):
                frame += 1
                continue
            m = ELEMENT.match(line)
            if m and not m.group(6):
                out.append((frame, int(m.group(5)), int(m.group(1)), int(m.group(2)), m.group(7)))
    return out


def aim_shots(g, out):
    """At the airport the white ring and dot stand out against the dark runway."""
    s = rig.Scm
    g.cmd("setting mouse.free_aim 1")
    g.scm(s.op(s.GIVE_WEAPON_TO_CHAR, s.PLAYER, s.i(19), s.i(200)))
    g.wait_frames(30)
    g.cmd("key mouseright down")
    g.wait_frames(30)
    for aspect in ASPECTS:
        g.cmd("setting display.aspect %d" % aspect)
        g.wait_frames(12)
        if "active=1" not in g.cmd("aimstate") or g.u32(0x6F44D0 + 0x70) != 11:
            raise RuntimeError("Free aim did not engage")
        g.cmd("screenshot " + os.path.join(out, "aim_%d.png" % aspect))
    g.cmd("key mouseright up")
    g.cmd("setting display.aspect 169")
    g.wait_frames(15)


def measure_ring(path, aspect):
    w, h, rows = tc.read_png(path)
    # The presenter fits the selected aspect into the capture. The ring spans about 6% of its height.
    ratio = (aspect // 10) / 9
    height = min(h, w / ratio)

    # Find the brightest arc on each side, averaging a narrow strip to ignore individual bright pixels.
    def white(x, y):
        start = (w // 2 + x) * 3
        return min(rows[h // 2 + y][start:start + 3])

    def radius(x, y):
        limit = 0.09 if x else 0.045  # even the stretched 32:9 ring, but stay below the horizon
        return max(range(round(height * 0.012), round(height * limit)),
                   key=lambda d: sum(white(x * d + y * k, y * d + x * k) for k in range(-3, 4)))

    left, right, top, bottom = radius(-1, 0), radius(1, 0), radius(0, -1), radius(0, 1)
    dx, dy = left + right, top + bottom
    # Pixel centres are half a pixel in. Allow one source pixel for the game's integer vertices.
    centred = abs(right - left + 1) / 2 <= height * ratio / 640 and abs(bottom - top + 1) / 2 <= height / 448
    return {"width": dx, "height": dy, "centred": centred,
            "pass": centred and 0.05 * height < dy < 0.07 * height and abs(dx - dy) <= max(3, dy * 0.1)}


def check(out, port=None):
    os.makedirs(out, exist_ok=True)
    env = {"VCS_ASPECT": "", "VCS_HUD": "2", "VCS_TRACE_HUDANCHOR": "100000", "VCS_TRACE_IM2D_DELAY": "0",
           "PS2X_CAPTURE_SIZE": "1600x900"}
    g = rig.Game.start(save=rig.default_save(), name="hud_check", port=port, env=env)
    try:
        g.wait_ingame()
        g.invincible(True)
        g.prime()
        g.teleport(AIRPORT[0], AIRPORT[1], -100.0, 0.0)
        time.sleep(3)
        aim_shots(g, out)
        g.spawn_car(211)
        time.sleep(3)
        for k in range(3):
            car = g.u32(g.player()[0] + 0x450)
            _, (x, y, z), _ = g.player()
            g.cmd("pokef 0x%x 1 0 0 0 0 1 0 0 0 0 1 0 %f %f %f" % (car, x, y, z + 1.0))
            g.cmd("pokef 0x%x 0 0.6 0.3 0 0 0 0 0" % (car + CAR_MOVE_SPEED))
            for s in range(10):
                time.sleep(0.6)
                g.cmd("screenshot " + os.path.join(out, "jump%d_%02d.png" % (k, s)))
            time.sleep(1)
    finally:
        g.quit()
    anchors = read_anchors(g.log_path)
    radar = [a for a in anchors if a[1] == 1]
    centred = [a for a in anchors if a[1] == 2]
    off_centre = [a for a in centred if abs((a[2] + a[3]) / 2.0 - 320.0) > 4.0]
    res = {
        "aim": {a: measure_ring(os.path.join(out, "aim_%d.png" % a), a) for a in ASPECTS},
        "frames": len({a[0] for a in anchors}),
        "radar_prims": len(radar),
        "radar_not_left": len([a for a in radar if a[4] != "left"]),
        "centred_frames": len({a[0] for a in centred}),
        "centred_not_middle": len([a for a in centred if a[4] != "centre"]),
        "centred_off_centre": len(off_centre),
        "off_centre_examples": off_centre[:5],
    }
    res["pass"] = (all(r["pass"] for r in res["aim"].values()) and
                   res["radar_prims"] > 0 and res["radar_not_left"] == 0 and res["centred_frames"] >= 30 and
                   res["centred_not_middle"] == 0 and res["centred_off_centre"] == 0)
    json.dump(res, open(os.path.join(out, "result.json"), "w"), indent=1)
    return res


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", nargs="?")
    ap.add_argument("--port", type=int)
    a = ap.parse_args()
    out = os.path.abspath(a.out or os.path.join(ROOT, "build", "hud_check", time.strftime("%Y%m%d-%H%M%S")))
    res = check(out, a.port)
    print(json.dumps(res))
    print("PASS" if res["pass"] else "FAIL", "-", out)
    return 0 if res["pass"] else 1


if __name__ == "__main__":
    sys.exit(main())
