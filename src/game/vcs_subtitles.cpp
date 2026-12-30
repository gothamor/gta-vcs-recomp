// Select dialogue when it is queued, translate only the temporary copy the HUD will lay out.
// The queue, the Brief page, timings and text used by scripts and saves stay original.
#include "game/vcs_subtitles.h"

#include "disc/iso_image.h"
#include "ps2_runtime.h"
#include "ps2_runtime_macros.h"
#include "settings/settings.h"

#include <atomic>
#include <cstdio>
#include <cstring>
#include <span>
#include <string>
#include <string_view>

namespace vcs::subtitles
{
    namespace
    {
        constexpr uint32_t kText = 0x0048A2A0u;    // -> CText: MAIN, current mission, flags, mission name
        constexpr uint32_t kMessage = 0x00741210u; // small message: text pointer, flags, duration, start time
        constexpr uint32_t kTime = 0x004CD104u;
        constexpr size_t kCapacity = 256;          // UTF-16 units including the terminator

        uint32_t word(const uint8_t *p)
        {
            uint32_t v;
            std::memcpy(&v, p, sizeof(v));
            return v;
        }

        std::string_view name(const uint8_t *p)
        {
            size_t n = 0;
            while (n < 8 && p[n])
                ++n;
            return {reinterpret_cast<const char *>(p), n};
        }

        using Bytes = std::span<const uint8_t>;

        // Each GXT chunk starts with a four-byte tag and the byte count of its payload.
        Bytes chunk(Bytes file, size_t offset, const char *tag)
        {
            if (offset > file.size() || file.size() - offset < 8 || std::memcmp(file.data() + offset, tag, 4))
                return {};
            const size_t size = word(file.data() + offset + 4);
            if (size > file.size() - offset - 8)
                return {};
            return file.subspan(offset + 8, size);
        }

        // Offsets differ between languages. Match the table and its eight-byte key, never the English spelling.
        std::u16string lookup(Bytes file, std::string_view table, std::string_view key)
        {
            Bytes tables = chunk(file, 0, "TABL");
            for (; tables.size() >= 12; tables = tables.subspan(12))
            {
                if (name(tables.data()) != table)
                    continue;
                size_t offset = word(tables.data() + 8);
                if (table != "MAIN")
                {
                    if (offset > file.size() || file.size() - offset < 8 || name(file.data() + offset) != table)
                        return {};
                    offset += 8;
                }
                const Bytes keys = chunk(file, offset, "TKEY");
                if (keys.empty() || keys.size() % 12)
                    return {};
                const Bytes data = chunk(file, offset + 8 + keys.size(), "TDAT");
                for (size_t i = 0; i < keys.size(); i += 12)
                {
                    if (name(keys.data() + i + 4) != key)
                        continue;
                    const size_t start = word(keys.data() + i);
                    if (start >= data.size() || start % 2)
                        return {};
                    std::u16string line;
                    for (size_t p = start; p + 1 < data.size() && line.size() < kCapacity; p += 2)
                    {
                        const char16_t ch = data[p] | (data[p + 1] << 8);
                        if (!ch)
                            return line;
                        line.push_back(ch);
                    }
                    return {}; // unterminated or too large for the game's stack buffer
                }
                break;
            }
            return {};
        }

        // Stable ini values. Each additional disc language needs one entry here.
        struct Language
        {
            int id;
            const char *label;
            const char *file;
            Bytes bytes;
        };
        Language g_languages[] = {
            {1, "Español", "SPANISH.GXT", {}},
            {2, "Français", "FRENCH.GXT", {}},
            {3, "Deutsch", "GERMAN.GXT", {}},
            {4, "Italiano", "ITALIAN.GXT", {}},
            {5, "English (US)", "AMERICAN.GXT", {}}, // Original uses ENGLISH.GXT even on SLUS-21590.
        };
        std::atomic<int> g_language{0};

        bool inRam(uint32_t address, size_t length)
        {
            return address >= 0x100000u && address < 0x2000000u && length <= 0x2000000u - address;
        }

        // CText has already resolved the key to a pointer. Recover it once per line from the live TKEY entries.
        std::u16string translate(const uint8_t *ram, uint32_t text, Bytes file)
        {
            const uint32_t base = word(ram + kText);
            if (!inRam(base, 0x2B) || !inRam(text, 2))
                return {};
            const uint8_t *ctext = ram + base;
            for (int offset : {0, 0x10})
            {
                if (offset && !(ctext[0x21] && ctext[0x22]))
                    continue;
                const uint32_t entries = word(ctext + offset), count = word(ctext + offset + 4);
                if (count > 20000 || !inRam(entries, count * 12))
                    continue;
                for (uint32_t i = 0; i < count; ++i)
                {
                    const uint8_t *entry = ram + entries + i * 12;
                    if (word(entry) == text)
                        return lookup(file, offset ? name(ctext + 0x23) : "MAIN", name(entry + 4));
                }
            }
            return {};
        }

        PS2Runtime::RecompiledFunction g_queue = nullptr, g_format = nullptr;
        // Game thread only. The address alone can be reused after mission streaming or by another message.
        uint32_t g_source = 0, g_start = 0;
        std::u16string g_line;

        PS2_GUEST_CC void queue(uint8_t *ram, R5900Context *ctx, PS2Runtime *runtime)
        {
            g_line.clear();
            const int language = g_language.load();
            const uint32_t ra = GPR_U32(ctx, 31);
            // Cutscene timeline, speech and the two subtitle script commands. Ordinary PRINT_NOW shares this queue.
            if (language && (ra == 0x4286A8 || ra == 0x1C6EBC || ra == 0x3DCC10 || ra == 0x3DCD48))
            {
                g_source = GPR_U32(ctx, 4);
                g_start = word(ram + kTime);
                for (const auto &lang : g_languages)
                    if (language == lang.id && !lang.bytes.empty())
                        g_line = translate(ram, g_source, lang.bytes);
            }
            g_queue(ram, ctx, runtime);
        }

        PS2_GUEST_CC void format(uint8_t *ram, R5900Context *ctx, PS2Runtime *runtime)
        {
            // Both small-message passes allocate 256 units at sp. These dialogue calls take no number arguments.
            // Replace their working copy before string / button expansion and measurement, never the GXT itself.
            const uint32_t ra = GPR_U32(ctx, 31), dst = GPR_U32(ctx, 4);
            if (!g_line.empty() && (ra == 0x3AEFB8 || ra == 0x3B1128) &&
                word(ram + kMessage) == g_source && word(ram + kMessage + 12) == g_start &&
                dst == GPR_U32(ctx, 29) && inRam(dst, kCapacity * 2))
                std::memcpy(ram + dst, g_line.c_str(), (g_line.size() + 1) * sizeof(char16_t));
            g_format(ram, ctx, runtime);
        }
    }

    void registerSettings()
    {
        settings::Spec s;
        s.key = "audio.subtitle_language";
        s.page = "Audio";
        s.section = "Language";
        s.label = "Subtitle language";
        s.help = "Changes dialogue from the next line. Turn on Subtitles in the pause menu under Display. "
                 "Menus and objectives stay in English.";
        s.type = settings::Type::Choice;
        s.choices = {{"Original (English)", 0}};
        for (const auto &lang : g_languages)
            s.choices.push_back({lang.label, lang.id});
        s.env = "VCS_SUBTITLE_LANGUAGE";
        s.onChange = [](int v) { g_language.store(v); };
        settings::add(s);
    }

    void install(PS2Runtime &runtime, const IsoImage &iso)
    {
        for (auto &lang : g_languages)
        {
            IsoEntry entry;
            // The ISO mapping outlives the runtime. Adding languages needn't copy them all at startup.
            lang.bytes = {};
            if (iso.find(lang.file, entry) && !entry.isDirectory && entry.size &&
                uint64_t(entry.lba) * IsoImage::kSectorSize + entry.size <= uint64_t(iso.totalSectors()) * IsoImage::kSectorSize)
            {
                const Bytes file(iso.sectorPtr(entry.lba), entry.size);
                if (!chunk(file, 0, "TABL").empty())
                {
                    lang.bytes = file;
                    continue;
                }
            }
            std::fprintf(stderr, "[subtitles] cannot read %s, using original dialogue\n", lang.file);
        }
        g_queue = runtime.lookupFunction(0x3AF160);
        g_format = runtime.lookupFunction(0x3AFBE0);
        if (g_queue && g_format)
        {
            runtime.replaceFunction(0x3AF160, queue);
            runtime.replaceFunction(0x3AFBE0, format);
        }
        else
            std::fprintf(stderr, "[subtitles] message hooks unavailable, using original dialogue\n");
    }
}
