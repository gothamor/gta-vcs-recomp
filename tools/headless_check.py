#!/usr/bin/env python3
"""Verify ThinkyBox rendering, capture and debugging without launching the game or opening a port."""
from datetime import datetime
from pathlib import Path
import subprocess as sp
import sys


TOOLS = Path(__file__).resolve().parent


def run(*args, check=True):
    result = sp.run([sys.executable, TOOLS / "headless.py", "--size", "800x600", *args],
                    stdout=sp.PIPE, stderr=sp.STDOUT, text=True, timeout=30)
    print(result.stdout, end="", flush=True)
    if check:
        result.check_returncode()
    return result


def main():
    out = TOOLS.parent / "build/headless" / datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    out.mkdir(parents=True, mode=0o700)
    print(out, flush=True)
    gl = run("--gpu", "--", "glxinfo", "-B")
    if "Accelerated: yes" not in gl.stdout or "Intel" not in gl.stdout:
        sys.exit("no Intel OpenGL acceleration")
    run("--gpu", "--duration", "3", "--shot", out / "gears.png", "--", "glxgears", "-geometry", "640x480")
    video = out / "cube.mp4"
    vk = run("--gpu", "--duration", "4", "--shot", out / "cube.png", "--record", video, "--", "vkcube")
    if not any("Selected GPU" in line and "Intel" in line for line in vk.stdout.splitlines()):
        sys.exit("vkcube did not select Intel")
    for name in ("gears.png", "cube.png"):
        width, height, colors = sp.check_output(
            ["magick", "identify", "-format", "%w %h %k", out / name], text=True).split()
        if (width, height) != ("800", "600") or int(colors) < 32:
            sys.exit(f"unexpected image in {name}: {width}x{height}, {colors} colors")
    # Decode samples from the middle of the clip so the initial window opening cannot pass alone.
    frames = sp.check_output(["ffmpeg", "-v", "error", "-xerror", "-ss", "1", "-i", video,
                              "-vf", "fps=2,scale=64:48,format=gray", "-f", "rawvideo", "-"])
    size = 64 * 48
    samples = [frames[i:i + size] for i in range(0, len(frames), size)]
    if len(samples) < 3 or not any(sum(abs(a - b) for a, b in zip(samples[0], frame)) > size
                                   for frame in samples[1:]):
        sys.exit("recorded video is too short or static")
    log = out / "abort.log"
    crash = run("--gdb", log, "--", sys.executable, "-c", "import os; os.abort()", check=False)
    trace = log.read_text()
    if not crash.returncode or "SIGABRT" not in trace or "#0" not in trace:
        sys.exit("expected a failing exit and a GDB backtrace")
    print("PASS: Intel OpenGL and Vulkan, two PNGs, moving H.264 video and GDB crash trace")


if __name__ == "__main__":
    main()
