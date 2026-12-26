#!/usr/bin/env python3
"""Graphics > Resolution in the running game (docs/SETTINGS_MENU_WIDESCREEN.md "Resolution").

    python tools/resolution_check.py [OUT]      (default build/resolution/check; about a minute)

Each run uses a copy of the game in a folder of its own with its own vcs.ini, so the player's settings are neither read
nor written. Checked: old display.scale / scale values become a resolution, vcs.ini's text is read and a bad one
refused, and a resolution chosen in the game is the size the picture is drawn at from the next frames on. Screenshots
of each size and of the menu go to OUT. Two games run at a time.
"""
import concurrent.futures
import os
import re
import shutil
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gamectl  # noqa: E402
import rig  # noqa: E402
import toolchain as tc  # noqa: E402

ORIGINAL = "640x448"


class Check:
    def __init__(self, out):
        self.out, self.failed = out, 0

    def ok(self, name, cond, detail=""):
        self.failed += not cond
        print("%s  %s%s" % ("ok  " if cond else "FAIL", name, "  (%s)" % detail if detail else ""), flush=True)

    def start(self, name, ini, port, save=None, env=None):
        folder = os.path.join(self.out, name)
        shutil.rmtree(folder, ignore_errors=True)
        os.makedirs(folder)
        exe = os.path.join(folder, os.path.basename(tc.VCS_EXE))
        shutil.copy2(tc.VCS_EXE, exe)
        with open(os.path.join(folder, "vcs.ini"), "w", encoding="utf-8") as f:
            f.write(ini)
        return rig.Game.start(save=save, name="resolution_" + name, port=port, data_dir=os.path.join(folder, "data"),
                              seconds=240, env={"VCS_EXE": exe, "PS2X_CAPTURE_SIZE": "1920x1200", **(env or {})})

    @staticmethod
    def setting(g, value=None):
        r = gamectl.send("setting display.resolution" + (" " + value if value else ""), port=g.port)
        return r[3:] if r.startswith("ok ") else r

    def boot(self, name, ini, port, fullscreen="0"):
        """The resolution a vcs.ini gives, once the window is up."""
        g = self.start(name, ini, port, env={"VCS_FULLSCREEN": fullscreen})
        try:
            return self.setting(g)
        finally:
            g.quit()

    def boots(self, port):
        def lines(res):
            return int(res.split("x")[1])
        own = self.boot("match_window", "display.scale=0\n", port, "1")
        self.ok("Match window in full screen becomes the monitor's own", own != ORIGINAL, own)
        got = self.boot("match_windowed", "display.scale=0\nwindow.width=640\nwindow.height=448\n", port)
        self.ok("Match window in a window stays near the window's size", lines(got) < lines(own), got)
        got = self.boot("x8", "display.scale=8\n", port)
        self.ok("8x comes down to the monitor's own", got == own if lines(own) < 8 * 448 else lines(got) <= lines(own), got)
        for name, ini, n in (("x2", "display.scale=2\n", 2), ("x3", "display.scale=3\n", 3), ("x3_old_key", "scale=3\n", 3),
                             ("x4", "display.scale=4\n", 4)):
            got = self.boot(name, ini, port)
            self.ok("%s: the monitor's own at most, else close to %d lines" % (name, n * 448),
                    got == own if n * 448 >= lines(own) else lines(got) <= lines(own) and abs(lines(got) - n * 448) <= 400, got)
        for name, ini, want, what in (
                ("x1", "display.scale=1\n", ORIGINAL, "1x stays the original"),
                ("new_wins", "display.scale=3\ndisplay.resolution=1280x720\n", "1280x720", "a saved resolution wins"),
                ("once", "display.scale=8\nsettings.version=1\n", ORIGINAL, "converted once: not with settings.version there"),
                ("bad", "display.resolution=12x\n", ORIGINAL, "bad text in vcs.ini is ignored")):
            got = self.boot(name, ini, port)
            self.ok(what, got == want, got)

    def drawn(self, g):
        """The size the log says the picture is drawn at, last."""
        with open(g.log_path, encoding="utf-8", errors="replace") as f:
            sizes = re.findall(r"\[gs-hw\] resolution (\d+x\d+): the picture is drawn at (\d+)x(\d+)", f.read())
        return (sizes[-1][0], int(sizes[-1][1]), int(sizes[-1][2])) if sizes else None

    def play(self, port):
        g = self.start("play", "display.scale=2\ndisplay.aspect=169\n", port, save=rig.default_save())
        try:
            g.wait_ingame()
            first = self.setting(g)
            self.ok("2x becomes a resolution", int(first.split("x")[1]) >= 720 and first != ORIGINAL, first)
            labels = g.cmd("choices display.resolution").split("|")
            sizes = [tuple(int(n) for n in label.split(" ")[0].split("x")) for label in labels]
            own = sizes[-1]
            self.ok("the list goes from the original to the monitor's own", labels[0] == ORIGINAL + " (original)" and
                    labels[-1].endswith("(monitor)") and sizes == sorted(set(sizes)) and
                    all(w <= own[0] and h <= own[1] for w, h in sizes), ", ".join(labels))
            self.ok("only the monitor's shape, but for the original",
                    all(abs(w * own[1] / (h * own[0]) - 1) < 0.03 for w, h in sizes[1:]))
            self.setting(g, "700x700")
            self.ok("a size typed by hand is listed while it is chosen", "700x700" in g.cmd("choices display.resolution").split("|"))
            half = (own[0] // 2, own[1] // 2)
            want = ["%dx%d (recommended)" % half] if sys.platform == "darwin" and half[1] >= 720 else []
            marked = [label for label in labels if "recommended" in label]
            self.ok("macOS: half the monitor's is recommended (elsewhere none)", marked == want, str(marked))
            for value, aspect, want in (("1280x720", 169, (1280, 720)), ("1920x1080", 43, (1440, 1080)),
                                        ("2560x1600", 169, (2560, 1440)), ("800x600", 169, (800, 450))):
                g.cmd("setting display.aspect %d" % aspect)
                self.setting(g, value)
                time.sleep(1.5)
                self.ok("%s at aspect %d is drawn at %dx%d" % (value, aspect, *want), self.drawn(g) == (value, *want), str(self.drawn(g)))
                g.cmd("screenshot " + os.path.join(self.out, "%s_%d.png" % (value, aspect)))
            g.cmd("setting display.aspect 169")
            self.ok("back to the original", self.setting(g, ORIGINAL) == ORIGINAL)
            time.sleep(1.5)
            g.cmd("screenshot " + os.path.join(self.out, "original_169.png"))
            for bad in ("0x0", "99999x99999", "2", "wide"):
                r = self.setting(g, bad)
                self.ok("%s refused" % bad, r.startswith("error") and self.setting(g) == ORIGINAL, r)
            self.setting(g, (marked or ["1920x1080"])[0].split(" ")[0])
            g.cmd("menu Graphics")
            time.sleep(1.0)
            g.cmd("screenshot " + os.path.join(self.out, "menu.png"))
            f0 = int(g.cmd("frames"))
            time.sleep(1.0)
            self.ok("the game still runs", g.alive() and int(g.cmd("frames")) > f0)
        finally:
            g.quit()


def main():
    c = Check(os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(tc.BUILD, "resolution", "check")))
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        for job in [pool.submit(c.play, 47691), pool.submit(c.boots, 47692)]:
            job.result()
    print("%d failed" % c.failed if c.failed else "all passed")
    sys.exit(1 if c.failed else 0)


if __name__ == "__main__":
    main()
