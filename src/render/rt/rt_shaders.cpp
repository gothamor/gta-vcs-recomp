// See rt_shaders.h. The headers come from src/render/CMakeLists.txt (shaders/shaders.txt), as gs_shaders.cpp's.
#include "render/rt/rt_shaders.h"

#if defined(VCS_HAVE_D3D11)
using BYTE = unsigned char; // fxc's /Fh headers declare `const BYTE name[]`
#include "dxbc/gs_world_gbuf_vs.h"
#include "dxbc/gs_lit_gbuf_vs.h"
#include "dxbc/gs_gbuf_ps.h"
#include "dxbc/rt_trace_cs.h"
#include "dxbc/rt_trace_ms_cs.h"
#include "dxbc/rt_bounce_cs.h"
#include "dxbc/rt_bounce_ms_cs.h"
#include "dxbc/rt_temporal_cs.h"
#include "dxbc/rt_temporal_ms_cs.h"
#include "dxbc/rt_filter_cs.h"
#include "dxbc/rt_mask_cs.h"
#include "dxbc/rt_fullscreen_vs.h"
#include "dxbc/rt_composite0_ps.h"
#include "dxbc/rt_composite0_ms_ps.h"
#include "dxbc/rt_composite1_ps.h"
#include "dxbc/rt_composite1_ms_ps.h"
#include "dxbc/rt_composite2_ps.h"
#include "dxbc/rt_composite2_ms_ps.h"
#include "dxbc/rt_composite3_ps.h"
#include "dxbc/rt_composite3_ms_ps.h"
#endif
#if defined(VCS_HAVE_VULKAN)
#include "spirv/gs_world_gbuf_vs.h"
#include "spirv/gs_lit_gbuf_vs.h"
#include "spirv/gs_gbuf_ps.h"
#include "spirv/rt_trace_cs.h"
#include "spirv/rt_trace_ms_cs.h"
#include "spirv/rt_bounce_cs.h"
#include "spirv/rt_bounce_ms_cs.h"
#include "spirv/rt_temporal_cs.h"
#include "spirv/rt_temporal_ms_cs.h"
#include "spirv/rt_filter_cs.h"
#include "spirv/rt_mask_cs.h"
#include "spirv/rt_fullscreen_vs.h"
#include "spirv/rt_composite0_ps.h"
#include "spirv/rt_composite0_ms_ps.h"
#include "spirv/rt_composite1_ps.h"
#include "spirv/rt_composite1_ms_ps.h"
#include "spirv/rt_composite2_ps.h"
#include "spirv/rt_composite2_ms_ps.h"
#include "spirv/rt_composite3_ps.h"
#include "spirv/rt_composite3_ms_ps.h"
#endif
#if defined(VCS_HAVE_METAL)
#include "msl/gs_world_gbuf_vs.h"
#include "msl/gs_lit_gbuf_vs.h"
#include "msl/gs_gbuf_ps.h"
#include "msl/rt_trace_cs.h"
#include "msl/rt_trace_ms_cs.h"
#include "msl/rt_bounce_cs.h"
#include "msl/rt_bounce_ms_cs.h"
#include "msl/rt_temporal_cs.h"
#include "msl/rt_temporal_ms_cs.h"
#include "msl/rt_filter_cs.h"
#include "msl/rt_mask_cs.h"
#include "msl/rt_fullscreen_vs.h"
#include "msl/rt_composite0_ps.h"
#include "msl/rt_composite0_ms_ps.h"
#include "msl/rt_composite1_ps.h"
#include "msl/rt_composite1_ms_ps.h"
#include "msl/rt_composite2_ps.h"
#include "msl/rt_composite2_ms_ps.h"
#include "msl/rt_composite3_ps.h"
#include "msl/rt_composite3_ms_ps.h"
#endif

namespace render
{
#define VCS_RT_SHADER(name) rhi::ShaderCode{name, sizeof(name)}
#define VCS_RT_SHADERS(S)                                                                           \
    RtShaders s;                                                                                    \
    s.worldGbufVS = VCS_RT_SHADER(kGsWorldGbufVS##S);                                               \
    s.litGbufVS = VCS_RT_SHADER(kGsLitGbufVS##S);                                                   \
    s.gbufPS = VCS_RT_SHADER(kGsGbufPS##S);                                                         \
    s.trace[0] = VCS_RT_SHADER(kRtTraceCS##S);                                                      \
    s.trace[1] = VCS_RT_SHADER(kRtTraceMsCS##S);                                                    \
    s.bounce[0] = VCS_RT_SHADER(kRtBounceCS##S);                                                    \
    s.bounce[1] = VCS_RT_SHADER(kRtBounceMsCS##S);                                                  \
    s.temporal[0] = VCS_RT_SHADER(kRtTemporalCS##S);                                                \
    s.temporal[1] = VCS_RT_SHADER(kRtTemporalMsCS##S);                                              \
    s.filter = VCS_RT_SHADER(kRtFilterCS##S);                                                       \
    s.mask = VCS_RT_SHADER(kRtMaskCS##S);                                                           \
    s.fullscreenVS = VCS_RT_SHADER(kRtFullscreenVS##S);                                             \
    s.composite[0][0] = VCS_RT_SHADER(kRtComposite0PS##S);                                          \
    s.composite[0][1] = VCS_RT_SHADER(kRtComposite0MsPS##S);                                        \
    s.composite[1][0] = VCS_RT_SHADER(kRtComposite1PS##S);                                          \
    s.composite[1][1] = VCS_RT_SHADER(kRtComposite1MsPS##S);                                        \
    s.composite[2][0] = VCS_RT_SHADER(kRtComposite2PS##S);                                          \
    s.composite[2][1] = VCS_RT_SHADER(kRtComposite2MsPS##S);                                        \
    s.composite[3][0] = VCS_RT_SHADER(kRtComposite3PS##S);                                          \
    s.composite[3][1] = VCS_RT_SHADER(kRtComposite3MsPS##S);                                        \
    return s

    namespace
    {
#if defined(VCS_HAVE_D3D11)
        RtShaders makeDxbc() { VCS_RT_SHADERS(); }
#endif
#if defined(VCS_HAVE_VULKAN)
        RtShaders makeSpirv() { VCS_RT_SHADERS(_spv); }
#endif
#if defined(VCS_HAVE_METAL)
        RtShaders makeMsl() { VCS_RT_SHADERS(_msl); }
#endif
    }

    const RtShaders &rtShaders(rhi::Backend backend)
    {
#if defined(VCS_HAVE_D3D11)
        static const RtShaders dxbc = makeDxbc();
        if (backend == rhi::Backend::D3D11)
            return dxbc;
#endif
#if defined(VCS_HAVE_VULKAN)
        static const RtShaders spirv = makeSpirv();
        if (backend == rhi::Backend::Vulkan)
            return spirv;
#endif
#if defined(VCS_HAVE_METAL)
        static const RtShaders msl = makeMsl();
        if (backend == rhi::Backend::Metal)
            return msl;
#endif
        (void)backend;
        static const RtShaders none{};
        return none;
    }
}
