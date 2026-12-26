#!/usr/bin/env python3
"""Graphics > Internal resolution goes no further than the monitor's (docs/SETTINGS_MENU_WIDESCREEN.md).

    python tools/resolution_check.py [OUT]      (default build/resolution/check; about a minute)

Each start uses a copy of the game in OUT with a vcs.ini of its own, so the player's settings are neither read nor
written, and a pretended monitor (VCS_MONITOR). Checked: the multiples the menu offers on several monitors, an old
setting above the monitor's coming down to Match window once (settings.version) and one below it staying, the Balanced
preset, and the size really drawn at, changed while the game runs. Two games run at a time.
"""
import concurrent.futures
import os
import re
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import rig  # noqa: E402
import toolchain as tc  # noqa: E402

MATCH = "0"
# monitor, display.aspect, the multiples offered (then Match window)
OFFERED = [("1366x768", 169, "1"), ("1920x1080", 169, "12"), ("2560x1440", 169, "123"), ("2560x1440", 219, "12"),
           ("3440x1440", 219, "123"), ("2560x1600", 0, "123"), ("3840x2160", 169, "1234"), ("7680x4320", 169, "123468")]
# monitor, vcs.ini, display.scale after the start, what
STARTS = [("1920x1080", "display.scale=8\n", MATCH, "8x on 1080p comes down"),
          ("1920x1080", "scale=3\n", MATCH, "3x on 1080p comes down (the older key)"),
          ("1920x1080", "display.scale=2\n", "2", "2x on 1080p stays"),
          ("2560x1440", "display.scale=3\n", "3", "3x on 1440p stays"),
          ("3840x2160", "display.scale=6\n", MATCH, "6x on 4K comes down"),
          ("3840x2160", "display.scale=4\n", "4", "4x on 4K stays"),
          ("1920x1080", "display.scale=8\nsettings.version=1\n", "8", "only once: not with settings.version there"),
          ("1920x1080", "", "1", "a new player has 1x")]


class Check:
    def __init__(self, out):
        self.out, self.failed = out, 0
        shutil.rmtree(out, ignore_errors=True)

    def ok(self, name, cond, detail=""):
        self.failed += not cond
        print("%s  %s%s" % ("ok  " if cond else "FAIL", name, "  (%s)" % detail if detail else ""), flush=True)

    def start(self, name, ini, port, monitor, env=None, save=None):
        folder = os.path.join(self.out, "game%d" % port)  # one copy of the game per port
        os.makedirs(folder, exist_ok=True)
        exe = os.path.join(folder, os.path.basename(tc.VCS_EXE))
        if not os.path.isfile(exe):
            shutil.copy2(tc.VCS_EXE, exe)
        with open(os.path.join(folder, "vcs.ini"), "w", encoding="utf-8") as f:
            f.write(ini)
        return rig.Game.start(save=save, name="resolution_" + name, port=port, data_dir=os.path.join(folder, "data"), seconds=120,
                              env={"VCS_EXE": exe, "VCS_MONITOR": monitor, "PS2X_HW_RT_LOG": "1", **(env or {})})

    def starts(self, port):
        for i, (monitor, ini, want, what) in enumerate(STARTS):
            g = self.start("start%d" % i, "display.aspect=169\n" + ini, port, monitor)
            try:
                got = g.cmd("setting display.scale")
            finally:
                g.quit()
            self.ok(what, got == want, got)

    def offered(self, port):
        for i, (monitor, aspect, want) in enumerate(OFFERED):
            g = self.start("offer%d" % i, "display.aspect=%d\n" % aspect, port, monitor)
            try:
                labels = g.cmd("choices display.scale")
                g.cmd("setting presets.balanced")
                balanced = g.cmd("setting display.scale")
            finally:
                g.quit()
            got = "".join(label[0] for label in labels.split("|")[:-1])
            self.ok("%s, aspect %d offers %s" % (monitor, aspect, labels), got == want and labels.endswith("Match window"))
            self.ok("  Balanced there", balanced == ("2" if int(monitor.split("x")[1]) >= 896 else MATCH), balanced)

    def drawn(self, port):
        """Changed while the game runs: the size the menu reports, and the drawn frame's (FBP 140) in the renderer's list
        of targets, which it logs every 5 s."""
        visible = os.environ.get("VCS_TEST_VISIBLE") == "1"  # a hidden window is not held to the monitor
        games = [("2560x1600", "display.aspect=169\ndisplay.scale=2\n", [(None, (1707, 896)), (3, (2560, 1344)), (1, (853, 448)), (0, None)])]
        if visible:
            games.append(("800x600", "display.aspect=43\ndisplay.scale=1\n", [(None, (640, 448)), (0, (800, 600))]))
        for monitor, ini, steps in games:
            g = self.start("drawn", ini, port, monitor, save=rig.default_save())
            try:
                g.wait_ingame()
                for scale, want in steps:
                    if scale is not None:
                        g.cmd("setting display.scale %d" % scale)
                    time.sleep(0.5)
                    told = tuple(int(n) for n in g.cmd("rendersize").split("x"))
                    seen = os.path.getsize(g.log_path)
                    end, got = time.time() + 12, []
                    while not got and time.time() < end:
                        time.sleep(0.3)
                        with open(g.log_path, encoding="utf-8", errors="replace") as f:
                            f.seek(seen)
                            got = re.findall(r"target fbp 140: \d+x\d+ PS2 pixels, \d+x\d+ texels \(scale ([\d.]+) x ([\d.]+)", f.read())
                    size = (round(float(got[-1][0]) * 640), round(float(got[-1][1]) * 448)) if got else None
                    name = "%s on %s" % ("at the start" if scale is None else "%dx, live" % scale if scale else "Match window, live", monitor)
                    self.ok("%s: drawn at the size told" % name, size is not None and all(abs(a - b) <= 4 for a, b in zip(size, told)),
                            "%s, told %s" % (size, told))
                    if want:
                        self.ok("  which is %dx%d" % want, all(abs(a - b) <= 1 for a, b in zip(told, want)), str(told))
            finally:
                g.quit()


def main():
    c = Check(os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(tc.BUILD, "resolution", "check")))
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        for job in [pool.submit(c.offered, 47691), pool.submit(lambda: (c.starts(47692), c.drawn(47692)))]:
            job.result()
    print("%d failed" % c.failed if c.failed else "all passed")
    sys.exit(1 if c.failed else 0)


if __name__ == "__main__":
    main()
