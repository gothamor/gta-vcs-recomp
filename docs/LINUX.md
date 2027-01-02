# Linux

The native Linux build: the same source, the same `python3 tools/build.py` pipeline, and the same game as on
Windows. It is built with the distro's own clang and libraries (a plain host build: no container or Flatpak), and it
draws with a Vulkan backend of the RHI (`src/rhi/vulkan`). Decisions: DECISIONS.md, 2026-10-30. The Steam Deck is
postponed; nothing here blocks it.

## Building

```
python3 tools/build.py --check-deps                    # what is missing, and the command that installs it
python3 tools/build.py --recompile "<your disc>.iso"   # disc -> generated C++ -> build/vcs
python3 tools/build.py --quick                         # day-to-day rebuilds (no LTO)
python3 tools/run.py 0 play                            # play (window; build/run/play.log)
```

Needed (the `--check-deps` list, Debian / Ubuntu names):

| What | Packages |
|---|---|
| Compiler: clang 19+, lld, llvm (`llvm-profdata`, `llvm-symbolizer`) | `clang-20 lld-20 llvm-20` (Ubuntu 24.04 / Mint 22), `clang-19 lld-19 llvm-19` (Debian 13); releases with only an older clang: 20 from apt.llvm.org |
| Build tools | `pkg-config git`; `cmake ninja-build` optional: without CMake 3.21+ / Ninja 1.10+ (Debian 11's 3.18, say) the build downloads Kitware's / Ninja's own x86-64 or aarch64 builds into `build/build-tools` (`toolchain.build_tools`) |
| Vulkan shaders (HLSL -> SPIR-V) | none since 2026-11-27: the SPIR-V is committed (`src/render/shaders/compiled`, `tools/shaders.py`); `glslang-tools` can go |
| SDL3, built from source: window (X11, Wayland), audio, gamepads | `libx11-dev libxext-dev libxrandr-dev libxcursor-dev libxi-dev libxfixes-dev libxss-dev libwayland-dev wayland-protocols libxkbcommon-dev libdecor-0-dev libpipewire-0.3-dev libpulse-dev libasound2-dev libudev-dev libdbus-1-dev` |
| Optional: Vulkan validation (`PS2X_RHI_DEBUG=1`) | `vulkan-validationlayers` |
| The launcher (`build.py --launcher`), on top of the above | `libvulkan-dev libfreetype-dev libfontconfig-dev` (X11, Wayland, xkbcommon, D-Bus: already listed) |

Fedora / Arch get the right package names from `--check-deps`. The FFmpeg packages are no longer needed (2026-11-26:
the movies have their own decoder, `src/video/mpeg2.cpp`; with them went Fedora's FFmpeg / RPMFusion conflict, issue
63). A Vulkan 1.3 driver is needed to play (Mesa's RADV / ANV, NVIDIA's driver): `vulkaninfo --summary` shows it. The Vulkan headers, volk (the loader) and VMA come with the
build (FetchContent), so no Vulkan SDK is needed.

- **The compiler is clang only** (`tools/toolchain.py` takes the newest LLVM 19+ from `/usr/lib/llvm-<N>/bin` or
  PATH). It is the same compiler as on Windows (llvm-mingw's clang), so the generated code and its numerics are the same; and
  `PS2_GUEST_CC` needs its `preserve_none`. GCC is not supported.
- **The flags match clang-cl's** (`ps2xRuntime/cmake/ReleaseMode.cmake`): `-march=x86-64-v3` (= `/arch:AVX2`; for an
  older CPU `-march=sandybridge` = `/arch:AVX`, or x86-64-v2 - `PS2X_CPU`, picked from `/proc/cpuinfo`),
  `-ffp-contract=off` (the PS2 rounds a multiply-add twice: DECISIONS.md 2026-10-22), `-fno-math-errno`,
  **`-fno-strict-aliasing`** (clang-cl's default; the runtime and generated code read guest memory through casts), no
  stack protector or CET (Ubuntu turns them on).
- **Memory**: a unity batch of generated code takes up to ~2 GB to compile. CMake allows one compile job, and one
  ThinLTO job at the link, per 2 GB of RAM (at most one per core): `VCS_COMPILE_JOBS` and `PS2X_LTO_JOBS` in the CMake
  cache override this.
- The game is `build/vcs` and its settings are `build/vcs.ini`. Saves and caches go to `$XDG_DATA_HOME/VCSRecomp`
  (`~/.local/share/VCSRecomp`); `VCS_DATA_DIR` works as on Windows.

### SteamOS, Bazzite, Silverblue (read-only systems)

Their own files are read-only: `dnf` refuses, and SteamOS counts packages as installed whose headers it left out. The build
goes into a Distrobox container instead (both kinds of system bring Distrobox), and the game it makes runs on the system
itself. `build.py --install-deps`, or *Set up the container* on the launcher's Build tools step, does it (about 1 GB, no
password); after that `build.py` runs itself in the container and nothing else changes:

```
python3 tools/build.py --install-deps                  # makes the container vcs-build (Fedora 43) and fills it
python3 tools/build.py --recompile "<your disc>.iso"   # builds in there
distrobox rm vcs-build                                 # to be rid of it
```

- `toolchain.linux_read_only` recognises them (`/run/ostree-booted`, `ID=steamos`), `container_ready` says whether the
  container has every package this version needs (`build/container.json`), `build.py` `build_in_container` runs the build.
- The disc and the source must be somewhere the container sees: the home folder, `/run/media`, `/mnt`, `/media`.
- Stopping the outer `build.py` (the launcher's Cancel) ends the build inside: it notices its input closing
  (`stop_with_the_host`).
- Checked on a Mac with a stand-in for Distrobox only (2026-12-27). On a real Steam Deck / Bazzite: to do.

## The launcher

Players get it as an AppImage with every release (`VCS-Recomp-<v>-x86_64.AppImage`, glibc 2.35+: Ubuntu 22.04,
Debian 12 and newer; docs/LAUNCHER.md "The Linux release"); it puts the release's files in
`~/.local/share/VCSRecomp/install` and builds the game there. On Debian / Ubuntu releases whose clang is older than 19
the package step adds LLVM's repository (apt.llvm.org) first (`tools/linux_packages.py`).

`python3 tools/build.py --launcher` builds `VCSLauncher` (repository root): the same launcher as on Windows - setup,
build, play - native on X11 and Wayland, drawing with Vulkan and FreeType (docs/LAUNCHER.md "Linux"). Its build tools
step installs missing packages through `pkexec` (`python3 tools/build.py --install-deps`, the desktop's password
prompt) or opens a terminal with the command. `VCS_LAUNCHER_VIDEO=x11|wayland`, `VCS_LAUNCHER_VK_DEBUG=1` and
`VCS_LAUNCHER_VK_DEVICE=<name>` are its switches.

## Running

- The renderer is Vulkan (`[present] Vulkan on <GPU>` in the log). `VCS_RHI=null` draws nothing: the null backend,
  for checking the CPU side on its own.
- **Which graphics card**: Graphics > **Graphics card** lists the cards by name, a dedicated card before an integrated
  one ("(integrated)" after its name), the first the default (since 2026-11-12, DECISIONS.md; `VCS_GPU=<id>` for one
  run). The log's `[rhi] graphics cards, fastest first:` line has the same list, each card with its id and, when it
  cannot be used, what it lacks; after "not in the list:" the devices the menu leaves out (software renderers, Vulkan
  older than 1.3); after "using" the one taken. On the laptop: `Intel(R) HD Graphics 520 (SKL GT2) (integrated)
  [364574466]; not in the list: llvmpipe (LLVM 20.1.2, 256 bits) (software); using Intel(R) HD Graphics 520 (SKL
  GT2)`. `VCS_VK_DEVICE=<number | part of the name>` picks one whatever the setting says ("(VCS_VK_DEVICE)" after the
  name). Mesa's software renderer (llvmpipe) is only taken when nothing else can be used, and the log then says so
  (`[rhi] Vulkan: drawing with the software renderer`): a few frames a second.
- **Hidden test runs** (`PS2X_HIDDEN=1`, everything in `tools/` uses it) make no swapchain at all: the back buffer is
  a texture. Presenting to a hidden window can block forever under Wayland (FIFO waits for a frame callback that never
  comes), and screenshots come from off-screen captures anyway.
- SDL picks Wayland when it runs, X11 otherwise. `SDL_VIDEO_DRIVER=x11` / `wayland` chooses for one run.
- The control channel (`tools/gamectl.py`, the rig) is the same TCP port. The rig copies cards with `shutil` (Linux
  keeps no settable creation time; the card's `.ps2x-order` file holds its directory order) and stops a hung game
  through its process group.

## Debugging

- **Crashes**: SIGSEGV / SIGBUS / SIGILL / SIGFPE print `[crash]` lines with each frame as `module+offset (symbol)`,
  and an `llvm-symbolizer -e <module> <offsets>` line that gives files and lines (`src/debug/crash.cpp`; the exe is
  linked `-rdynamic`, and the runtime and our code carry line tables). The process then dies of the signal itself, so
  the exit status and core dumps stay as they would be. For anything harder: `gdb --args build/vcs <iso>`
  (`tools/minidbg.py` is Windows only).
- **Profiler**: `VCS_PROFILE=5` works as on Windows (`src/debug/profiler.cpp`: one SIGPROF per sample instead of
  SuspendThread), including `VCS_PROFILE_THREAD`, `VCS_PROFILE_SPIKES` and `VCS_PROFILE_GUEST_FILE`.
  `VCS_PROFILE_CALLERS` and `VCS_PROFILE_LINES` are Windows only: `perf record -g build/vcs <iso>` covers them.
- **Vulkan**: `PS2X_RHI_DEBUG=1` turns on the Khronos validation layer and prints its messages as `[rhi] vulkan`.
  `VK_KHRONOS_VALIDATION_VALIDATE_SYNC=true` adds the synchronization checks. `PS2X_RHI_STATS=1` prints draws,
  descriptor writes, passes, suspended passes, barriers, upload volume and the CPU's waits (fence, acquire, submit,
  present) per frame every 5 s. `PS2X_GPU_TIMING=1` gives GPU time per marker as on D3D11 (gs_hw breaks the pass at
  every draw for it); `PS2X_RHI_GPU_TIME=1` times the passes as they are and the whole frame.
- **A locked desktop** (the greeter on another VT; found 2026-11-10): logind takes the card's device nodes
  (`/dev/dri/*`, an ACL for the active session's user) away, so Vulkan finds only llvmpipe (`vulkaninfo --summary`:
  "Unable to open device /dev/dri/renderD128: Permission denied") and the game draws on the processor at ~6 fps; and
  the window manager maps no window, so a shown window waits in `SDL_ShowWindow` for ever (the log ends at
  `[platform] full screen`). Neither is the game's: test with the desktop unlocked. What still works behind the lock,
  from a shell without `DISPLAY`: `DISPLAY=:0 XAUTHORITY=~/.Xauthority VCS_RHI=null` and hidden runs (the tools'
  default) - the game at full speed without a picture, which is enough for every check that reads the game's memory
  or the log (`controls_check.py` then fails its "screenshot key": the PNG is black).
- **Benchmarks**: run without the control channel (`PS2X_PERF_LOG` gives the [perf] lines): the control channel turns
  on the brightness probe, a full GPU wait every frame (PERFORMANCE.md 16).

## Differences from Windows, and why

| Area | Windows | Linux | Why |
|---|---|---|---|
| Renderer | D3D11 (reference) | Vulkan | D3D11 is Windows only. The Vulkan backend builds on Windows too (`-DVCS_RHI_VULKAN=ON`, then Graphics > Graphics API), to compare it with D3D11 on the same PC |
| Shaders | D3DCompile (Windows' d3dcompiler_47.dll) -> DXBC (`tools/hlsl_dxbc.py`; fxc's bytes) | glslang -> SPIR-V (`tools/hlsl_spirv.py`), once, by `tools/shaders.py build`; committed | One HLSL source. glslang ignores `[[vk::index(1)]]`, so the script moves the second output to Location 0 Index 1 itself. `VCS_SPIRV` adds a point size, which Vulkan needs for points |
| Dear ImGui | `imgui_impl_dx11` | `render/ui_renderer.cpp` (through the RHI) | One pipeline for every target format (the swapchain's BGRA, the RGBA captures) |
| Write watch (`ps2_write_watch.cpp`) | `GetWriteWatch` (dirty bits: free writes) | userfaultfd async write-protect + `PAGEMAP_SCAN`, **opt-in** (`PS2X_WRITE_WATCH=1`) | Correct (0 wrong skips), but each first write to a page after a fold is a page fault on the game thread: no net gain measured (PERFORMANCE.md 20) |
| Card creation time | `GetFileAttributesExW` | `statx` birth time (mtime without one) | Only the order of new entries; `.ps2x-order` is the source of truth |

## Work list

| Step | Status |
|---|---|
| Toolchain: clang 19+ found, flags as clang-cl, RAM-capped jobs, `--check-deps` | done (2026-10-30): builds with clang 20 on Mint 22.3. Ubuntu's clang-20 picks GCC 14's folder, which has no libstdc++: `toolchain.py` passes `--gcc-install-dir` of the newest GCC that has one. SDL's XTest is off (one package less). libstdc++ needed a few includes MSVC's STL brought in |
| Recompile on Linux; `generated/` the same as on Windows | recompiles (10,387 files); tree hash `0f27b7e8...` (CRLF -> LF, names + contents of generated/ee and vu1) - to compare with a Windows recompile |
| Host / runtime fixes: exe folder, XDG data folder, `_BitScanForward`, `fseek` sign on LP64, IOP `strtol` 32-bit, control socket SIGPIPE / reuse, debug trap, card birth time, rig kill / copy | done (2026-10-30), syntax-checked with GCC 13 |
| Null RHI backend (`VCS_RHI=null`) | done, not run in the game yet |
| Vulkan RHI backend + SPIR-V shaders + RHI ImGui renderer | runs (2026-10-30, HD 520 / Mesa ANV, X11): title flyover and intro cutscene look right; 27-29 fps at the 30 fps cap in a quick build. Fixed on the way: bindings kept pointers to destroyed buffers (D3D11 keeps a reference) - destroyed objects now unbind themselves |
| Bit-exact checks on Linux: `PS2X_HLE_VERIFY=1`, `PS2X_VU0_VERIFY=1`, `--iop-tests` | VU0: 0 differences in millions of runs of every program; SPU2 tests pass; HLE (150 s from an empty card: flyover, intro): setup programs, re-draws, C++ clipper, env pass exact; world fast path 8 packets within 1 and 11 off of 2.46 M (103 vertices, ST / XYZF) - not Linux's: Windows' reference has the same (2026-11-03, 150 s: clang-cl 8 within 1 / 13 off of 3.35 M, llvm-mingw 11 / 14 of 3.08 M) |
| Vulkan validation (`PS2X_RHI_DEBUG=1`, 70 s flyover + intro) | clean: 0 errors, 0 warnings; 1-2 suspended passes a frame (in-pass copies), 0 waits |
| Picture: Windows D3D11 vs Windows Vulkan, Windows reference vs Linux Vulkan (`scenes.py compare`) | to do |
| Crash handler (signals, module+offset, llvm-symbolizer line) | done, tested in a stand-alone program |
| Sampling profiler (SIGPROF) | works in the game (`VCS_PROFILE_THREAD=MainThread`, PERFORMANCE.md 16) |
| Write watch: userfaultfd `WP_ASYNC` + `PAGEMAP_SCAN` (Linux 6.7+) | done, opt-in: correct, no net gain on the laptop (PERFORMANCE.md 20) |
| PGO on Linux (training from a new game when the rig's saves are missing) | done: no measurable gain over ThinLTO on the laptop (PERFORMANCE.md 20) |
| Input delay measured and cut (host-paced frames, frame lead) | done: 60 cap 50 -> 34 ms (PERFORMANCE.md 19) |
| The scheduler's guest-thread switches (C++ throws) on Linux vs Windows: `bench.py` | to do |
| GPU timing (`PS2X_GPU_TIMING`) for Vulkan: timestamp queries | done (and `PS2X_RHI_GPU_TIME`) |
| Vulkan optimisation pass: layout-based barriers, incremental push descriptors; spirv-opt measured (no gain) | done: 60 fps locked at a 60 cap on the HD 520 (PERFORMANCE.md 16) |
| The rig on Linux: regress, tour, saves, trainer, controls, shakedown, finale, soundcheck, soak, framerate audit | to do |
| The launcher: X11 + Wayland, Vulkan, FreeType, portal dialogs, `--install-deps`; CI job on Ubuntu 24.04 (lavapipe) | done (2026-11-01): checked in nested Xephyr / weston (docs/LAUNCHER.md "Checked (Linux)"); GNOME / KDE by hand to do; a Linux release to do |
| The Windows stutter work (PERFORMANCE.md 21-24) on Linux | done (2026-11-02, PERFORMANCE.md 25): portable, in; Vulkan's free-threaded texture creation added, off by default (no gain on the laptop; `PS2X_HW_EARLY_TEXTURES=1`); `cruise.py` from a copy of the player's card |
| Hitches driving in the city on the laptop (PERFORMANCE.md 26) | measured: the main thread's driver CPU per draw and the GPU, both at the 60 Hz budget in dense views. Done: no shader depth on Vulkan (early Z), constants written only when they change, redundant Vulkan state not recorded (GPU -10%, main thread -10-15%); then (PERFORMANCE.md 27) depth as dynamic state (pipeline binds -60 to -70%) and vertex uploads of the written bytes only: main thread -12 to -16%, its frames over 20 ms 61 -> 24 |
| The GitHub issues round of 2026-11-10 (0.2.5's changes: Purple Haze, the radio wheel, rotor damage, F12, the graphics card) | done (2026-11-10; PROGRESS.md milestone 9 has the numbers): first behind a locked desktop on the null renderer, then on the HD 520 with the window shown - all pass (`haze_check.py` with its picture, `controls_check.py` 75 of 75, `shakedown.py`), 57.5 fps at a 60 cap as before; the Vulkan backend got its `[rhi] graphics cards` line. 2026-11-12: merged with the setting's list of cards by name; the list, the "(integrated)" mark and the one log line seen on the HD 520. Not checked: a ThinLTO build, two cards |
| The changes of 2026-11-10 - 11-14 (RSL memory limit, the on-foot wall fix, the macOS port's shared code, full screen by default, the motion blur's history, the MMI fixes, the radio off the air) | done (2026-11-14, quick build, HD 520, window shown): the recompile changed no generated file (#80: VCS uses none of the seven); `VCS_SELFTEST=1` all ok (the seven MMI macros included); `controls_check.py` 77 of 77; a night drive at 60 fps: `[gs-hw] motion blur` ghost 34-35 ms behind, 4 pictures kept, as on Windows; `[music-timing]` hooked; `[rsl-world] memory` lines; `saves.py`, `shakedown.py`, the launcher's `--self-test` pass. `controls_check`'s wall check now runs in god mode: Vic died in 2 of 10 rounds there and respawned at a hospital, where the mouse's turn measured nothing. Not checked: `memcheck.py`'s full run, a ThinLTO build |
| The changes of 2026-11-26 / 27 (own MPEG-2 decoder, no FFmpeg, the recompiler's own libraries, own deflate, committed shaders) | done (2026-11-27, quick build, HD 520, window shown): `recompile.py --compare` against the generated/ee of 2026-11-14 (the old recompiler, the same inputs) - identical, 10,386 files, 1196 warnings / 561 errors. The game built without a warning; a fresh build folder fetches only SDL3, Dear ImGui, Vulkan-Headers, volk and VMA, and its recompiler and libraries build. `shaders.py check --rebuild`: the pinned glslang / SPIRV-Cross build here and give the committed bytes. `movie_check.py`: STINGS 321 / 321, INTRO 2527 / 2527, none dropped, at most 0.07 s from the sound. No FFmpeg baseline here, so FFmpeg's pictures came from GStreamer (`avdec_mpeg2video`, I420) through the game's own BT.601 formula: lowest 57.47 dB, median 60.7, largest difference 7 (Mac 57.38, Windows 57.5). Two cautions for that route: GStreamer's demuxer gives 2526 INTRO pictures, so the game's picture n is its n-1, and its `videoconvert` RGB reads ~43 dB against the game, while libmpeg2 and FFmpeg agree at ~60 - a colour conversion difference, not the decoder. Gameplay from the user card copy: three city spots and a 45 s drive draw normally on Vulkan; screenshots (our deflate) inflate through Python's zlib with valid CRCs. Launcher build + `--self-test` on the HD 520; `release.py --platform linux --worktree --allow-new-glibc`: 27 MB AppImage that self-tests, an old deps cache (with zlib, fmt, ELFIO...) fetched again with only the five, the shader inputs inside and current, and the payload configures offline from its deps/. Not checked: a ThinLTO build, the rig suite |
| The crash and install fixes of 2026-12-27, and the renderer work of 12-26 | checked on Linux (2026-12-27, Debian 13, clang 19, ThinLTO, i5-6400T, HD 530, Mesa 25.0.7; hidden runs under Xvfb, no monitor): recompiled and built from the disc; Vulkan with validation and sync validation over boot, flyover, cutscene, gameplay and pause map: `VK_EXT_extended_dynamic_state` on, no message - after a fix: the pixel shaders declared the point size as an input nothing writes (VUID-RuntimeSpirv-OpEntryPoint-08743; `VCS_VERTEX` in `tools/hlsl_spirv.py`). `gamectl.py devicelost`: exit code 6. `saves.py`, `menu_check.py` (33), `hud_check.py`, `prompts_check.py`, `trainer_check.py`, `controls_check.py` (78), `finale_check.py`, `haze_check.py`, `shakedown.py`, `--iop-tests`, the launcher's `--self-test`: pass; `movie_check.py`: every picture shown, none dropped (no baseline here to compare with). `bench.py`: 60 fps at a 60 cap at every spot and on the drive. `memcheck.py --minutes 8 --leg 20`: levels off at 361 MB, no crash (it finds the game by its program file now: the main thread's name hid it on Linux). `soak.py` is Windows only (PowerShell). Two checks at once need `--port`: `hud_check.py`, `haze_check.py`, `prompts_check.py` and `shakedown.py` share the default one. `render_check.py` needs `PS2X_HW_POSTFX=bt` here (below): 59 of 64 comparisons (8 scenes, 1x and 2x) the same, 5 at 2x off by at most 3 pixels by 1. Not checked: AMD, the build container, a window on a real monitor |
| `render_check.py` (`PS2X_HW_COMPARE`) hangs the HD 530 | open (2026-12-27): the GPU stops ~1 s after the start ("GPU hung on one of our command buffers", then device lost) when both renderers do the native frame copy (`PS2X_HW_POSTFX` letter `c`) in one frame. Only the comparison: either renderer alone runs, uncapped too. Validation finds nothing before the hang and llvmpipe runs the same commands; no difference with static depth, full barriers, `PS2X_RHI_FULL_COPY`, `INTEL_DEBUG=noccs,nohiz,nofc`, `PS2X_HW_BLUR_HISTORY=0`. `PS2X_HW_POSTFX=bt` avoids it |
| Performance on this laptop (i5 Skylake, HD 520: the "modest hardware" target) in PERFORMANCE.md | 30 locked (original timing), 60 locked at a 60 cap, ~83 shown fps uncapped (frame-rate independent; PERFORMANCE.md 16-18) |

## Immutable distributions (Bazzite, Fedora Silverblue/Kinoite, SteamOS)

On image-based distributions the system can't install the build dependencies directly. Build and run the game inside a [Distrobox](https://distrobox.it/) container instead. It shares your home folder, display, sound and GPU with the host, so the game runs natively. Tested on Bazzite with a Fedora 43 container (AMD RX 9060 XT, RADV).

1. Create and enter the container (on the host):

   ```
   distrobox create --name vcsbox --image registry.fedoraproject.org/fedora-toolbox:43
   distrobox enter vcsbox
   ```

2. Get the source (inside the container):

   ```
   git clone --recursive https://github.com/gothamor/gta-vcs-recomp.git ~/games/vcs-recomp
   cd ~/games/vcs-recomp
   ```

3. Install the dependencies. `python3 tools/build.py --check-deps` lists them; on Fedora 43 it is the following, plus `cmake`/`ninja-build` (so the build doesn't download its own) and the Vulkan driver and tools for the container:

   ```
   sudo dnf install -y pkgconf-pkg-config glslang ffmpeg-free-devel libX11-devel libXext-devel \
       libXrandr-devel libXcursor-devel libXi-devel libXfixes-devel libXScrnSaver-devel \
       wayland-devel wayland-protocols-devel libxkbcommon-devel libdecor-devel pipewire-devel \
       pulseaudio-libs-devel alsa-lib-devel systemd-devel dbus-devel clang lld llvm \
       vulkan-headers vulkan-loader-devel freetype-devel fontconfig-devel \
       cmake ninja-build mesa-vulkan-drivers vulkan-tools
   ```

4. Check that the container sees your GPU:

   ```
   vulkaninfo --summary
   ```

   Your GPU should be listed (not only `llvmpipe`). Loader warnings about `libvulkan_dzn.so` can be ignored.

5. Build, giving the path to your disc (your home folder is shared, so it can stay where it is, e.g. in `~/Downloads`):

   ```
   python3 tools/build.py --recompile ~/Downloads/"Grand Theft Auto - Vice City Stories (USA).iso"
   ```

6. Play from inside the container with `./build/vcs`, or from the host's application menu with a launcher in `~/.local/share/applications/gta-vcs.desktop`:

   ```
   [Desktop Entry]
   Type=Application
   Name=GTA Vice City Stories
   Exec=distrobox enter vcsbox -- /home/YOUR_USER/games/vcs-recomp/build/vcs
   Path=/home/YOUR_USER/games/vcs-recomp/build
   Icon=applications-games
   Terminal=false
   Categories=Game;
   ```

   Replace `YOUR_USER` with your user name.

To update later: `distrobox enter vcsbox`, then `cd ~/games/vcs-recomp && git pull && python3 tools/build.py --recompile-if-needed`.
