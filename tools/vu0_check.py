#!/usr/bin/env python3
"""The quick paths of the game's native VU0 programs against the exact ones: the same results, bit for bit?

    python tools/vu0_check.py [--runs 4000000] [--intel]

src/game/vcs_vu0_native.cpp does the maths of three programs (box and sphere against the view, matrix products) with plain
host operations when every input is of ordinary size; the VU's rules for denormals and overflow can't matter then. This
compiles the file twice, with and without those paths, and runs both on random inputs - a game's numbers, edge cases, any
bits, and mixtures - in the rounding mode the runtime uses. Registers and VU memory must match. Also prints the time per
call. PS2X_VU0_VERIFY=1 compares the programs with the VU0 interpreter while the game runs.

Needs a built tree. macOS and Linux. --intel, on a Mac: compiled for x86-64 and run through Rosetta.
"""
import argparse
import concurrent.futures
import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import toolchain as tc  # noqa: E402


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runs", type=int, default=4000000, help="runs per program (4000000: ~1 minute)")
    ap.add_argument("--intel", action="store_true", help="on a Mac: the x86-64 code")
    a = ap.parse_args()
    if tc.IS_WINDOWS:
        sys.exit("vu0_check.py runs on macOS and Linux")
    env = tc.build_env()
    source = os.path.join(tc.ROOT, "src", "game", "vcs_vu0_native.cpp")
    out = os.path.join(tc.BUILD, "vu0_check", "intel" if a.intel else "native")
    os.makedirs(out, exist_ok=True)
    compiler, *flags = tc.compile_flags(env, "src/game/vcs_vu0_native.cpp", intel=a.intel)

    def names(kind):
        return ["-Dps2RegisterVu0Native=register" + kind, "-Dps2RegisterVu0NativeRange=register" + kind + "Range"]
    jobs = [("exact.o", names("Exact") + ["-DVCS_VU0_EXACT=1", "-c", source]), ("quick.o", names("Quick") + ["-c", source]),
            ("main.o", ["-c", os.path.join(tc.ROOT, "tools", "vu0_check", "main.cpp")])]

    def run(args):
        r = subprocess.run([compiler] + flags + args, cwd=tc.BUILD_DIR, env=env, capture_output=True, text=True)
        if r.returncode:
            sys.exit("error: " + r.stderr[:4000])
    with concurrent.futures.ThreadPoolExecutor(3) as pool:
        list(pool.map(lambda j: run(j[1] + ["-o", os.path.join(out, j[0])]), jobs))
    program = os.path.join(out, "check")
    loose = ["-Wl,-undefined,dynamic_lookup", "-Wl,-w"] if tc.IS_MACOS else ["-Wl,--unresolved-symbols=ignore-all", "-pthread"]
    run(loose + [os.path.join(out, j[0]) for j in jobs] + ["-o", program])
    return subprocess.run([program, str(a.runs)], env=dict(os.environ, ROSETTA_ADVERTISE_AVX="1")).returncode


if __name__ == "__main__":
    sys.exit(main())
