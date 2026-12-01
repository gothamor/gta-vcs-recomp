// Compiled shaders of the ray-traced lighting (render/shaders/rt.hlsl, gs_draw.hlsl GBUFFER=1) for an RHI backend.
#pragma once

#include "rhi/rhi.h"

namespace render
{
    struct RtShaders
    {
        rhi::ShaderCode worldGbufVS, litGbufVS, gbufPS; // the G-buffer replay
        rhi::ShaderCode trace[2], bounce[2], temporal[2]; // [multisampled scene depth]
        rhi::ShaderCode filter, mask;
        rhi::ShaderCode fullscreenVS;
        rhi::ShaderCode composite[4][2]; // [0 multiply, 1 add, 2 subtract, 3 debug view][multisampled scene depth]
    };

    // The backend's (empty for the null backend)
    const RtShaders &rtShaders(rhi::Backend backend);
}
