// The ray-traced lighting's settings (Graphics > Ray-traced lighting; render/rt/rt_lighting.h), and the game's lights
// for its lamps (CPointLights::AddLight, game-internals.md 6p)
#pragma once

class PS2Runtime;

namespace vcs::lighting
{
    void registerSettings();
    // the hook on the game's AddLight: every light it is given, recorded while the ray-traced lighting runs
    void install(PS2Runtime &runtime);
    // the lights recorded since the last call to the renderer's frame (GSNativeDraw::RtLights): the HLE draw handlers
    // call it with their ray-tracing data, so the lights go into the frame drawn after they were added
    void flushPointLights();
    // the ray-traced lighting takes the world packets the VU culls (out of view: they still cast shadows into it);
    // VCS_RT_OFFSCREEN=0 leaves them out, for comparing
    bool offscreenOn();
}
