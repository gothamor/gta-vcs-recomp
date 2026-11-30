// The ray-traced lighting's settings (render/rt/rt_lighting.h, docs/RAY_TRACED_LIGHTING.md): Graphics > Ray-traced
// lighting. All live: the renderer takes them at the next frame (turning it on makes its buffers then; off frees them).
#include "game/vcs_lighting.h"

#include "render/rt/rt_lighting.h"
#include "settings/settings.h"

namespace vcs::lighting
{
    void registerSettings()
    {
        using settings::Type;
        auto unsupported = [] { return !rtl::supported(); };
        const char *note = "This graphics card or API can't run it (no compute shaders).";

        settings::Spec s;
        s.key = "display.rt_lighting";
        s.page = "Graphics";
        s.section = "Ray-traced lighting";
        s.label = "Ray-traced lighting";
        s.help = "Lights the 3D world with rays traced against its geometry, on any graphics card (no ray-tracing hardware "
                 "needed). Shadows & sky keeps the game's own lighting and adds real sun and moon shadows and sky "
                 "occlusion (darker corners, under cars and trees). Full replaces the game's lighting with ray-traced sun "
                 "and sky light in the game's own colours for the time of day. Off is the original. Costs GPU time.";
        s.type = Type::Choice;
        s.choices = {{"Off (original)", rtl::ModeOff}, {"Shadows & sky", rtl::ModeShadowsSky}, {"Full", rtl::ModeFull}};
        s.defaultValue = rtl::ModeOff;
        s.env = "VCS_RT";
        s.onChange = [](int v) { rtl::setMode(v); };
        s.locked = unsupported;
        s.lockedValue = rtl::ModeOff;
        s.lockedNote = note;
        settings::add(s);

        s = {};
        s.key = "display.rt_quality";
        s.page = "Graphics";
        s.section = "Ray-traced lighting";
        s.label = "Ray tracing quality";
        s.help = "How many rays and how far: Low and Medium trace a quarter of the pixels (the rest fill in over a few "
                 "frames) within 100 / 160 m; High and Ultra every pixel within 250 / 400 m. Beyond that the game's own "
                 "lighting fades back in.";
        s.type = Type::Choice;
        s.choices = {{"Low", rtl::QualityLow}, {"Medium", rtl::QualityMedium}, {"High", rtl::QualityHigh}, {"Ultra", rtl::QualityUltra}};
        s.defaultValue = rtl::QualityMedium;
        s.env = "VCS_RT_QUALITY";
        s.onChange = [](int v) { rtl::setQuality(v); };
        s.locked = unsupported;
        s.lockedValue = rtl::QualityMedium;
        s.lockedNote = note;
        settings::add(s);

        s = {};
        s.key = "display.rt_original_light";
        s.page = "Graphics";
        s.section = "Ray-traced lighting";
        s.label = "Original light kept (Full)";
        s.help = "With Full: how much of the game's own lighting is mixed back in. It holds what rays from the sun and "
                 "sky alone don't give: lit windows and street lamps at night, interiors, colour painted into the world.";
        s.type = Type::Integer;
        s.min = 0;
        s.max = 100;
        s.format = "%d%%";
        s.defaultValue = 25;
        s.env = "VCS_RT_ORIGINAL";
        s.onChange = [](int v) { rtl::setOriginalLight(v); };
        s.locked = unsupported;
        s.lockedValue = 25;
        s.lockedNote = note;
        settings::add(s);
    }
}
