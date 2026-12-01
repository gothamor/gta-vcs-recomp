# Ray-traced lighting

An option (Graphics > Ray-traced lighting, default Off) that lights the 3D scene with rays traced against its own
triangles, on any GPU: software ray tracing in compute shaders, no DXR / Vulkan ray-tracing extensions, no vendor SDK.
D3D11 (feature level 11_0), Vulkan 1.3 and Metal (Apple Silicon) run the same HLSL.

Status (2026-12-01): **sun / moon shadows and sky occlusion** in both modes (first delivery, 2026-11-30); in Full also
**the game's lamps** (street lamps, headlights, tail lights) as ray-traced lights with shadows, **one bounce** of light
and the game's own brightness kept (second delivery); in both modes **shadows through the holes of fences and leaves**
(alpha masks), the packets the VU culls out of view and what was seen kept while within reach (third, 2026-12-01). Not
yet: casters behind the camera the game never sent, a variance-guided denoiser. See "Next" at the end.

| Setting (vcs.ini key, environment) | Values | Default |
|---|---|---|
| Ray-traced lighting (`display.rt_lighting`, `VCS_RT`) | 0 Off (original), 1 Shadows & sky, 2 Full | Off |
| Ray tracing quality (`display.rt_quality`, `VCS_RT_QUALITY`) | 0 Low, 1 Medium, 2 High, 3 Ultra | Medium |
| Original light kept (Full) (`display.rt_original_light`, `VCS_RT_ORIGINAL`) | 0-100 % | 25 % |

All three apply live. Debug switches: `VCS_RT_DEBUG=1..9` (sun visibility, sky visibility, normals, albedo, baked light,
G-buffer coverage - green where the replay holds the pixel, red where the depth fallback runs, blue fading at the
radius, 7 the lamps' light, 8 the bounce, 9 what the rays see - a ray from the camera to each pixel's surface: white
where it hits that surface, grey where something of the rays' scene is in front, black where it finds nothing there),
`VCS_RT_OFFSCREEN=0` (no out-of-view packets for the rays), `VCS_RT_LOG=1` (instances, BLAS builds, pool use, the game's lights, the
peds' BLASes and CPU cost every 5 s), `VCS_RT_POOL_MB` (BVH pool, default 96), `VCS_RT_LIGHTLOG=1` (the game's light
block as it changes, game-internals.md 6p), `VCS_RT_ABLATE=mask` (parts left out, for measuring: 1 the lamps' shadow
rays, 2 the bounce hit's sun ray, 4 the bounce hit's lamps, 8 the bounce, 16 a quarter of the bounce rays, 32 the alpha
masks - all solid; the rig's `rt <mode> <quality> <view> <mask>` sets it for a run). The rig's `camera <x> <y> <z>
<yaw> <pitch>` / `camera off` holds the camera at a pose (the trainer's free camera, `vcs::freecam::place`) for fixed
views to compare.

## Why this design

- **The game has no per-pixel lighting** (game-internals.md 6p): the prelit world is one baked colour per vertex, the
  lit models 4 directional lights + ambient per vertex. Replacing lighting needs what the GPU never had: the surface's
  colour without its light (albedo), a normal, a position. The renderer already rasterises every native draw itself, so
  it can draw them again into a G-buffer - visibility stays rasterised, rays start from the G-buffer (a hybrid deferred
  renderer).
- **PS2 geometry is small**: a draw is one VU packet of at most 256 vertices (254 triangles). A BLAS per packet mesh is
  built once on the CPU (binned SAH, under a millisecond for hundreds of them) and kept in one GPU pool; a TLAS over the
  frame's few thousand instances is rebuilt on the CPU every frame. Two-level BVH2, stack traversal in a compute shader
  (any-hit for shadow rays).
- **Vendor-neutral**: AMD's Brixelizer GI (SDF-based, compute) needs D3D12 / Vulkan SM6.6 - not D3D11 or Metal; hardware
  ray tracing needs RTX / RDNA2+. A plain compute traversal runs on a GTX 1080 Ti, an Intel HD 520 and an M1 alike.
- **Bounded**: rays only within a radius of the camera (100-400 m by quality); beyond it the game's own lighting fades
  back in over the last 15 %. That bounds the TLAS, the rays' length and the cost, and hides that the scene for the
  rays is what the game drew (see "What the rays see").

## A frame

```
GS stage (recording)                    executor (main thread, gs_hw.cpp)                 rtl::Lighting (rt_lighting.cpp)
native draw + world matrix ─┐           draws as before ...
RT-only geometry ───────────┼─► Frame   first draw reading the scene target ─► rtRelight ─► begin: camera matrices
light block (lit models) ───┘           (frame copy / bloom), or the frame's end      │       G-buffer targets
                                         G-buffer replay (same VS, GBUFFER PS) ◄──────┘
                                         relight ───────────────────────────────────────► BLAS builds, TLAS, uploads
                                                                                          trace ─► temporal ─► filter
                                                                                          composite into the scene
```

1. **Recording** (`vcs_hle_world.cpp`, GS stage): each native draw carries its object -> world matrix (VU 0-3 folded
   with the position scale / offset 42 / 43, as the window matrix is; skinned peds: VU 0-3 as it is) and, for lit
   models, the light block (`GSNativeDraw::world`, `lightDir / lightColour / ambient`). Packets the game draws as GS
   primitives - env-mapped vehicles, world packets through the C++ clipper - are sent as RT-only geometry
   (`GS::submitRtGeometry`): positions and matrix, nothing drawn, no GS register touched. The GS stage keeps them as
   `RtRecord`s per frame, and RT-only meshes as `MeshCreate { rtOnly }`.
2. **The mesh mirror**: every mesh the renderer creates is also given to `rtl::Lighting::meshCreated` (positions only,
   CPU); deletes follow the renderer's LRU. When the option is turned on, the executor makes the renderer and bumps
   `g_rtEpoch`; the GS stage then sends every mesh again as it is next drawn (`rtResync`).
3. **Where the 3D ends**: the first native depth-tested draw names the scene target (FBP 140 in VCS). The relight runs
   before the first draw that reads that target as a texture - the frame copy to FBP 0 or the bloom chain - so the
   transparent draws, particles and everything 3D are in, and no post effect or HUD is.
4. **G-buffer replay** (Full only - Shadows & sky works from the depth alone and only clears it): the scene's
   depth-writing native draws are drawn again with the same vertex shaders (`vs_world` / `vs_lit` built with
   `GBUFFER=1`: + world position, + world normal for lit models) and the GS pixel shader's own texturing and alpha test
   (`ps_gbuffer`), into albedo (RGBA8: the texture's colour, alpha 1 lit / 0.5 unlit), baked light (RGBA8: the vertex
   colour - the game's light - and the fog factor) and normal (RG16F octahedral; the prelit world has none: the
   triangle's own from the position's derivatives). It is depth-tested against **the scene's own finished depth**
   (GEQUAL, no writes, the replay pulled 32 Z24 units nearer): only each pixel's visible surface passes - no overdraw,
   and a pixel the replay wrote is **held** (it is that surface). Near-camera world packets go through the VU's C++
   clipper as GS primitives; with the option on they also come as replay-only native draws (`gbufferOnly`), or the
   ground at your feet would not be held. A multisampled scene keeps a depth of its own for the replay (held: within 4
   Z24 units of the scene's; `VCS_RT_OWN_DEPTH=1` forces that path). Anything else with 3D depth (env-mapped cars,
   GS-drawn 3D) gets a normal from the depth of its neighbours and the multiply below.
5. **Scene**: the draws share a handful of world matrices (a city frame: ~20 for ~300 draws - a sector of the world
   is one), so the static world packets with one matrix are an **object**: one BLAS over all their triangles, built on
   a worker thread and kept while seen in the last 10 s - or, while the BVH pool is under three quarters full, for up
   to 45 s while any of it is within the rays' reach (a building passed a while ago still casts its shadow when the
   camera turns back). When the game shows another area (`CGame::currArea`: an interior, outdoors) all of it goes:
   the save starts in the barracks' interior, which stands where the yard is, and its walls shaded the yard. Packets
   new since an object's last build are traced as instances of their own until the next. Packets the VU would cull
   (out of view: the parts of a sector off screen, ~12 % of the world packets) come too, for the rays only
   (`GSNativeDraw::rtOnly`: recorded with their GS state, not drawn, not replayed). Moving
   things (rigid lit models, env-mapped vehicles) are a BLAS per packet mesh (built on first use, at most 400 a frame).
   Skinned peds come anew every frame (their vertices are the frame's): the packets of one ped - the same matrix, within
   3 m of the first - are one BLAS, built every frame by a fast builder (Morton order, halves; `buildBlasFast`) into the
   pool's tail, within 30 / 40 / 60 / 60 m by quality. (A BLAS per packet was ~1000 SAH builds a frame in a crowd, 13 ms
   of CPU; one SAH BLAS over all the peds 20 ms, and a box over the whole street that every ray entered; a BLAS per ped
   with the fast builder: ~1.4 ms for 20 000 triangles.) A TLAS over it all every frame. The draws' matrices are relative
   to the world cell the streaming follows (game-internals.md 6p): the handler adds the cell's origin, so all of this is
   in the map's own coordinates.
6. **Rays** (`cs_trace`, one thread per traced pixel): the surface from the scene's depth (`pixelToWorld`, the camera
   derived from a draw's window and world matrices), one sun ray inside a 1-degree cone (soft edges) and one
   cosine-weighted sky ray of a few metres (occlusion). Low / Medium trace one pixel of every 2x2 block, a different one
   each frame. In Full also:
   - **Lamps**: the game's own light list - street lamps, headlights, tail lights (CPointLights::AddLight, hooked:
     `vcs_lighting.cpp`; game-internals.md 6p), handed to the renderer in order with the frame's draws
     (`GSNativeDraw::RtLights`). The game keeps only the 32 lights within 22 m of the camera; the hook takes every one it
     is given (~550 a frame at night in the city), and the street lamps stay for 8 s after the game last gave them (a
     lamp is given only while it is drawn: one just behind the camera still lights the street). At most 128, nearest
     first, that reach into the traced radius. Each traced pixel adds them all up - `(1 - d^2/r^2)^2 / (1 + 4 d^2/r^2) *
     N.L`: an inverse square softened to 1/2 at half the reach, windowed to 0 at it; headlights a cone from the car's
     front (the game puts them at its centre) - and gives the strongest few a shadow ray to a point of the bulb (Low 1,
     Medium 1, High 2, Ultra 3); the rest count unshadowed. Light units: the game's 0..1 colour x 255 x 0.9 (street
     lamps), 0.35 (headlights), 0.25 (a vehicle's other lights).
   - **Bounce** (`cs_bounce`, Medium and up): one traced pixel of each block a frame in turn - one full-resolution pixel
     of each 4 x 4 - sends a cosine-weighted ray up to 12 / 20 / 30 m to the nearest hit (a closest-hit traversal,
     nearer child first). What it hit gives back its colour - the triangle's: the mean of its vertices' colours (the
     prelit world's paint, kept in `BvhTri::v0.w`; grey for lit models), as a hue at a reflectance of 0.3 - lit by the
     sun (a shadow ray of up to 60 m), the sky and the lamps (unshadowed). A pass of its own, one thread per bounce ray:
     inside `cs_trace` the few bouncing threads held up their whole warp (a quarter of the rays saved only 43 %).
   Both are colours in light units (0..255, 128 the GS's 1.0).

   **Alpha masks** (all modes): a draw whose texture's alpha cuts holes - the alpha test (the game sets GEQUAL /
   GREATER 8 on nearly every world draw) or alpha blending - gets its texture's alpha as a mask: 128 x 128 bits over the
   whole texture, the draw's own test applied (blended: alpha >= 64 of the GS's opaque 128), baked on the GPU by
   `cs_mask` from the renderer's texture (once per texture and test; 2048 tiles, 4 MB). Each triangle carries its
   corners' texture coordinates (made from the mesh's own and the vertex program's texture rows, 0..1 over the texture,
   half floats) and its mask tile (`BvhTri`, 64 bytes). A shadow or bounce ray that hits a triangle reads the mask at
   the hit and goes on through a hole: a chain-link fence casts its wires, a palm its fronds. Peds (rebuilt every frame)
   and RT-only geometry stay solid.
7. **History** (`cs_temporal`): reprojected through the last frame's camera, kept where the distance agrees, blended
   over 10 (sun) / 20 (sky) / 4 (lamps: headlights move) frames, the bounce over 8 of its samples (one every 4 frames
   at a pixel). **Filter** (`cs_filter`): one or two a-trous steps weighted by distance, the lamps and the bounce by
   normal too; the bounce gets one step more than the rest.
8. **Composite** into the scene target (alpha untouched: the GS's later blends read it), one full-screen triangle per
   blend:
   - multiply (`dst * src`): the game's light with the sun's share shadowed and the sky's share occluded,
     `ratio = (ambient * sky + sun * N.L * shadow) / (ambient + sun * N.L)` in the game's own light colours - Shadows &
     sky everywhere, Full where the pixel isn't held;
   - add, then reverse-subtract (Full, held lit pixels): the difference between the surface lit by the rays and the
     surface as the game lit it, both through the GS's `tex * col / 128` and the fog factor. Lit by the rays:
     `paint * k * luma(0.5 * (ambient * sky + sun * N.L * shadow)) + paintTrue * (lamps + k * bounce)`, mixed with the
     baked light by "Original light kept". `paint` is the baked colour at a brightness of 1 (its hue: the world's painted
     colour; no channel above 1.5, or a deep blue glows); the sun and sky give a brightness only (their tint is in the
     baked colours). `paintTrue` is `paint` with the hue of the game's ambient taken out (blue at night), for the lamps
     and the bounce, which bring their own colour: a white headlight on a grey road is grey. `k` keeps **the game's own
     brightness**: the game's prelit world is far darker at night than its light block for models says (the yard at
     Fort Baxter came out twice as bright as the game's, pale blue), so `cs_trace` sums over the held pixels the game's
     baked brightness and the rays' unshadowed sun and sky brightness (per group in group-shared memory, then one atomic
     add per group), and the composite scales the sun, sky and bounce by their ratio (0.25 .. 2). The rays decide where
     the light falls, the game how bright its world is; the lamps keep their own strength, so they stand out at night.
     Two passes because a UNORM target clamps a negative source.
   Blending per sample keeps MSAA.

## What the rays see

What the game drew near the camera, and what it sent and the VU culled; kept as point 5 says. A building behind the
camera that was never on screen - after a teleport, say - casts no shadow until it has been: the game sends no packets
for a sector out of view (its world walk tests each sector's sphere first; see "Next"). Fences, leaves and other
alpha-tested or blended geometry let light through their holes. Peds are in (rebuilt every frame, solid),
vehicles too (rigid lit packets, and the env-mapped ones as RT-only geometry). The lamps are the lights the game itself
adds (its 2D effects with a range, vehicles' lights): neon, lit windows and lights painted into the world are not
lights for the rays ("Original light kept" mixes them back).

## Files

| File | What |
|---|---|
| `src/render/rt/rt_lighting.h/.cpp` | settings, the mesh mirror, BLAS pool (slots by size class, LRU eviction), TLAS, camera maths, passes |
| `src/render/rt/rt_bvh.h/.cpp` | binned-SAH BVH builder, the fast one for the peds (Morton order), strips to triangles (+ their colour), a CPU ray cast |
| `src/render/rt/rt_shaders.h/.cpp` | the compiled shaders per backend |
| `src/render/shaders/rt.hlsl` | trace (sun, sky, lamps, exposure sums), bounce, temporal, filter, composite |
| `src/render/shaders/gs_draw.hlsl` (`GBUFFER=1`) | the G-buffer replay |
| `src/game/vcs_lighting.cpp` | the settings; the AddLight hook (the game's lights) |
| `src/game/vcs_hle_world.cpp` | world matrices, light block, RT-only geometry |
| `third_party/.../gs_hw.cpp` (`rtFrameStart` ... `rtRelight`, `SubmitRtGeometry`) | recording (+ the frame's lights, `RtLights`) and the replay (only draws within the rays' reach) |
| `src/rhi/*` | compute, storage textures / buffers, half-float formats, extra colour targets (all backends) |

## Measurements

GTX 1080 Ti, i7-7700K, D3D11, quick build (not LTO), 2026-11-30/12-01; GPU ms per game frame from `PS2X_GPU_TIMING=1`
(a scratch script switching the modes with the rig's `rt` command; each window 10 s, so a mode switch inside one blurs
it - the numbers are ±30 %). Internal resolution 3x = 1920x1344 (2.6 MP, about 1440p's pixel count), 6x = 3840x2688
(10 MP, above 4K's 8.3).

| Scene | Res | Quality | Mode | Rays (trace) | All RT passes | Frame without RT |
|---|---|---|---|---|---|---|
| Fort Baxter, noon | 3x | Medium | Shadows & sky | 0.6 | 0.84 | 2.4 |
| Fort Baxter, noon | 3x | Medium | Full | 0.64 | 1.06 + G-buffer 1.9 | |
| Fort Baxter, noon | 3x | High | Shadows & sky | 2.6 | 3.4 | |
| City (-675, 1425), noon | 3x | Medium | Shadows & sky | 1.8 | 2.1 | 4.0 |
| City (-675, 1425), noon | 3x | Medium | Full | 1.9 | 2.6 + G-buffer 1.2-6.7 | |
| City (-675, 1425), noon | 3x | High | Shadows & sky | 8.0 | 9.0 | |
| Fort Baxter, noon | 6x | Medium | Shadows & sky | 4.6 | 5.6 | 8.3 |
| Fort Baxter, noon | 6x | High | Shadows & sky | 18 | 21 | |

- The object BLASes halved the rays' cost (city, Medium: 3.8 -> 1.8 ms; Fort Baxter 1.0 -> 0.6).
- The G-buffer's span is GPU time between two timestamps: the CPU submitting ~300 replayed draws (a constant buffer
  each) sits inside it, so it reads high (1.2-6.7 ms for the same scene); the replay on the scene's depth shades each
  pixel about once.
- CPU (main thread, `VCS_RT_LOG`): 1.0-1.9 ms a frame for the scene (most of it rebuilding the peds' BLASes and the
  TLAS) + < 0.1 ms submitting, in the quick build.
- At the game's own 30 fps cap the frame times did not move in any mode at 1x-3x; 6x High doubled the GPU frame.
- Vulkan (a `VCS_RHI_VULKAN=ON` build, `VCS_RHI=vulkan`) draws the same pictures (rays, coverage, composite).

**Second delivery (lamps, bounce; 2026-12-01).** A steadier bench: the game's own densities (`VCS_TRAFFIC` / `VCS_PEDS`
/ `VCS_DRAW_DISTANCE=100`; the user's 300 % made the scene change between windows), frames uncapped (`VCS_FPS=240`,
`VCS_VSYNC=0`: at a 30 fps cap the GPU clocks down and the timestamps stretch), each configuration in turn three times
in 10 s windows, the median. City (-675, 1425) from a car, 3x (1920x1344), the player's car's headlights on at night:

| Mode, quality | 22:00 trace | 22:00 all RT passes | 12:00 trace | 12:00 all RT passes | G-buffer |
|---|---|---|---|---|---|
| Shadows & sky, Medium | 3.0 | 4.1 | 2.9 | 4.1 | - |
| Full, Low (lamps, no bounce) | 4.1 | 5.4 | 2.1 | 3.5 | 1.7-2.3 |
| Full, Medium | 4.6 (+ bounce 1.3) | 7.8 | 2.5 | 5.5 | 2.4-2.6 |
| Full, High | 18.5 | 24.5 | 10.1 | 16.3 | 2.5-3.3 |

- On the way there (22:00, Full Medium): 11.1 ms with the bounce inside `cs_trace` -> 6.9 with its own pass; the
  lamps' shadow rays ~0.8 ms (one each), the lamps' sums and the extra targets ~1.5. Group-shared traversal stacks
  (interleaved by thread) made the trace 25 % slower on the 1080 Ti: the stacks stay local arrays.
- CPU (`VCS_RT_LOG`): 1.3-2.1 ms a frame for the scene at the game's densities (the peds' BLASes 0.3-0.9 ms of it); at
  300 % pedestrians ~3.5 ms (20 000 ped triangles: 1.4 ms).
- Frames uncapped: Shadows & sky 12.7 ms, Full Medium 17-18 ms - Full's CPU side (the replay's draws) is most of the
  difference; the replay now skips draws wholly beyond the rays' reach.

**Third delivery (alpha masks, out-of-view packets; 2026-12-01).** The same bench at noon: the alpha masks
(`VCS_RT_ABLATE` 32 off / on) and the out-of-view packets (`VCS_RT_OFFSCREEN` 0 / 1) changed neither the GPU time
(Shadows & sky Medium 3.9-4.4 ms, Full Medium 6.1-6.9 ms all passes, within the runs' spread) nor the frame time; the
masks' bake is ~300 a minute at first, then none.

## Checks done

- **Off is the authentic frame**: nothing is recorded or run (no `RtRecord`, no replay-only draw, no pass, the depth
  targets as before); the 31 existing `gs_draw.hlsl` shaders compile to the same DXBC bytes as before the change, and
  the 82 SPIR-V / MSL outputs in `compiled/` are unchanged (only new ones added).
- **The camera** worked out from the draws equals TheCamera's position at every spot tried (rig `rt` command).
- **The relight point**: `VCS_RT_LOG` shows it at the bloom's downsample with 0 native draws into the scene after it.
- **D3D11 debug layer** (`PS2X_RHI_DEBUG=1`): no errors with the option on.
- `tools/rt_check.py`: every mode and debug view at Fort Baxter and two city spots, noon / 19:00 / 23:00; with `--car`
  (headlights) and the lamps' / bounce views at noon and 22:00, on D3D11 and Vulkan (2026-12-01).
- **The game's lights**: the hook's arguments match the entries AddLight writes into the game's own list (rig `peek` of
  `0x7169F0` at night: a car's headlight and tail light, Fort Baxter's yard lamps; game-internals.md 6p). Off, the hook
  only calls the game's function (nothing is read or kept).
- **Off is still the authentic frame**: `gs_draw.hlsl` is untouched by the second delivery; only `rt_*` outputs in
  `compiled/` changed.
- **Alpha masks** (third delivery): fixed views (the rig's `camera`) at Fort Baxter's fence at noon and on Ocean Drive at
  16:00, masks on / off (`VCS_RT_ABLATE=32`), Shadows & sky and sun visibility: off, the fence is a solid band of
  shadow over the pavement and grass behind it; on, its posts, rails and chain-link pattern. View 9 (what the rays
  see) white over the fronds and the fence - the masks agree with what the game draws (a few specks at the fronds' soft
  edges, alpha under 64). D3D11 and Vulkan. Off: the culled packets' path, the frontend's PRIM write and the free
  camera are as before unless the option is on (or the rig's `camera` is used).
- **Not checked**: Metal (no Mac in this session: written to the same contract, compiled shaders committed; if a
  shader or pipeline fails there the renderer reports it and the option locks itself), the Vulkan validation layer (not
  installed here), Linux, MSAA with the option on, the launcher's settings, long play (memory over hours).

## Next

- Speed: a wider BVH (4 children) for the traversal; High at full resolution is 4x Medium's rays - a High that traces
  half the pixels with more rays each may suit the bounce better; the replay's CPU cost (a constant buffer and a draw
  per replayed packet).
- The bounce: a world-space radiance cache (hashed grid) instead of a ray per 16 pixels; a few dark specks along hard
  edges where a pixel has neither a sample nor history yet (the filter weighs them out by distance).
- Lamps: one shadow ray picked by weighted reservoir sampling among all the lamps at a pixel (now the strongest few get
  one, the rest none); the coronas (`FUN_0027C308`, game-internals.md 6p) for neon and lights the game doesn't add.
- Casters the game never sent: a sector out of view is dropped by the world walk before any packet is made (its
  sphere through `CCamera::IsSphereVisible`, then the sector's box; game-internals.md 6p). Answering both "visible /
  partly" within the rays' reach (at those call sites only) did send them (~20 more sectors a frame, culled packet by
  packet, given to the rays) for +0.5 ms of the game thread and up to +4 ms a frame, but the hotel north-west of
  Ocean Drive that shades the lawn at 16:00 still did not reach the rays from behind (it does once seen) - left out
  until that is understood.
- A better denoiser (variance-guided, SVGF-like) and smooth normals for the prelit world (per packet).
