#!/usr/bin/env python3
"""Does tools/ee_opt.py change what the game's code does? Every function it rewrote, before and after, on the same inputs.

    python tools/ee_opt_check.py [--seeds 300] [--only NAME] [--intel]        # the committed config, translated afresh
    python tools/ee_opt_check.py --plain DIR --lean DIR                       # two folders of generated code

Both versions of a function run against a stand-in for the runtime (tools/ee_opt_check/): memory, registers and what a call
returns are made up from a seed, and every access (address, size, value, program counter), call, checkpoint and trap - with
the whole register file wherever something could look at it - has to be the same in both, in the same order. Every other run
starts at one of the places the function can be resumed, and a lean function's address tests fail at random, so its checked
copy is tried as much as its fast one. The tables of call targets are checked too. Exit code 1 when anything differs.

One function (FUN_0043cb10) differs on arm64, on purpose: std::max of a number and a bit pattern IEEE calls a signalling
NaN - the plain code gets the compiler's FMAXNM, the lean code what C++ says and x86 does (ps2_fmax in ps2_guest_code.h).

Needs a built tree and the disc's executable (python tools/build.py --recompile). ~5 minutes and 8 GB of memory. macOS and
Linux. --intel, on a Mac: compiled for x86-64, as Windows and Linux builds are, and run through Rosetta.
"""
import argparse
import concurrent.futures
import glob
import os
import re
import struct
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ee_opt  # noqa: E402
import recompile  # noqa: E402
import toolchain as tc  # noqa: E402

HARNESS = os.path.join(tc.ROOT, "tools", "ee_opt_check")
IMAGE_BASE = 0x100000
BATCH = 80  # functions per compiled file
KNOWN = {"FUN_0043cb10"}  # on arm64, see above

R_FUNCTION = re.compile(r"// Address: 0x([0-9a-f]+) - 0x([0-9a-f]+)\nPS2_GUEST_CC void (\w+)\(")
R_ENTRY = re.compile(r"^        case 0x([0-9a-f]+)u: goto ", re.M)
R_RUNS_ON = re.compile(r"^( +)(?:(?:FUN|fn|thunk)_\w+_0x([0-9a-f]+)|\w+_0x([0-9a-f]+))\(rdram, ctx, runtime\);", re.M)


def read(path):
    with open(path, encoding="utf-8", errors="surrogateescape", newline="") as f:
        return f.read()


def write_if_changed(path, text):
    if not os.path.exists(path) or read(path) != text:
        with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            f.write(text)


def memory_image(elf, out):
    """The executable's segments as they lie in memory from IMAGE_BASE on."""
    with open(elf, "rb") as f:
        data = f.read()
    offset, count = struct.unpack_from("<I", data, 28)[0], struct.unpack_from("<H", data, 44)[0]
    image = bytearray()
    for i in range(count):
        kind, at, address, _, size, _, _, _ = struct.unpack_from("<8I", data, offset + i * 32)
        if kind != 1 or address < IMAGE_BASE or not size:
            continue
        end = address - IMAGE_BASE + size
        image.extend(bytes(max(0, end - len(image))))
        image[address - IMAGE_BASE:end] = data[at:at + size]
    with open(out, "wb") as f:
        f.write(image)


def functions(plain, lean, only):
    """[(name, start, end, entries, plain file, lean file)] of the functions that differ."""
    found = []
    for path in sorted(glob.glob(os.path.join(glob.escape(lean), "*.cpp"))):
        name = os.path.basename(path)
        old = os.path.join(plain, name)
        if (only and only not in name) or name == "register_functions.cpp" or not os.path.exists(old):
            continue
        text = read(old)
        m = R_FUNCTION.search(text)
        if not m or text == read(path):
            continue
        head = text[m.end():]
        head = head[:head.find("ctx->pc = 0x%xu;" % int(m.group(1), 16))]
        found.append((m.group(3), int(m.group(1), 16), int(m.group(2), 16), [int(x, 16) for x in R_ENTRY.findall(head)], old, path))
    return found


def standalone(path, work, tag):
    """A function that runs on into the next one: an event in its place."""
    text = read(path)
    if not R_RUNS_ON.search(text):
        return path
    out = os.path.join(work, tag + "_" + os.path.basename(path))
    write_if_changed(out, R_RUNS_ON.sub(lambda m: "%sruntime->tail(0x%su, ctx);" % (m.group(1), m.group(2) or m.group(3)), text))
    return out


def build(todo, lean, work, intel):
    """The checker with both versions of every function, compiled in parallel; only what changed since the last run."""
    env = tc.build_env()
    compiler, *flags = tc.compile_flags(env, "Unity/unity_0_cxx.cxx", intel=intel)
    flags = [f for f in flags if not re.fullmatch(r"-O\w", f)] + ["-O1", "-w", "-I" + HARNESS]
    harness = [os.path.join(HARNESS, n) for n in ("prelude.h", "main.cpp")]
    newest = max(os.path.getmtime(p) for p in harness + glob.glob(os.path.join(
        tc.ROOT, "third_party", "PS2Recomp", "ps2xRuntime", "include", "**", "*.h"), recursive=True))

    def run(args):
        r = subprocess.run([compiler] + flags + args, cwd=tc.BUILD_DIR, env=env, capture_output=True, text=True)
        if r.returncode:
            sys.exit("error: " + " ".join(args) + "\n" + r.stderr[:4000])

    units = []
    for k in range(0, len(todo), BATCH):
        batch = todo[k:k + BATCH]
        lines = ['#include "prelude.h"', "namespace plain {"] + ['#include "%s"' % x[4] for x in batch]
        lines += ["}", "namespace lean {"] + ['#include "%s"' % x[5] for x in batch] + ["}"]
        lines += ["static const uint32_t e_%s[] = {%s};" % (x[0], ",".join("0x%xu" % e for e in x[3])) for x in batch if x[3]]
        lines += ["static const Item s_items[] = {"]
        lines += ['    {"%s", 0x%xu, 0x%xu, plain::%s, lean::%s, %s, %du},' % (x[0], x[1], x[2], x[0], x[0], "e_" + x[0] if x[3] else "nullptr", len(x[3]))
                  for x in batch]
        lines += ["};", "static Register s_register(s_items, %d);" % len(batch), ""]
        unit = os.path.join(work, "unit_%d.cpp" % (k // BATCH))
        write_if_changed(unit, "\n".join(lines))
        units.append((unit, [unit] + [p for x in batch for p in x[4:6]]))

    pch = os.path.join(work, "prelude.pch")
    if not os.path.exists(pch) or os.path.getmtime(pch) < newest:
        run(["-x", "c++-header", harness[0], "-o", pch])

    def compile_unit(item):
        unit, needs = item
        out = unit[:-4] + ".o"
        if not os.path.exists(out) or os.path.getmtime(out) < max([os.path.getmtime(pch)] + [os.path.getmtime(p) for p in needs]):
            run(["-include-pch", pch, "-c", unit, "-o", out])
        return out

    with concurrent.futures.ThreadPoolExecutor(os.cpu_count() or 1) as pool, tc.Progress("[ee-opt-check] compiling") as bar:
        objects = []
        for i, out in enumerate(pool.map(compile_unit, units)):
            objects.append(out)
            bar.update(i + 1, len(units))
    leaves = os.path.join(work, "leaves.cpp")
    inlined = re.search(r"s_inlined\[\] = \{(.*?)\};", read(os.path.join(lean, "register_functions.cpp")))
    write_if_changed(leaves, "#include <cstdint>\nextern const uint32_t g_leaves[];\nconst uint32_t g_leaves[] = {%s};\n" % (inlined.group(1) if inlined else "0u"))
    program = os.path.join(work, "check")
    # (the runtime's headers mention functions the checker never calls: left open)
    loose = ["-Wl,-undefined,dynamic_lookup", "-Wl,-w"] if tc.IS_MACOS else ["-Wl,--unresolved-symbols=ignore-all"]
    run(loose + ["-include-pch", pch, harness[1], "-include-pch", pch, leaves] + objects + ["-o", program])
    return program


def call_tables(todo, lean):
    """Every PS2_CALL / PS2_INLINE names the slot its target has in the tables."""
    table = read(os.path.join(lean, "register_functions.cpp"))

    def slots(name):
        m = re.search(name + r"\[\] = \{(.*?)\};", table)
        return {int(x, 16): i for i, x in enumerate(m.group(1).replace("u", "").split(", ")) if int(x, 16)} if m else {}
    targets, inlined = slots("s_callTargets"), slots("s_inlined")
    listed = [int(x, 16) for x in re.findall(r"^    \w+, // 0x([0-9a-f]+)$", table, re.M)]
    calls = wrong = 0
    for x in todo:
        text = read(x[5])
        for slot, target in re.findall(r"PS2_CALL\((\d+), 0x([0-9A-Fa-f]+)u", text):
            calls += 1
            wrong += targets.get(int(target, 16)) != int(slot) or listed[int(slot)] != int(target, 16)
        for slot, target in re.findall(r"PS2_INLINE\((\d+), 0x([0-9A-Fa-f]+)u?\)", text):
            calls += 1
            wrong += inlined.get(int(target, 16)) != int(slot)
    return calls, wrong


def reached(todo, work, parts):
    """(accesses and calls the runs came to, all of them)"""
    seen = set()
    for k in range(parts):
        with open(os.path.join(work, "seen_%d.bin" % k), "rb") as f:
            seen.update(i for i, x in enumerate(f.read()) if x)
    want = set()
    for x in todo:
        text = read(x[4])
        want.update(int(q, 16) >> 2 for q in re.findall(r"ps2AccessPc = 0x([0-9A-Fa-f]+)u", text))
        want.update(int(q, 16) >> 2 for q in re.findall(r"dispatchGuestBranch\(rdram, ctx, \w+, 0x([0-9A-Fa-f]+)u", text))
    return len(want & seen), len(want)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seeds", type=int, default=300, help="runs per function (300)")
    ap.add_argument("--only", help="only functions with this in their name")
    ap.add_argument("--intel", action="store_true", help="on a Mac: the x86-64 code")
    ap.add_argument("--plain", help="folder of the recompiler's output")
    ap.add_argument("--lean", help="folder of what ee_opt.py made of it")
    a = ap.parse_args()
    if tc.IS_WINDOWS:
        sys.exit("ee_opt_check.py runs on macOS and Linux")
    if bool(a.plain) != bool(a.lean):
        ap.error("--plain and --lean: both or neither")
    root = os.path.join(tc.BUILD, "ee_opt_check")
    work = os.path.join(root, ("intel" if a.intel else "native") + ("_" + re.sub(r"\W", "_", a.only) if a.only else ""))
    os.makedirs(work, exist_ok=True)
    if not a.plain:
        if not os.path.isfile(recompile.ELF) or not os.path.isfile(tc.RECOMP_EXE):
            tc.fail("no recompiler or executable yet: python tools/build.py --recompile first")
        a.plain, a.lean = os.path.join(root, "plain"), os.path.join(root, "lean")
        recompile.translate(a.plain)
        if ee_opt.main([a.plain, a.lean]):
            return 1
    plain, lean = os.path.abspath(a.plain), os.path.abspath(a.lean)
    todo = functions(plain, lean, a.only)
    if not todo:
        sys.exit("error: no function differs between the two folders: nothing to check")
    todo = [x[:4] + (standalone(x[4], work, "plain"), standalone(x[5], work, "lean")) for x in todo]
    print("[ee-opt-check] %d functions" % len(todo), flush=True)
    image = os.path.join(root, "image.bin")
    memory_image(recompile.ELF, image)
    program = build(todo, lean, work, a.intel)

    parts, start = os.cpu_count() or 1, time.time()
    env = dict(os.environ, ROSETTA_ADVERTISE_AVX="1")

    def run(k):
        return subprocess.run([program, image, str(k), str(parts), str(a.seeds)] + ([a.only] if a.only else []),
                              cwd=work, env=env, capture_output=True, text=True)
    with concurrent.futures.ThreadPoolExecutor(parts) as pool:
        results = list(pool.map(run, range(parts)))
    totals, differ, broken = [0] * 5, [], False
    for r in results:
        m = re.search(r"part \d+: (\d+) functions, (\d+) runs, (\d+) events, (\d+) differ, (\d+) hangs", r.stdout)
        if not m:
            print("a part stopped with exit code %d\n%s%s" % (r.returncode, r.stdout[-2000:], r.stderr[-2000:]))
            broken = True
            continue
        totals = [x + int(y) for x, y in zip(totals, m.groups())]
        report = r.stdout[:m.start()].rstrip()
        if report:
            print(report)
        differ += re.findall(r"^DIFF (\w+?)(?:_0x\w+)? seed", r.stdout, re.M)
    calls, wrong = call_tables(todo, lean)
    print("[ee-opt-check] %d functions, %d runs, %d events in %d s: %d differ, %d hang" % (*totals[:3], time.time() - start, *totals[3:]))
    print("[ee-opt-check] %d call sites, %d with the wrong slot" % (calls, wrong))
    if not a.only and not broken:
        got, want = reached(todo, work, parts)
        print("[ee-opt-check] %d of %d accesses and calls reached (%.1f%%)" % (got, want, 100.0 * got / max(1, want)))
    expected = set() if a.intel or not tc.IS_MACOS else KNOWN
    new = sorted(set(differ) - expected)
    if set(differ) & expected:
        print("[ee-opt-check] %s: the known difference (see --help)" % ", ".join(sorted(set(differ) & expected)))
    print("[ee-opt-check] " + ("FAILED: " + ", ".join(new[:20]) if new or wrong or totals[4] or broken else "the same"))
    return 1 if new or wrong or totals[4] or broken else 0


if __name__ == "__main__":
    sys.exit(main())
