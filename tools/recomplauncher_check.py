#!/usr/bin/env python3
"""Disc-free checks for RecompLauncher setup, downloads and card transfers. Uses temporary data only."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import backup
import build
import deps
import doctor
import save_transfer as saves
import toolchain as tc


class Profile(unittest.TestCase):
    def test_legacy_client(self):
        # Older clients pass setup arguments without the environment and only read stdout.
        # Use --check so even a regression cannot start a build or a game.
        launcher = Path(tc.ROOT) / ("VCSLauncher.app/Contents/MacOS/VCSLauncher" if tc.IS_MACOS else tc.exe("VCSLauncher"))
        if not launcher.is_file():
            self.skipTest("build the launcher first")
        env = dict(os.environ)
        for name in ("RECOMPLAUNCHER", "VCS_BUILD_DIR", "VCS_INSTALL_DIR", "VCS_DATA_DIR"):
            env.pop(name, None)
        for host in (None, "1"):
            if host:
                env["RECOMPLAUNCHER"] = host
            result = subprocess.run([launcher, "--check", "--recomplauncher"], env=env, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 1)
            self.assertIn(b"Update RecompLauncher", result.stdout)

    def test_release(self):
        doc = json.loads((Path(tc.ROOT) / "recomplauncher.json").read_text(encoding="utf-8"))
        self.assertEqual(doc["repo"], "gothamor/gta-vcs-recomp")
        self.assertEqual(doc["inputs"][0]["check"]["ids"], ["SLUS-21590"])
        self.assertEqual(doc["saves"], ["{data}/mc0", "{data}/mc1"])
        self.assertEqual(doc["config"][0]["file"][0]["path"], "{data}/build/vcs.ini")
        build, play = doc["prepare"], doc["start"]
        self.assertEqual(build["program"], play["program"])
        self.assertEqual(build["env"], play["env"])
        self.assertEqual(build["args"], ["--build", "--recomplauncher", "--iso", "{input:game}"])
        self.assertEqual(play["args"], ["--play", "--recomplauncher", "--iso", "{input:game}"])
        downloads = next(o for o in build["options"] if o["id"] == "download_tools")
        self.assertIs(downloads["default"], True)
        self.assertFalse(downloads.get("required"))
        self.assertNotIn("license", downloads)
        self.assertEqual(downloads["args"], ["--allow-tool-downloads"])
        self.assertEqual(build["done"], ["{data}/build/vcs-ready"])

    def test_download_refused(self):
        with patch.object(tc, "allow_tool_downloads", False), patch.object(tc, "urlopen") as fetch:
            with self.assertRaisesRegex(SystemExit, "Easy Setup"):
                tc._download_tool("test", {}, None, (), [])
            fetch.assert_not_called()

    def test_windows_tool_selection(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {"PATH": folder, "VCS_LLVM_MINGW": ""}), \
                patch.object(tc, "_mingw_usable", side_effect=lambda d: d == folder), \
                patch.object(tc, "_download_tool") as fetch:
            self.assertEqual(tc.llvm_mingw_bin(), folder)
            os.environ["VCS_LLVM_MINGW"] = folder
            with self.assertRaisesRegex(SystemExit, "VCS_LLVM_MINGW"):
                tc.llvm_mingw_bin()
            fetch.assert_not_called()

    def test_windows_upgrade_reuses_tools(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict(os.environ, {"VCS_LLVM_MINGW": ""}), \
                patch.object(tc, "MANAGED", True), patch.object(tc, "IS_WINDOWS", True), \
                patch.object(tc, "download_platform", return_value="windows"), patch.object(tc, "_download_tool") as fetch:
            old = Path(folder) / "build"
            new = Path(folder) / "recompdata/build/build-tools"
            compiler = old / "build-tools" / tc.LLVM_MINGW_DOWNLOADS["windows"][2] / "bin"
            cmake = old / "build-tools" / tc.CMAKE_DOWNLOADS["windows"][2] / "bin"
            ninja = old / "build-tools" / tc.NINJA_DOWNLOADS["windows"][2]
            for path in (compiler, cmake, ninja):
                path.mkdir(parents=True)
            with patch.object(tc, "DEFAULT_BUILD", str(old)), patch.object(tc, "TOOLS_DIR", str(new)), \
                    patch.object(tc, "_mingw_usable", side_effect=lambda d: d == str(compiler)):
                self.assertEqual(tc.llvm_mingw_bin(download=False), str(compiler))
                dirs = list(map(Path, tc._tool_dirs({})))
                self.assertIn(cmake, dirs)
                self.assertIn(ninja, dirs)
                self.assertFalse(new.exists())
                with patch.object(tc, "_mingw_usable", return_value=True):
                    self.assertEqual(tc.llvm_mingw_bin(), str(new / compiler.parent.name / "bin"))
                with patch.object(tc, "MANAGED", False):
                    self.assertIsNone(tc.llvm_mingw_bin(download=False))
                    self.assertNotIn(ninja, map(Path, tc._tool_dirs({})))
                fetch.assert_not_called()

    def test_upgrade_with_obsolete_library(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(tc, "DEPS_DIR", folder):
            root = Path(folder)
            pins = deps.declared()
            for dep in pins:
                (root / dep["name"]).mkdir()
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps({"platform": deps.this_platform(), "deps": pins}))
            old = root / "zlib" / "zconf.h.included"
            old.parent.mkdir()
            old.write_text("left by an older build")

            with patch.object(tc, "release_install", return_value=True), patch.object(doctor.shutil, "which", return_value=None):
                downloads = doctor.check_downloads()
                self.assertTrue(downloads["ok"] and downloads["bundled"])
            defines = tc.deps_defines(folder)
            self.assertIn("-DFETCHCONTENT_FULLY_DISCONNECTED=ON", defines)
            for dep in pins:
                self.assertIn("-DFETCHCONTENT_SOURCE_DIR_%s=%s" %
                              (dep["name"].upper(), (root / dep["name"]).as_posix()), defines)
            self.assertFalse(any("SOURCE_DIR_ZLIB=" in flag for flag in defines))
            self.assertEqual(old.read_text(), "left by an older build")
            self.assertEqual(deps.check(folder, strict=True), ["zlib is no longer used"])

            required = root / pins[0]["name"]
            required.rmdir()
            self.assertFalse(tc.packaged_deps())
            with patch.object(tc, "release_install", return_value=True):
                self.assertTrue(doctor.check_downloads()["repair"])
                self.assertNotIn("git", [d[1] for d in tc.linux_game_deps()])
            required.mkdir()
            pins[0]["tag"] = "outdated"
            manifest.write_text(json.dumps({"platform": deps.this_platform(), "deps": pins}))
            self.assertFalse(tc.packaged_deps())

    def test_linux_packages(self):
        with patch.object(tc, "packaged_deps", return_value=True):
            self.assertNotIn("git", [d[1] for d in tc.linux_game_deps()])
        with patch.object(tc, "packaged_deps", return_value=False), patch.object(tc, "release_install", return_value=False):
            self.assertIn("git", [d[1] for d in tc.linux_game_deps()])

    def test_repeat_setup(self):
        with tempfile.TemporaryDirectory() as folder:
            marker = Path(folder) / "vcs-ready"
            marker.write_text("gothamor/gta-vcs-recomp\n")
            iso = str(Path(folder) / "disc.iso")
            status = {"current": True, "info": {"iso": iso}}
            with patch.object(build, "READY", str(marker)), patch.object(tc, "check_cpu"), \
                    patch.object(doctor, "check_disc", return_value={"ok": True}), \
                    patch.object(doctor, "check_build", return_value=status), \
                    patch.object(tc, "DEPS_DIR", folder), patch.object(tc, "build_tools") as tools:
                self.assertTrue(build.already_prepared(iso))
                status["current"] = False
                with self.assertRaisesRegex(SystemExit, "Release library check failed: no manifest"):
                    build.already_prepared(iso)
                self.assertFalse(marker.exists())
                tools.assert_not_called()


class Transfers(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.local = self.base / "standalone"
        self.other = self.base / "Recomp Library" / "gta-vcs-recomp" / "recompdata"
        (self.other / "build").mkdir(parents=True)
        (self.other / "build/vcs-ready").write_text("gothamor/gta-vcs-recomp\n")
        env = patch.dict(os.environ, VCS_DATA_DIR=str(self.local))
        env.start()
        self.addCleanup(env.stop)
        for mock in (patch.object(backup, "game_running", return_value=False),
                     patch.object(saves.subprocess, "check_output", return_value="")):
            mock.start()
            self.addCleanup(mock.stop)
        self.seed(self.local)
        self.seed(self.other, b"B")

    @staticmethod
    def seed(root, byte=b"A"):
        folder = root / "mc0" / saves.GAME
        folder.mkdir(parents=True)
        (root / "mc1").mkdir()
        (root / "mc1/.ps2x-order").write_bytes(b"")
        names = ["icon.sys", "vcsicon.ico", saves.GAME, "1 Kill Phil%3A Part 2"]
        for name in names[:3]:
            (folder / name).write_bytes(byte)
        (folder / ".ps2x-order").write_bytes(("\n".join(names) + "\n").encode())
        (folder / names[3]).write_bytes(b"SIMP" + byte * 98300)

    def copy(self, action, path):
        preview = saves.transfer(action, path)
        saves.transfer(action, Path(preview["path"]), preview["token"])
        return preview

    def test_round_trip_and_conflict(self):
        before = saves.snapshot(self.other).digest()
        source = saves.snapshot(self.local).digest()
        self.copy("send", self.other.parent)
        self.assertEqual(saves.snapshot(self.other).digest(), source)
        self.assertEqual(saves.snapshot(self.local).digest(), source)
        self.assertEqual(saves.discover(self.local), str(self.other))
        safety = next((self.local / "backups").glob("before-recomp-*.zip"))
        self.assertEqual(saves.read_zip(safety).digest(), before)
        (self.other / "mc1/new").write_bytes(b"1")
        (self.local / "mc1/new").write_bytes(b"2")
        self.assertTrue(self.copy("receive", self.other)["conflict"])
        self.assertEqual((self.local / "mc1/new").read_bytes(), b"1")
        with self.assertRaisesRegex(ValueError, "identical"):
            saves.transfer("receive", self.other)

    def test_launch_creates_empty_second_card(self):
        (self.local / "mc1/.ps2x-order").unlink()
        (self.local / "mc1").rmdir()
        preview = self.copy("send", self.other)
        self.assertIn("Kill Phil: Part 2", preview["incoming"])
        (self.other / "mc1").mkdir()
        self.assertNotEqual(saves.snapshot(self.local).digest(), saves.snapshot(self.other).digest())
        with self.assertRaisesRegex(ValueError, "identical"):
            saves.transfer("receive", self.other)
        (self.local / "mc0/new").write_bytes(b"new progress")
        self.assertFalse(saves.transfer("send", self.other)["conflict"])
        (self.other / "mc1/.ps2x-order").write_bytes(b"")
        self.assertTrue(saves.transfer("send", self.other)["conflict"])

    def test_recover_to_managed(self):
        source = saves.snapshot(self.local).digest()
        old = saves.snapshot(self.other).digest()
        self.copy("send", self.other)
        safety = next((self.local / "backups").glob("before-recomp-*.zip"))
        token = saves.transfer("recover", safety, destination=self.other)["token"]
        saves.transfer("recover", safety, token, self.other)
        self.assertEqual(saves.snapshot(self.other).digest(), old)
        self.assertEqual(saves.snapshot(self.local).digest(), source)

    def test_unusable_card(self):
        before = saves.snapshot(self.other).digest()
        (self.local / "mc0" / saves.GAME / ".ps2x-order").unlink()
        with self.assertRaisesRegex(ValueError, "order"):
            saves.transfer("send", self.other)
        next(self.local.glob("mc0/*/1 *")).write_bytes(b"SIMP")
        with self.assertRaisesRegex(ValueError, "Damaged"):
            saves.transfer("send", self.other)
        self.assertEqual(saves.snapshot(self.other).digest(), before)

    def test_legacy_backup(self):
        original = saves.snapshot(self.local).digest()
        backup.create("older", quiet=True)
        (self.local / "mc1/test").write_bytes(b"test")
        backup.restore("older")
        self.assertEqual(original, saves.snapshot(self.local).digest())
        self.assertTrue(list((self.local / "backups").glob("before-restore-*.zip")))

    def test_interrupted_transfer(self):
        pending = self.other / ".vcs-card-transfer"
        pending.mkdir()
        with self.assertRaisesRegex(ValueError, "Interrupted"):
            saves.transfer("receive", self.other)

    def test_stale_or_empty(self):
        preview = saves.transfer("send", self.other)
        (self.other / "mc1/changed").write_bytes(b"new")
        with self.assertRaisesRegex(ValueError, "changed"):
            saves.transfer("send", self.other, preview["token"])
        self.assertTrue((self.other / "mc1/changed").exists())
        next(self.local.glob("mc0/*/1 *")).unlink()
        with self.assertRaisesRegex(ValueError, "No VCS saves"):
            saves.transfer("send", self.other)
        with self.assertRaisesRegex(ValueError, "Choose"):
            saves.transfer("send", self.base)

    def test_busy(self):
        with patch.object(backup, "game_running", return_value=True), self.assertRaisesRegex(ValueError, "Quit"):
            saves.transfer("send", self.other)
        for name in ('"RecompLauncher.exe","82"', "/Applications/RecompLauncher", "recomplauncher"):
            with patch.object(saves.subprocess, "check_output", return_value=name), self.assertRaisesRegex(ValueError, "sync"):
                saves.transfer("receive", self.other)

    def test_rollback(self):
        before = saves.snapshot(self.other).digest()
        rename = os.replace

        def fail_last(src, dst):
            if Path(dst) == self.other / "mc1" and ".vcs-stage-" in str(src):
                raise OSError("simulated failure")
            rename(src, dst)

        with patch.object(os, "replace", fail_last), self.assertRaisesRegex(OSError, "simulated"):
            self.copy("send", self.other)
        self.assertEqual(saves.snapshot(self.other).digest(), before)
        self.assertFalse((self.other / ".vcs-card-transfer").exists())

    def test_failed_backup_leaves_both_sides_untouched(self):
        before = [saves.snapshot(p).digest() for p in (self.local, self.other)]
        with patch.object(saves.Cards, "save", side_effect=OSError("no space")), self.assertRaises(OSError):
            self.copy("send", self.other)
        self.assertEqual(before, [saves.snapshot(p).digest() for p in (self.local, self.other)])

    def test_zip(self):
        path = self.base / "new backup.zip"
        saves.transfer("export", path)
        original = saves.snapshot(self.local).digest()
        (self.local / "mc1/test").write_bytes(b"test")
        self.copy("import", path)
        self.assertEqual(original, saves.snapshot(self.local).digest())
        with self.assertRaises(FileExistsError):
            saves.transfer("export", path)
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("backup.json", json.dumps({"entries": [dict(path="mc0/../../outside", dir=True, ctime=1, mtime=1)]}))
        with self.assertRaisesRegex(ValueError, "Invalid"):
            saves.transfer("import", path)
        self.assertEqual(original, saves.snapshot(self.local).digest())


if __name__ == "__main__":
    unittest.main()
