#!/usr/bin/env python3
"""The arithmetic ps_fast rests on (src/render/shaders/gs_draw.hlsl, docs/PERFORMANCE.md 33), tried on the CPU.

    python tools/shader_exact.py [--pairs 100000000]

ps_fast works its pixels out with multiplications where ps_main divides, and claims the same numbers, bit for bit. Each
claim is tried here against the division itself, on every input it can meet (the quotients of two coordinates: on random
pairs): a small C program, compiled with the build's own clang. Shader floats are IEEE singles like the CPU's. Exit code 1
when any input differs. tools/render_check.py is the check of the whole renderer; this one shows why it can pass.
"""
import argparse
import os
import platform
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import toolchain as tc  # noqa: E402

SOURCE = r"""
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#pragma STDC FP_CONTRACT OFF
static const float K = 1.0f / 255.0f;
static int failed;
static void report(const char *what, long n, long bad)
{
    printf("%-58s %11ld inputs, %ld differ\n", what, n, bad);
    failed |= bad != 0;
}
static uint32_t state = 2463534242u;
static uint32_t rnd(void) { state ^= state << 13; state ^= state >> 17; state ^= state << 5; return state; }
static float some(int low, int high) // a random float between 2^low and 2^high
{
    const uint32_t m = rnd() & 0x7fffff, e = 127 + low + (rnd() >> 8) % (high - low + 1), v = (e << 23) | m;
    float f;
    memcpy(&f, &v, 4);
    return f;
}
int main(int argc, char **argv)
{
    const long pairs = argc > 1 ? atol(argv[1]) : 100000000;
    long n = 0, bad = 0;
    for (int v = 0; v <= 255; ++v) // a colour, times FIX or alpha / 128, times 1 + that (blendCPremul)
        for (int a = 0; a <= 255; ++a)
        {
            const float x[3] = {(float)v, (float)v * ((float)a / 128.0f), (float)v * (1.0f + (float)a / 128.0f)};
            for (int i = 0; i < 3; ++i, ++n)
            {
                const float q = x[i] * K, quick = fmaf(fmaf(-q, 255.0f, x[i]), K, q);
                volatile float exact = x[i] / 255.0f;
                bad += memcmp((const void *)&exact, &quick, 4) != 0;
            }
        }
    report("colour / 255 by a reciprocal and one correction", n, bad);
    n = bad = 0;
    for (int v = 0; v <= 255; ++v) // texture * vertex / 128 = texture * (vertex * 2^-7)
        for (int a = 0; a <= 255; ++a, ++n)
        {
            volatile float exact = (float)v * (float)a / 128.0f;
            bad += exact != (float)v * ((float)a * (1.0f / 128.0f));
        }
    report("texture * vertex / 128", n, bad);
    n = bad = 0;
    for (int v = -70000; v <= 70000; ++v, ++n) // the fog: (colour * f + fog colour * (255 - f)) / 255
        bad += floorf(((float)v + 0.5f) * K) != (float)floor((double)v / 255.0);
    report("floor(n / 255) by a multiplication", n, bad);
    n = bad = 0;
    for (int size = 1; size <= 2048; ++size) // REPEAT, any texture size
    {
        const float inverse = 1.0f / (float)size;
        for (int c = -20000; c <= 20000; c += size < 64 ? 1 : 7, ++n)
            bad += (float)(((c % size) + size) % size) != (float)c - (float)size * floorf(((float)c + 0.5f) * inverse);
    }
    report("c mod size by a multiplication", n, bad);
    n = bad = 0;
    for (; n < pairs; ++n) // S / Q
    {
        const float a = some(-10, 10), b = some(-14, 2), r = 1.0f / b, q = a * r;
        bad += a / b != fmaf(fmaf(-q, b, a), r, q);
    }
    report("a / b by a reciprocal and one correction (random pairs)", n, bad);
    return failed;
}
"""


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--pairs", type=int, default=100000000, help="random pairs for the quotient")
    a = ap.parse_args()
    env = tc.build_env()
    out = os.path.join(tc.BUILD, "shader_exact")
    os.makedirs(out, exist_ok=True)
    source, program = os.path.join(out, "shader_exact.c"), tc.exe(os.path.join(out, "shader_exact"))
    with open(source, "w", encoding="utf-8") as f:
        f.write(SOURCE)
    flags = ["-O2", "-ffp-contract=off", source, "-o", program] + ([] if os.name == "nt" else ["-lm"])
    if platform.machine().lower() in ("x86_64", "amd64"):
        flags.insert(0, "-mfma")  # fmaf as one instruction, not a slow library call
    subprocess.run(tc.resolve(["clang"] + flags, env), env=env, check=True)
    return subprocess.run([program, str(a.pairs)]).returncode


if __name__ == "__main__":
    sys.exit(main())
