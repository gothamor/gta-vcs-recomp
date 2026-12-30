// Dialogue only. The game's pause menu still controls whether subtitles appear.
#pragma once

class PS2Runtime;
namespace vcs
{
    class IsoImage;
    namespace subtitles
    {
        void registerSettings();
        void install(PS2Runtime &runtime, const IsoImage &iso);
    }
}
