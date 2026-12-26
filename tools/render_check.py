#!/usr/bin/env python3
"""Does the picture stay the same with the renderer's optimisations? (docs/PERFORMANCE.md 33)

    python tools/render_check.py [OUT] [--scenes city,drive,...] [--scales 1,3] [--opt MASK] [--every 5] [--seconds 4]
                                 [--targets] [--dump] [--again] [--tolerance 0] [ENV=VAL ...]

The game runs with PS2X_HW_COMPARE: every recorded frame is drawn twice, by the renderer as it is and by one with every
optimisation off (PS2X_HW_OPT=0, the renderer before 2026-12-26), from the same input. Every n-th shown picture is read
back from both and compared pixel by pixel: the picture on screen with its HUD, and the drawn and shown frames at the
internal resolution. So a difference is the renderer's, not another moment of the game.

Prints per scene and picture how many pixels ever differed and by how much (0..255); exit code 1 when more than
--tolerance pixels of a picture do. --dump keeps both pictures and their difference (x32) in OUT/pictures. --opt: the
optimisations to check (HwOptimisation bits in gs_hw.cpp), to find the one that differs. OUT: build/render_check/<name>.

--again: for anisotropic filtering (PS2X_HW_ANISO=4), which a graphics card need not do the same way twice - on an M1 the
old renderer differs from itself in a few pixels at the edges of triangles. Every frame is drawn a third time, by the old
renderer again, and the check is whether the new picture is the odd one out of the three more often than an old one is.
"""
import argparse
import os
import re
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rig  # noqa: E402

ROOT = rig.ROOT


def spot(x, y, heading, hour, weather=0):
    def go(g):
        g.set_time(hour)
        g.weather(weather)
        g.teleport(x, y, -100.0, heading=heading)
        time.sleep(3.0)
    return go


def drive(hour, weather=0, model=211):
    def go(g):
        spot(-675.0, 1425.0, 90.0, hour, weather)(g)
        g.autodrive(model=model, speed=30.0)
        time.sleep(3.0)
    return go


def pause_map(g):
    spot(-675.0, 1425.0, 90.0, 12)(g)
    g.cmd("press Escape 150")
    time.sleep(1.5)


def leave_pause(g):
    g.cmd("press Escape 150")
    time.sleep(1.5)


def blasts(g):
    """The next of the game's explosions (ADD_EXPLOSION: grenade, molotov, rocket, car ...), up the street, in front of the camera"""
    S = rig.Scm
    _, (x, y, z), _ = g.player()
    kind = g.blasts = getattr(g, "blasts", -1) + 1
    dx, dy = ((0.0, 9.0), (-4.0, 14.0), (4.0, 14.0), (0.0, 22.0))[kind % 4]
    g.scm(S.op(0x013C, S.f(x + dx), S.f(y + dy), S.f(z), S.i(kind % 8)))


def cutscene(g):
    """Mission 50's opening: actors up close, the bars. The last scene of a run: the mission stays on"""
    g.mission(50)
    time.sleep(6.0)


# name: (go there, leave again, and what to do every half second of the comparison)
SCENES = {
    "city": (spot(-675.0, 1425.0, 90.0, 12), None),
    "night": (spot(-675.0, 1425.0, 90.0, 22), None),
    "beach": (spot(575.0, 175.0, 0.0, 12), None),
    "rain": (spot(1325.0, -325.0, 180.0, 21, 2), None),
    "west": (spot(-1425.0, -575.0, 270.0, 19), None),
    "fog": (spot(-1425.0, 925.0, 45.0, 6, 3), None),
    "pause": (pause_map, leave_pause),
    "drive": (drive(12), None),
    "drive_night": (drive(23, 2), None),
    "explosions": (spot(-675.0, 1425.0, 0.0, 20), None, blasts),
    "cutscene": (cutscene, None),
}


def pictures(text):
    """[compare] lines -> [{picture: (w, h, differ, max, sum, alpha, max alpha, with --again how many pixels each of the three is
    alone with and by how much at most) or the text of a size mismatch}]"""
    out = []
    for line in text.splitlines():
        if not line.startswith("[compare] "):
            continue
        entry = {}
        for part in line.split(" | ")[1:]:
            m = re.match(r"(\S+) (\d+)x(\d+) differ=(\d+) max=(\d+) sum=(\d+) at=\d+,\d+ alpha=(\d+)/(\d+)"
                         r"(?: alone=(\d+)/(\d+)/(\d+) by=(\d+)/(\d+)/(\d+))?", part)
            name = part.split(" ", 1)[0]
            entry[name] = tuple(int(v or 0) for v in m.groups()[1:]) if m else part
        out.append(entry)
    return out


def no_more_than(new, old):
    """`new` odd ones out against the two old pictures' `old`: no more than chance makes of the same rate"""
    each = sum(old) / 2.0
    return new <= 1.5 * each + 3.0 * each ** 0.5 + 10


def report(scene, scale, entries, tolerance, again=False):
    """One line per picture; True when all are the same (again: when the new one is no odder than the old one is)"""
    ok = bool(entries)
    names = []
    for e in entries:
        names += [n for n in e if n not in names]
    if not entries:
        print("%-12s %5s  nothing compared" % (scene, scale), flush=True)
    for name in names:
        got = [e[name] for e in entries if name in e]
        numbers = [v for v in got if isinstance(v, tuple)]
        other = [v for v in got if not isinstance(v, tuple)]
        if other:
            ok = False
            print("%-12s %5s  %-8s sizes differ: %s" % (scene, scale, name, other[0]), flush=True)
        if not numbers:
            continue
        w, h = numbers[-1][:2]
        bad = [v for v in numbers if v[2] or v[5]]
        worst = max(numbers, key=lambda v: v[2])
        alpha = max(numbers, key=lambda v: v[5])
        same = worst[2] <= tolerance
        if again:
            alone = [sum(v[7 + i] for v in numbers) for i in range(3)]
            by = [max(v[10 + i] for v in numbers) for i in range(3)]
            same = no_more_than(alone[0], alone[1:])
            print("%-12s %5s  %-8s %4dx%-4d %3d compared; the odd one out of three: new %d, old %d, old again %d pixels, "
                  "by at most %d, %d, %d%s" % ((scene, scale, name, w, h, len(numbers)) + tuple(alone) + tuple(by) +
                                               ("" if same else "   <--",)), flush=True)
            ok = ok and same
            continue
        ok = ok and same
        print("%-12s %5s  %-8s %4dx%-4d %3d compared, %3d differ; worst: %7d pixels (%.4f%%) by at most %d, alpha %d by %d%s" % (
            scene, scale, name, w, h, len(numbers), len(bad), worst[2], 100.0 * worst[2] / (w * h), max(v[3] for v in numbers),
            alpha[5], max(v[6] for v in numbers), "" if same else "   <--"), flush=True)
    return ok


def run(out, name, scenes, scales, every, seconds, tolerance, port, extra, targets=False, dump=False, opt=None, again=False):
    env = {"VCS_ASPECT": "1610", "VCS_TIMING": "1", "VCS_FPS": "0", "VCS_VSYNC": "0", "VCS_HUD": "2", "PS2X_FRAME_STATS": "0",
           "PS2X_HW_OUTPUT": "1920x1200", "VCS_PERF_OVERLAY": "0", "PS2X_HW_COMPARE": str(every)}
    if targets:
        env["PS2X_HW_COMPARE_TARGETS"] = "1"
    if again:
        env["PS2X_HW_COMPARE_AGAIN"] = "1"
    if opt is not None:
        env["PS2X_HW_OPT"] = opt
    env.update(extra)
    os.makedirs(out, exist_ok=True)
    if dump:
        folder = os.path.join(out, "pictures")
        shutil.rmtree(folder, ignore_errors=True)
        os.makedirs(folder)
        env["PS2X_HW_COMPARE_DUMP"] = folder
    g = rig.Game.start(save=rig.default_save(), name="check_" + name, port=port, env=env,
                       data_dir=os.path.join(ROOT, "build", "render_check", "data_" + name))
    ok = True
    try:
        g.wait_ingame(settle=1.0)
        g.invincible()
        g.prime()
        for scene in scenes:
            go, leave = SCENES[scene][:2]
            during = SCENES[scene][2] if len(SCENES[scene]) > 2 else None
            go(g)
            for scale in scales:
                g.cmd("setting display.scale %d" % scale)
                time.sleep(1.0)
                offset = os.path.getsize(g.log_path)
                end = time.time() + seconds
                while during and time.time() < end:
                    during(g)
                    time.sleep(0.5)
                time.sleep(max(0.0, end - time.time()))
                with open(g.log_path, encoding="utf-8", errors="replace") as f:
                    f.seek(offset)
                    ok = report(scene, "%dx" % scale, pictures(f.read()), tolerance, again) and ok
            if leave:
                leave(g)
    finally:
        g.quit()
    print("[render-check] " + (("as the old renderer against itself" if again else "the same picture") if ok else "DIFFERENT") +
          " (log: %s)" % g.log_path, flush=True)
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out", nargs="?")
    ap.add_argument("--name", default="check")
    ap.add_argument("--scenes", default="city,night,beach,rain,pause,drive", help=", ".join(SCENES))
    ap.add_argument("--scales", default="3", help="internal resolutions (multiples of 640x448)")
    ap.add_argument("--opt", help="PS2X_HW_OPT: the optimisations to check (default: all)")
    ap.add_argument("--every", type=int, default=5, help="compare every n-th shown picture")
    ap.add_argument("--seconds", type=float, default=4.0, help="per scene and resolution")
    ap.add_argument("--tolerance", type=int, default=0, help="pixels of a picture that may differ")
    ap.add_argument("--targets", action="store_true", help="compare every render target, not only the picture's")
    ap.add_argument("--dump", action="store_true", help="keep the first pictures that differ")
    ap.add_argument("--again", action="store_true", help="three pictures of every frame (anisotropic filtering)")
    ap.add_argument("--port", type=int, default=47680)
    ap.add_argument("env", nargs="*", help="ENV=VAL for the game")
    a, rest = ap.parse_known_args()
    pairs = [p for p in a.env + rest if "=" in p]
    if a.out and "=" in a.out:
        pairs.append(a.out)
        a.out = None
    ok = run(a.out or os.path.join(ROOT, "build", "render_check", a.name), a.name, a.scenes.split(","),
             [int(s) for s in a.scales.split(",")], a.every, a.seconds, a.tolerance, a.port, dict(p.split("=", 1) for p in pairs),
             a.targets, a.dump, a.opt, a.again)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
