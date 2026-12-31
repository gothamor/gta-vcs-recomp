#!/usr/bin/env python3
"""Review and copy VCS cards between standalone and RecompLauncher, or import/export a VCS backup.

    python tools/save_transfer.py find [FOLDER]
    python tools/save_transfer.py send|receive RECOMPDATA [--confirm TOKEN]
    python tools/save_transfer.py recover BACKUP.zip --destination RECOMPDATA [--confirm TOKEN]
    python tools/save_transfer.py import BACKUP.zip [--confirm TOKEN]
    python tools/save_transfer.py export NEW.zip

Without --confirm a copy only previews the two cards. The token identifies both snapshots and
the direction. Only an explicit standalone action touches another installation.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import backup
import toolchain as tc

GAME = "BASLUS-21590GTA40001"
LIMIT = 64 << 20
STATE = "save-transfers.json"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def plain(path):
    """Never follow a link or a Windows junction inside a card."""
    st = path.lstat()
    require(not (getattr(st, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT)
            and (stat.S_ISREG(st.st_mode) or stat.S_ISDIR(st.st_mode)), "Unexpected link or device: " + str(path))
    return st


class Cards:
    def __init__(self):
        self.entries = {}
        self.size = 0

    def add(self, name, data, created, modified):
        parts = name.split("/")
        require(parts[0] in backup.CARDS and (len(parts) > 1 or data is None)
                and all(p and p not in (".", "..") and not re.search(r'[\\:\x00-\x1f]', p)
                        and not p.endswith((" ", ".")) and not re.fullmatch(
                            r"(?i:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\..*)?", p) for p in parts),
                "Invalid memory card path in backup.")
        require(name not in self.entries and len(self.entries) < 4096, "Duplicate or excessive card entries.")
        self.size += len(data or b"")
        require(self.size <= LIMIT, "Memory cards exceed 64 MB.")
        self.entries[name] = (data, float(created), float(modified))

    def digest(self, *, for_comparison=False):
        # Filesystem times can change on restore. Directory order is part of the card itself.
        h = hashlib.sha256()
        for name, (data, _, _) in sorted(self.entries.items()):
            # The game creates unused card roots on launch. Ignore only empty roots when
            # comparing progress. Confirmation, backup and copy verification stay exact.
            if for_comparison and name in backup.CARDS and not any(n.startswith(name + "/") for n in self.entries):
                continue
            h.update(name.encode() + b"\0")
            h.update(b"D" if data is None else b"F" + hashlib.sha256(data).digest())
        return h.hexdigest()

    def slots(self, validate=False):
        found = []
        for name, (data, _, modified) in self.entries.items():
            parent, _, leaf = name.rpartition("/")
            if parent not in ("mc0/" + GAME, "mc1/" + GAME) or not re.match(r"^[1-8] ", leaf):
                continue
            if validate:
                require(data and len(data) == 98304 and data.startswith(b"SIMP"), "Damaged save: " + leaf)
                order = self.entries.get(parent + "/.ps2x-order", (None,))[0]
                require(order and leaf.encode() in order.splitlines()[3:13]
                        and all(self.entries.get(parent + "/" + f, (None,))[0]
                                for f in ("icon.sys", "vcsicon.ico", GAME)),
                        "The memory card order is missing or invalid. Load the original card in the game first.")
            found.append((parent[:3], leaf, modified))
        return sorted(found)

    def summary(self):
        slots = self.slots()
        if not slots:
            return "No saves"
        last = datetime.datetime.fromtimestamp(max(t for _, _, t in slots)).strftime("%Y-%m-%d %H:%M")
        names = ", ".join(("Card 2: " if card == "mc1" else "") + name for card, name, _ in slots)
        if len(names) > 70:
            names = "%d saves, latest %s" % (len(slots), max(slots, key=lambda slot: slot[2])[1][:40])
        # The card encodes characters like the colon in "Kill Phil: Part 2" for the host.
        names = "".join(c if c.isprintable() else " " for c in unquote(names))
        return "%s (%s)" % (names, last)

    def save(self, path):
        # New files only. Even two transfers within one second must keep distinct backups.
        manifest = {"created": int(time.time()), "entries": [
            dict(path=n, dir=d is None, ctime=c, mtime=m) for n, (d, c, m) in self.entries.items()]}
        with zipfile.ZipFile(path, "x", zipfile.ZIP_DEFLATED) as z:
            z.writestr(backup.MANIFEST, json.dumps(manifest))
            for n, (d, _, _) in self.entries.items():
                z.writestr(n + "/" if d is None else n, d or b"")
        require(read_zip(path).digest() == self.digest(), "Failed to verify backup. No cards changed.")

    def stage(self, folder):
        for name, (data, _, _) in sorted(self.entries.items(), key=lambda item: item[1][1]):
            path = folder / name
            if data is None:
                path.mkdir(parents=True, exist_ok=True)
            else:
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("xb") as f:
                    f.write(data)
                    f.flush()
                    os.fsync(f.fileno())
        for name in sorted(self.entries, key=lambda n: -n.count("/")):
            data, created, modified = self.entries[name]
            backup.set_times(str(folder / name), created, modified, data is None)
        require(snapshot(folder).digest() == self.digest(), "Copy verification failed. No cards changed.")


def snapshot(root):
    cards = Cards()

    def visit(path):
        st = plain(path)
        folder = stat.S_ISDIR(st.st_mode)
        if not folder:
            require(st.st_size + cards.size <= LIMIT, "Unexpectedly large file on card.")
        cards.add(path.relative_to(root).as_posix(), None if folder else path.read_bytes(),
                  backup.creation_time(path), st.st_mtime)
        if folder:
            for child in path.iterdir():
                visit(child)

    for card in backup.CARDS:
        if os.path.lexists(root / card):
            visit(root / card)
    return cards


def read_zip(path):
    cards = Cards()
    with zipfile.ZipFile(path) as z:
        require(len(z.infolist()) <= 4097 and z.getinfo(backup.MANIFEST).file_size <= 2 << 20,
                "Invalid VCS backup size.")
        require(len(set(z.namelist())) == len(z.infolist()), "Duplicate files in backup.")
        for e in json.loads(z.read(backup.MANIFEST))["entries"]:
            name = e["path"]
            if not e["dir"]:
                require(z.getinfo(name).file_size + cards.size <= LIMIT, "Oversized card in backup.")
            cards.add(name, None if e["dir"] else z.read(name), e["ctime"], e["mtime"])
    require(cards.entries, "The backup has no memory cards.")
    return cards


def check_idle(managed):
    require(not backup.game_running(), "Quit the game before copying saves.")
    if managed:
        command = ["tasklist", "/FO", "CSV", "/NH"] if tc.IS_WINDOWS else ["ps", "-A", "-o", "comm="]
        names = subprocess.check_output(command, text=True, errors="replace")
        require(not re.search(r"(?im)(?:^|[/\\\"])recomp[ -]?launcher(?:\.exe|\.appimage)?(?:$|[\" -])", names),
                "Wait for cloud sync to finish and quit RecompLauncher, including its tray icon.")


def replace(target, incoming, previous, label, check):
    """Stage on the destination volume. Retain both originals until both replacements verify."""
    target.mkdir(parents=True, exist_ok=True)
    pending = target / ".vcs-card-transfer"
    require(not os.path.lexists(pending), "Interrupted transfer. Check the original cards and backups in " + str(pending))
    if previous.entries:
        backups = Path(backup.backups_dir())
        backups.mkdir(parents=True, exist_ok=True)
        plain(backups)
        stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        previous.save(backups / ("before-" + label + "-" + stamp + ".zip"))
    with tempfile.TemporaryDirectory(dir=target, prefix=".vcs-stage-") as scratch:
        incoming.stage(Path(scratch))
        check()
        pending.mkdir()
        replaced = []
        try:
            require(snapshot(target).digest() == previous.digest(), "Destination changed. Review the cards again.")
            for card in backup.CARDS:
                if (target / card).exists():
                    os.replace(target / card, pending / card)
                replaced.append(card)
                if (Path(scratch) / card).exists():
                    os.replace(Path(scratch) / card, target / card)
            require(snapshot(target).digest() == incoming.digest(), "Card verification failed.")
        except BaseException:
            for card in reversed(replaced):
                if (target / card).exists():
                    os.replace(target / card, Path(scratch) / card)
                if (pending / card).exists():
                    os.replace(pending / card, target / card)
            pending.rmdir()
            raise
        shutil.rmtree(pending)


def state(local):
    try:
        doc = json.loads((local / STATE).read_text(encoding="utf-8"))
        return doc if isinstance(doc, dict) and isinstance(doc.get("copies", {}), dict) else {}
    except (OSError, ValueError):
        return {}


def managed_folder(path, local):
    """Accept only this game's managed data folder or the installation containing it."""
    for folder in (path, path / "recompdata", path / "gta-vcs-recomp" / "recompdata"):
        marker = folder / "build" / "vcs-ready"
        if marker.is_file() and marker.stat().st_size < 128 and marker.read_text(encoding="utf-8").strip() == "gothamor/gta-vcs-recomp":
            folder = folder.resolve()
            require(local != folder and local not in folder.parents and folder not in local.parents,
                    "The two installations must use separate folders.")
            return folder
    raise ValueError("Choose the GTA VCS installation or its recompdata folder after completing Easy Setup.")


def discover(local):
    saved = state(local).get("folder")
    if isinstance(saved, str) and saved:
        try:
            return str(managed_folder(Path(saved), local))
        except (OSError, ValueError):
            return ""
    for root in (Path.home() / "Games", Path.home(), Path.home() / "Documents"):
        try:
            return str(managed_folder(root / "Recomp Library", local))
        except (OSError, ValueError):
            pass
    return ""


def transfer(action, path, token=None, destination=None):
    local = Path(backup.data_dir()).resolve()
    managed = action in ("send", "receive", "recover")
    require((action == "recover") == bool(destination), "Select the RecompLauncher folder for recovery.")
    other = managed_folder(destination or path, local) if managed else None
    dest = other if action in ("send", "recover") else local
    source = other if action == "receive" else local
    if action in ("send", "receive"):
        path = other

    def read():
        return read_zip(path) if action in ("import", "recover") else snapshot(source)

    check_idle(managed)
    for root in (dest, source):
        require(not os.path.lexists(root / ".vcs-card-transfer"),
                "Interrupted transfer. Check the previous cards in " + str(root / ".vcs-card-transfer"))
    incoming = read()
    require(incoming.slots(validate=True), "No VCS saves found. Nothing has been copied.")
    if action == "export":
        require(path.suffix.lower() == ".zip", "Choose a new .zip file.")
        require(not any((local / c) in path.resolve().parents for c in backup.CARDS), "Export outside the cards.")
        incoming.save(path)
        return {"message": "Verified backup saved to " + str(path)}
    previous = snapshot(dest)
    before, after = previous.digest(), incoming.digest()
    old_progress = previous.digest(for_comparison=True)
    new_progress = incoming.digest(for_comparison=True)
    require(old_progress != new_progress, "The saves are already identical.")
    expected = hashlib.sha256(json.dumps([action, str(local), str(dest), str(path.resolve()), before, after]).encode()).hexdigest()
    history = state(local)
    if token is None:
        common = history.get("copies", {}).get(str(other)) if action in ("send", "receive") else None
        return {"action": action, "path": str(path), "token": expected, "incoming": incoming.summary(),
                "previous": previous.summary(), "conflict": bool(common and common not in (old_progress, new_progress))}
    require(token == expected, "Saves changed after the preview. Review the cards again.")

    def recheck():
        check_idle(managed)
        require(read().digest() == after, "Source changed. Review the cards again.")

    replace(dest, incoming, previous, "recomp" if dest == other else "local", recheck)
    if action in ("send", "receive"):
        history["folder"] = str(other)
        history.setdefault("copies", {})[str(other)] = new_progress
        try:
            with tempfile.NamedTemporaryFile("w", dir=local, delete=False, encoding="utf-8") as f:
                json.dump(history, f)
            os.replace(f.name, local / STATE)
        except OSError:
            return {"message": "Saves copied and verified. Could not record the transfer for future comparisons."}
    return {"message": "Saves copied and verified. The original is unchanged."}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("send", "receive", "recover", "import", "export", "find"))
    parser.add_argument("path", type=Path, nargs="?")
    parser.add_argument("--confirm")
    parser.add_argument("--destination", type=Path)
    a = parser.parse_args()
    if not a.path and a.action != "find":
        parser.error("Choose a folder or backup file")
    try:
        require(not tc.MANAGED, "Open the standalone VCS launcher to transfer saves.")
        if a.action == "find":
            local = Path(backup.data_dir()).resolve()
            result = {"folder": str(managed_folder(a.path, local)) if a.path else discover(local)}
        else:
            result = transfer(a.action, a.path, a.confirm, a.destination)
        print(json.dumps(result, ensure_ascii=False))
        tc.event(result="ok", **result)
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RuntimeError, subprocess.SubprocessError,
            zipfile.BadZipFile) as e:
        tc.fail(str(e), "save_transfer")


if __name__ == "__main__":
    main()
