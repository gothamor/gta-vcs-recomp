#!/usr/bin/env python3
"""Run one command on a private Linux X display, with optional capture, GDB and TigerVNC.

    python3 tools/headless.py --gpu --shot build/cube.png --duration 4 -- vkcube
    python3 tools/headless.py --gpu --vnc 5905 -- xterm
"""
import argparse
from contextlib import ExitStack, contextmanager
import grp
import math
import os
from pathlib import Path
import pwd
import re
import secrets
import select
import shlex
import shutil
import signal
import socket
import string
import subprocess as sp
import sys
import tempfile
import time


def enable_gpu():
    # A long-lived SSH or agent service may predate membership in render.
    node = "/dev/dri/renderD128"
    if not os.path.exists(node):
        raise RuntimeError(f"no {node} visible. Run --gpu on the host with GPU access")
    if not os.access(node, os.R_OK | os.W_OK):
        group = grp.getgrnam("render")
        if os.getgid() != group.gr_gid and pwd.getpwuid(os.getuid()).pw_name in group.gr_mem:
            os.execlp("sg", "sg", "render", "-c", "exec " + shlex.join([sys.executable, *sys.argv]))
        raise RuntimeError(f"need read/write access to {node} on the host")
    # Xvfb lacks DRI3. Have Mesa copy the completed frame to X and run GL through Vulkan.
    icd = "/usr/share/vulkan/icd.d/intel_icd.json"
    if not Path(icd).is_file():
        raise RuntimeError(f"missing Intel Mesa driver {icd}")
    os.environ.update(VK_DRIVER_FILES=icd, MESA_VK_WSI_DEBUG="sw",
                      MESA_LOADER_DRIVER_OVERRIDE="zink", LIBGL_KOPPER_DRI2="true")


@contextmanager
def process(command, **kwargs):
    child = sp.Popen(command, start_new_session=True, **kwargs)
    try:
        yield child
    finally:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            try:
                child.wait(timeout=5)
            except sp.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                child.wait()


def display(stack, directory, size):
    auth = directory / "Xauthority"
    auth.touch()
    os.environ["XAUTHORITY"] = str(auth)
    os.environ.pop("WAYLAND_DISPLAY", None)
    cookie = secrets.token_hex(16)

    def authorize(number):
        sp.run(["xauth", "-q"], input=f"add :{number} . {cookie}\n", text=True, check=True)

    # Xvfb needs its cookie before startup. -displayfd then selects a free number.
    authorize(0)
    read, write = os.pipe()
    with os.fdopen(read) as ready:
        with os.fdopen(write, "w"):
            server = stack.enter_context(process(
                ["Xvfb", "-displayfd", str(write), "-auth", auth, "-nolisten", "tcp",
                 "-noreset", "-screen", "0", size + "x24"], pass_fds=(write,)))
        if not select.select([ready], [], [], 10)[0]:
            raise RuntimeError("Xvfb startup timed out")
        number = ready.readline().strip()
    if not number.isdigit() or server.poll() is not None:
        raise RuntimeError("Xvfb failed to start")
    if number != "0":
        authorize(number)
    os.environ["DISPLAY"] = ":" + number
    sp.run(["xdpyinfo"], stdout=sp.DEVNULL, check=True)
    print(f"DISPLAY=:{number} XAUTHORITY={auth}", flush=True)


def tiger(name):
    binary = shutil.which(name) or Path.home() / ".local/opt/thinky-graphics/usr/bin" / name
    if not os.access(binary, os.X_OK):
        raise RuntimeError(f"install tigervnc-scraping-server and tigervnc-tools for {name}")
    return binary


def vnc(stack, directory, port):
    with socket.socket() as probe:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        probe.bind(("127.0.0.1", port))
    password = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(8))
    (directory / "password").write_text(password + "\n")
    auth = directory / "passwd"
    auth.write_bytes(sp.check_output([tiger("tigervncpasswd"), "-f"], input=(password + "\n").encode()))
    server = stack.enter_context(process(
        [tiger("X0tigervnc"), "-display", os.environ["DISPLAY"], "-localhost=1",
         "-interface=127.0.0.1", "-UseIPv6=0", f"-rfbport={port}", "-SecurityTypes=VncAuth",
         f"-PasswordFile={auth}", "-AcceptSetDesktopSize=0"]))
    for _ in range(50):
        if server.poll() is not None:
            raise RuntimeError("TigerVNC failed to start")
        listeners = sp.check_output(["ss", "-Hlnt", f"sport = :{port}"], text=True).splitlines()
        if listeners and [line.split()[3] for line in listeners] == [f"127.0.0.1:{port}"]:
            print(f"VNC on 127.0.0.1:{port}. Read the password over SSH with cat {directory}/password",
                  flush=True)
            return server
        time.sleep(.1)
    raise RuntimeError("TigerVNC did not bind loopback")


def run(args):
    os.umask(0o077)
    if args.gpu:
        enable_gpu()
    outputs = [p for p in (args.shot, args.record, args.gdb) if p]
    if len({p.resolve() for p in outputs}) != len(outputs):
        raise RuntimeError("give each output a separate path")
    for output in outputs:
        output.parent.mkdir(parents=True, exist_ok=True)
        if os.path.lexists(output):
            raise FileExistsError(f"output already exists: {output}")
    with tempfile.TemporaryDirectory(prefix="headless-") as tmp, ExitStack() as stack:
        display(stack, Path(tmp), args.size)
        remote = vnc(stack, Path(tmp), args.vnc) if args.vnc else None
        command = args.command
        streams = {}
        if args.gdb:
            log = stack.enter_context(args.gdb.open("x"))
            streams = dict(stdout=log, stderr=sp.STDOUT)
            command = ["gdb", "-nx", "-batch", "--return-child-result", "-ex", "set debuginfod enabled off",
                       "-ex", "set disable-randomization off", "-ex", "run",
                       "-ex", "thread apply all bt full", "--args", *command]
        if args.record:
            recorder = stack.enter_context(process(
                ["ffmpeg", "-nostdin", "-loglevel", "error", "-n", "-f", "x11grab",
                 "-framerate", "20", "-video_size", args.size, "-i", os.environ["DISPLAY"],
                 "-c:v", "libx264", "-preset", "ultrafast", "-threads", "2", "-pix_fmt", "yuv420p",
                 str(args.record.absolute())]))
        app = stack.enter_context(process(command, **streams))
        start = time.monotonic()
        shot = args.shot
        while app.poll() is None:
            elapsed = time.monotonic() - start
            if remote and remote.poll() is not None:
                raise RuntimeError("TigerVNC exited unexpectedly")
            if args.record and recorder.poll() is not None:
                raise RuntimeError("FFmpeg exited unexpectedly")
            if shot and elapsed >= args.delay:
                sp.run(["magick", "import", "-window", "root", "png:" + str(shot)], check=True, timeout=10)
                shot = None
            if args.duration and elapsed >= args.duration:
                break
            time.sleep(.05)
        status = app.poll()
        if args.record:
            recorder.send_signal(signal.SIGINT)
            if recorder.wait(timeout=10) not in (0, 255):
                raise RuntimeError("FFmpeg failed to finish recording")
            stream = sp.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                                      "-show_entries", "stream=width,height,nb_frames",
                                      args.record.absolute()], text=True)
            if not stream.strip():
                raise RuntimeError("recording contains no video")
            print(stream.strip())
        if shot and not status:
            raise RuntimeError("application ended before screenshot")
        return status if status is not None else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--size", default="1280x720", help="Xvfb WIDTHxHEIGHT (default 1280x720)")
    parser.add_argument("--gpu", action="store_true", help="use ThinkyBox's Intel GPU for Vulkan and OpenGL")
    parser.add_argument("--vnc", type=int, metavar="PORT", help="share display on IPv4 loopback only")
    parser.add_argument("--shot", type=Path, help="save a PNG of the display")
    parser.add_argument("--delay", type=float, default=2, help="screenshot delay in seconds (default 2)")
    parser.add_argument("--record", type=Path, help="save an H.264 MP4 of the display")
    parser.add_argument("--duration", type=float, help="stop a demo after this many seconds")
    parser.add_argument("--gdb", type=Path, help="run under batch GDB and log all threads on a crash")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command[:1] == ["--"]:
        args.command.pop(0)
    if not args.command:
        parser.error("supply a command after --")
    if not re.fullmatch(r"[1-9]\d{1,3}x[1-9]\d{1,3}", args.size):
        parser.error("invalid --size")
    if args.vnc is not None and not 1024 <= args.vnc <= 65535:
        parser.error("choose a VNC port from 1024 to 65535")
    if args.duration is not None and (not math.isfinite(args.duration) or args.duration <= 0):
        parser.error("duration must be positive")
    if not math.isfinite(args.delay) or args.delay < 0:
        parser.error("invalid screenshot delay")
    if args.shot and args.duration and args.delay >= args.duration:
        parser.error("screenshot delay must be shorter than duration")
    if args.record and any(int(n) % 2 for n in args.size.split("x")):
        parser.error("recording needs even dimensions")
    try:
        return run(args)
    except KeyboardInterrupt:
        return 130
    except (OSError, RuntimeError, sp.SubprocessError) as exc:
        sys.exit(f"headless: {exc}")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    signal.signal(signal.SIGHUP, lambda *_: sys.exit(129))
    sys.exit(main())
