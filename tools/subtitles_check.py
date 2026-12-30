#!/usr/bin/env python3
"""Check dialogue against the player's disc in Shakedown, with a copy of the Fort Baxter card.

    python tools/subtitles_check.py [OUT] [--port 47635]

Compare the actual HUD buffer to GXT, check the queued text stays English, and save pictures for
inspecting accents, wrapping and centring. Replay a line through the game's script commands to
check the language switch, ordinary messages and the game's Subtitles switch independently.
"""
import argparse
from pathlib import Path
import struct
import time

import hud_check
import rig
import toolchain as tc
import vcs_disc

# Persisted values in audio.subtitle_language and the corresponding disc files.
LANGUAGES = {0: "ENGLISH", 1: "SPANISH", 2: "FRENCH", 3: "GERMAN", 4: "ITALIAN", 5: "AMERICAN"}


def mission_text(iso, language):
    data = iso.read_file(iso.find(language + ".GXT"))
    size, = struct.unpack_from("<I", data, 4)
    offset = next(p for name, p in struct.iter_unpack("<8sI", data[8:8 + size]) if name.rstrip(b"\0") == b"MAR_A1")
    size, = struct.unpack_from("<I", data, offset + 12)
    end = offset + 16 + size
    lines = {}
    for p, key in struct.iter_unpack("<I8s", data[offset + 16:end]):
        start = end + 8 + p
        lines[key.rstrip(b"\0")] = data[start:start + 512].decode("utf-16-le").split("\0", 1)[0]
    return lines


def check(out, port):
    iso = vcs_disc.IsoImage(tc.find_iso())
    lines = {value: mission_text(iso, language) for value, language in LANGUAGES.items()}
    english, spanish = lines[0], lines[1]
    out.mkdir(parents=True, exist_ok=True)
    print(out, flush=True)
    g = rig.Game.start(save=rig.default_save(), name="subtitles_%d" % port, port=port, data_dir=str(out / "data"),
                       env={"VCS_FPS": "30", "VCS_MONITOR": "1920x1080", "VCS_SUBTITLE_LANGUAGE": "",
                            "VCS_ASPECT": "", "VCS_HUD": "", "PS2X_HW_SCALE": "",
                            "VCS_TRACE_HUDANCHOR": "100000", "VCS_TRACE_IM2D_DELAY": "0"})

    def shot(name):
        g.wait_frames(5)  # the HUD buffer changes before the frame containing that text is presented
        g.cmd("screenshot " + (out / (name + ".png")).as_posix())

    def text(ptr):
        return g.peek(ptr, 512).decode("utf-16-le", errors="replace").split("\0", 1)[0] if ptr else ""

    def check_position(wide):
        # The same two-line message should be centred at 16:9 and clear the radar (right edge x 122) at 4:3.
        anchors = hud_check.read_anchors(g.log_path)
        frame = anchors[-1][0]
        boxes = [(left, right) for f, part, left, right, _ in anchors
                 if f >= frame - 3 and part == 2 and right - left > 250]
        if not boxes or any(abs((left + right) / 2 - 320) > 4 if wide else left <= 122 for left, right in boxes):
            raise RuntimeError("unexpected subtitle positions: %s" % boxes)
        print("ok subtitle bounds", boxes[-1], flush=True)

    def expect(key, translations, label):
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            if text(g.u32(0x741210)) == english[key] and text(hud) == translations[key]:
                print("ok", label, flush=True)
                shot(label)
                return
            time.sleep(0.08)
        raise RuntimeError("did not see %s (%s) in both the original queue and the HUD" % (label, key))

    try:
        g.wait_ingame()
        choices = g.cmd("choices audio.subtitle_language").split("|")
        if choices != ["Original (English)", "Español", "Français", "Deutsch", "Italiano", "English (US)"]:
            raise RuntimeError("unexpected language choices: %s" % choices)
        prefs = g.u32(0x48F3D0) + 12
        hud = g.u32(0x48F374) + 0x1C
        g.cmd("poke 0x%x 01000000" % prefs)
        g.cmd("setting display.aspect 169")
        g.cmd("setting display.hud 2")
        g.cmd("setting display.scale 1")
        g.cmd("setting audio.subtitle_language 1")
        g.cmd("menu Audio")
        g.wait_frames(5)
        g.cmd("menu scroll 1")
        shot("audio")
        g.cmd("menu close")
        g.invincible(True)
        g.prime()
        print("16:9 render size", g.cmd("rendersize"), flush=True)
        g.mission(50)
        expect(b"MMRA101", spanish, "cutscene_es")
        g.cmd("press Shift 150")
        expect(b"MAA1_01", english, "objective_en")
        expect(b"MAA1_S0", spanish, "truck_es")
        check_position(True)

        # Let the truck conversation finish, then use a live TKEY name as a ScriptSpace-relative string.
        g.wait_frames(540, timeout=120)
        entries, count = struct.unpack("<II", g.peek(g.u32(0x48A2A0) + 16, 8))
        names = g.peek(entries, count * 12)
        S = rig.Scm
        space = g.u32(0x48741C)

        def replay(key, opcode=0x3EA):
            address = entries + names.index(key + b"\0")
            g.scm(S.op(opcode, S.i(address - space), S.i(3000), S.i(1)))

        key = b"MAA1_S0"
        for value, language in LANGUAGES.items():
            if value in (0, 1):
                continue  # Spanish already came from the mission. Check Original below.
            g.cmd("setting audio.subtitle_language %d" % value)
            replay(key)
            expect(key, lines[value], "wide_" + language.lower())
            check_position(True)

        g.cmd("setting display.aspect 43")
        g.cmd("setting display.scale 2")
        g.wait_frames(10)
        print("4:3 render size", g.cmd("rendersize"), flush=True)
        g.cmd("setting audio.subtitle_language 0")
        replay(key)
        expect(key, english, "original")
        previous = english[key]
        for value, language in LANGUAGES.items():
            if value == 0:
                continue
            g.cmd("setting audio.subtitle_language %d" % value)
            g.wait_frames(4)
            if text(hud) != previous:
                raise RuntimeError("switch changed dialogue already on screen")
            replay(key)
            expect(key, lines[value], "replay_" + language.lower())
            check_position(False)
            previous = lines[value][key]

        # The long Italian line above uses plain ASCII. Include an accented line as well.
        g.cmd("setting audio.subtitle_language 4")
        replay(b"MAA1_S3")
        expect(b"MAA1_S3", lines[4], "italian_accent")
        replay(key, 0x57)
        expect(key, english, "ordinary_message")
        g.wait_frames(110)
        g.cmd("poke 0x%x 00000000" % prefs)
        g.wait_frames(3)
        replay(key)
        g.wait_frames(5)
        if g.u32(0x741210) or text(hud):
            raise RuntimeError("dialogue shown with subtitles off")
        print("ok subtitles off", flush=True)
    finally:
        g.quit()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("out", nargs="?", type=Path,
                        default=Path(tc.ROOT) / "build" / "subtitles" / time.strftime("%Y%m%d-%H%M%S"))
    parser.add_argument("--port", type=int, default=47635)
    args = parser.parse_args()
    check(args.out.resolve(), args.port)
