// The ray-traced lighting's world feed (docs/RAY_TRACED_LIGHTING.md, game-internals.md 6b / 6p): the rays see the world
// the game has loaded around the camera, not only what it drew. The game draws a piece of the world (an entry of the
// current cell's list: a geometry resource and its matrix) only when its bounding sphere is in view, so a building behind
// the camera that was never on screen cast no shadow. Each frame the world walk's hook goes through that list itself and
// rebuilds, from the game's memory, the packets of every entry within the rays' reach - the same meshes (key and vertices)
// the native draw makes of them, so a drawn packet and a fed one are the same member of their object
// (render/rt/rt_lighting.cpp) - and hands them to the renderer as geometry for the rays only (GSNativeDraw::rtFed), each
// entry again every few seconds while it stays within reach (the rays keep an object 10 s after it was last given).
// VCS_RT_WORLD=0 turns it off (only what the game drew, as before).
#pragma once

#include <cstdint>

class PS2Runtime;

namespace vcs::rtworld
{
    // the hook on the world walk (FUN_0023E748)
    void install(PS2Runtime &runtime);
    // the entries the walk took since the last call to the renderer's frame: the HLE draw handlers call it with their
    // ray-tracing data (as vcs::lighting::flushPointLights), on the GS stage
    void flush();
    // the world program's position scale / offset (VU 42 / 43) as a world draw had them: the native handler notes them
    void noteScaleOffset(const float scale[4], const float offset[4]);
    // VCS_RT_LOG: a world packet the game drew (GS stage) - how many of them the feed made too, at the same place
    void noteDrawn(uint64_t meshKey, const float world[12], const void *vertices, uint32_t bytes);
}
