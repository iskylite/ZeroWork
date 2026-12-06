#!/usr/bin/env python3
"""Import the Rex terminal palettes and derive independent ZeroWork UI colors.

UI derivation runs in OKLab/OKLCH. sRGB mixing toward pure white bleached every
light shell surface into the same near-white, and a fixed luminance clamp on the
filled action threw away the hue Rex gives the same tone in its terminal.
"""

import argparse
from collections import Counter
import json
import math
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = Path(
    "/Applications/Rex.app/Contents/Resources/"
    "SuperUI_SuperDesignTokens.bundle/Contents/Resources/themes.json"
)
DESTINATION = ROOT / "src/config/rex_theme_presets.zig"
MONOCHROME = {"silver-point-dark", "silver-point-light"}
TERMINAL_KEYS = {
    "background": "bg",
    "foreground": "fg",
    "cursor": "cursor",
    "cursorText": "cursor_text",
    "selectionBackground": "selection",
    "selectionForeground": "selection_fg",
}
BLACK = (0, 0, 0)
WHITE = (255, 255, 255)
SRGB_LUMINANCE = (0.2126, 0.7152, 0.0722)

# Perceptual ink ladder. Each rank is a quiet step below the one above it, which
# is what makes hierarchy read. The previous 9.0/7.5/6.3 pull over-darkened every
# hue toward its pole and left no visible difference between secondary and tertiary.
INK_TARGET = (7.0, 4.5, 3.5)
# Floors published by src/ui/app_theme.zig for auxiliary inks over composited
# material surfaces, plus a margin so derived interaction states keep the rank.
INK_FLOOR = (6.2, 5.4, 4.5)
INK_MARGIN = 0.12


def rgb(value):
    if not re.fullmatch(r"#[0-9a-fA-F]{6}", value):
        raise ValueError(f"invalid source sRGB color {value!r}")
    return tuple(int(value[i:i + 2], 16) for i in (1, 3, 5))


def p3_literal(value):
    match = re.fullmatch(r"color\(display-p3 (\S+) (\S+) (\S+)\)", value)
    if match is None or any(not 0 <= float(part) <= 1 for part in match.groups()):
        raise ValueError(f"invalid source Display P3 color {value!r}")
    # Keep Rex's decimal components verbatim. Zig stores them without 8-bit quantization.
    return ".{ " + ", ".join(match.groups()) + " }"


def rgba_literal(color, alpha=255):
    return "0x" + "".join(f"{channel:02x}" for channel in (*color, alpha))


def _linear(channel):
    value = channel / 255
    return value / 12.92 if value <= 0.04045 else ((value + 0.055) / 1.055) ** 2.4


def _encoded(value):
    value = min(1.0, max(0.0, value))
    return value * 12.92 if value <= 0.0031308 else 1.055 * value ** (1 / 2.4) - 0.055


def oklab(color):
    """sRGB -> OKLab, so equal numeric steps look like equal steps."""
    red, green, blue = (_linear(channel) for channel in color)
    l = 0.4122214708 * red + 0.5363325363 * green + 0.0514459929 * blue
    m = 0.2119034982 * red + 0.6806995451 * green + 0.1073969566 * blue
    s = 0.0883024619 * red + 0.2817188376 * green + 0.6299787005 * blue
    l, m, s = (math.copysign(abs(value) ** (1 / 3), value) for value in (l, m, s))
    return (
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    )


def oklch(color):
    lightness, a, b = oklab(color)
    return lightness, math.hypot(a, b), math.atan2(b, a)


def from_oklch(lightness, chroma, hue):
    """OKLCH -> sRGB, reducing chroma instead of clipping one channel."""
    lightness = min(1.0, max(0.0, lightness))

    def channels(value):
        a, b = value * math.cos(hue), value * math.sin(hue)
        l = lightness + 0.3963377774 * a + 0.2158037573 * b
        m = lightness - 0.1055613458 * a - 0.0638541728 * b
        s = lightness - 0.0894841775 * a - 1.2914855480 * b
        l, m, s = l ** 3, m ** 3, s ** 3
        return (
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        )

    low, high = 0.0, max(0.0, chroma)
    if any(value < 0 or value > 1 for value in channels(high)):
        for _ in range(24):
            middle = (low + high) / 2
            if any(value < 0 or value > 1 for value in channels(middle)):
                high = middle
            else:
                low = middle
    else:
        low = high
    return tuple(int(round(_encoded(value) * 255)) for value in channels(low))


def shift(color, lightness_delta, chroma_scale=1.0):
    """Move lightness only, keeping the source hue and scaled chroma."""
    lightness, chroma, hue = oklch(color)
    return from_oklch(lightness + lightness_delta, chroma * chroma_scale, hue)


def blend(first, second, weight):
    """Perceptual interpolation between two tones."""
    a, b = oklab(first), oklab(second)
    lightness = a[0] + (b[0] - a[0]) * weight
    x = a[1] + (b[1] - a[1]) * weight
    y = a[2] + (b[2] - a[2]) * weight
    return from_oklch(lightness, math.hypot(x, y), math.atan2(y, x))


def luminance(color):
    return sum(
        channel * weight
        for channel, weight in zip((_linear(value) for value in color), SRGB_LUMINANCE)
    )


def contrast(a, b):
    low, high = sorted((luminance(a), luminance(b)))
    return (high + 0.05) / (low + 0.05)


def toward(seed, pole, condition):
    for step in range(256):
        candidate = blend(seed, pole, step / 255)
        if condition(candidate):
            return candidate
    raise ValueError(f"no readable color between {seed} and {pole}")


def readable(seed, pole, surfaces, minimum):
    return toward(seed, pole, lambda color: all(
        contrast(color, surface) >= minimum for surface in surfaces
    ))


def rank_minimum(index):
    """Perceptual target, raised to the published floor when that is stricter."""
    return max(INK_TARGET[index], INK_FLOOR[index] + INK_MARGIN)


def label_ink(color):
    """Mirror of app_theme.actionForeground: white only when it reaches 4.5:1."""
    return WHITE if contrast(color, WHITE) >= 4.5 else BLACK


def filled_action(accent, dark):
    """Keep the Rex hue and step OKLab lightness only until the label reads.

    A fixed sRGB luminance clamp (<= 0.13 light, >= 0.38 dark) used to force the
    label contrast. It dragged every hue toward the pole, so the shell accent no
    longer looked like the terminal cursor it came from. Walking lightness in
    small OKLCH steps keeps hue and chroma and stops at the first tone that clears
    the filled-action floor for the ink the widget layer will really pick.
    """
    direction = 1 if dark else -1
    for step in range(1, 201):
        candidate = shift(accent, direction * step * 0.004)
        # Filled actions stay a distinct role: the raw cursor tone is the link and
        # icon accent, so never publish the same RGB twice.
        if candidate == accent:
            continue
        if contrast(candidate, label_ink(candidate)) >= 4.62:
            return candidate
    raise ValueError(f"no readable filled action tone for {accent}")


def filled_action_2(action, dark):
    """Second gradient stop: one quiet step further from the shared label ink."""
    ink = label_ink(action)
    direction = 1 if dark else -1
    for step in range(1, 41):
        candidate = shift(action, direction * step * 0.004)
        if contrast(candidate, ink) >= 4.62:
            return candidate
    raise ValueError(f"no second filled action tone for {action}")


def ui_colors(source, dark):
    """Derive UI semantic tones separately from the untouched terminal palette."""
    bg = rgb(source["background"])
    fg = rgb(source["foreground"])
    accent = rgb(source["cursor"])
    red, green, yellow = (rgb(source["ansi"][channel]) for channel in (1, 2, 3))
    ink, canvas = (WHITE, BLACK) if dark else (BLACK, WHITE)

    # A quiet OKLab ladder in the terminal hue family. Dark shells climb toward
    # the ink; light shells step down from the background instead of mixing 55%
    # white into the sidebar, which flattened every panel to the same near-white.
    app = shift(bg, -0.004 if dark else -0.055)
    sidebar = shift(bg, 0.026 if dark else -0.022)
    raised = shift(bg, 0.042 if dark else -0.008)
    overlay = shift(bg, 0.050 if dark else 0.004)
    # Wells are sunken fields: they step below the app canvas, never merely away
    # from the overlay. Deriving from app keeps that relation on every hue.
    well = readable(shift(app, -0.020), BLACK, (overlay,), 1.13)
    hover = readable(blend(overlay, ink, 0.08), overlay, (ink,), 9.1)
    selected = readable(blend(sidebar, accent, 0.16), sidebar, (ink,), 9.1)
    surfaces = (app, sidebar, raised, overlay, well, hover, selected)

    # Keep room for the interaction overlays generated by theme_states.zig.
    fg_1 = readable(fg, ink, surfaces, rank_minimum(0))
    fg_2 = readable(blend(fg_1, overlay, 0.13), ink, surfaces, rank_minimum(1))
    fg_3 = readable(blend(fg_1, overlay, 0.24), ink, surfaces, rank_minimum(2))
    action = filled_action(accent, dark)
    danger = readable(red, ink, (canvas,), 6 if dark else 5.5)

    colors = {
        "action_accent": action,
        "action_accent_2": filled_action_2(action, dark),
        "action_danger": danger,
        "app": app,
        "surface_1": sidebar,
        "surface_2": raised,
        "well": well,
        "well_border": blend(well, ink, 0.17),
        "terminal": bg,
        "overlay": overlay,
        "hover": hover,
        "tab_on": selected,
        "fg_1": fg_1,
        "fg_2": fg_2,
        "fg_3": fg_3,
        "accent": accent,
        "accent_ink": readable(accent, ink, surfaces, 6.3),
        "ok": green,
        "ok_ink": readable(green, ink, surfaces, 5.5),
        "warn": yellow,
        "warn_ink": readable(yellow, ink, surfaces, 5.5),
        "danger": red,
        "danger_ink": readable(red, ink, surfaces, 5.5),
        "selection": selected,
        "border": blend(sidebar, ink, 0.15),
    }
    return {key: rgba_literal(color) for key, color in colors.items()} | {
        "shadow": rgba_literal(blend(BLACK, bg, 0.12), 92 if dark else 36),
    }


def render(themes):
    if Counter(theme["appearance"] for theme in themes) != {"dark": 27, "light": 14}:
        raise ValueError("expected 27 dark and 14 light Rex themes")
    ids = {theme["id"] for theme in themes}
    if len(ids) != 41 or not MONOCHROME <= ids:
        raise ValueError("wrong Rex IDs or monochrome themes")

    lines = [
        "//! Generated by scripts/import_rex_themes.py from the local Rex themes.json.",
        "//! Terminal values are copied from Rex source palettes. "
        "UI colors are derived independently.",
        'const std = @import("std");',
        'const registry = @import("theme_registry.zig");',
        'const importer = @import("imported_theme.zig");',
        "",
        "pub const Preset = struct {",
        "    id: []const u8,",
        "    appearance: registry.Appearance,",
        "    theme: importer.Theme,",
        "    tokens: registry.UiTokens,",
        "};",
        "",
        "pub const ids = blk: {",
        "    var keys: [presets.len][]const u8 = undefined;",
        "    for (presets, &keys) |preset, *key| key.* = preset.id;",
        "    break :blk keys;",
        "};",
        "",
        "const index_by_id = blk: {",
        "    var pairs: [ids.len]struct { []const u8, usize } = undefined;",
        "    for (ids, 0..) |id, index| pairs[index] = .{ id, index };",
        "    break :blk std.StaticStringMap(usize).initComptime(pairs);",
        "};",
        "",
        "pub fn get(id: []const u8) ?*const Preset {",
        "    const index = index_by_id.get(id) orelse return null;",
        "    return &presets[index];",
        "}",
        "",
        "const presets = [_]Preset{",
    ]

    for entry in themes:
        theme_id = entry["id"]
        if not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", theme_id):
            raise ValueError(f"invalid Rex theme ID {theme_id!r}")
        source = entry["source"]
        ansi = [rgb(color) for color in source["ansi"]]
        p3 = source["displayP3"]
        if len(ansi) != 16 or p3["ansi"].keys() != {str(i) for i in range(16)}:
            raise ValueError(f"{theme_id}: expected 16 sRGB and Display P3 ANSI colors")
        monochrome = theme_id in MONOCHROME
        if monochrome != (ansi[4] == ansi[6]):
            raise ValueError(f"{theme_id}: unexpected monochrome ANSI colors")
        if contrast(rgb(source["selectionForeground"]), rgb(source["selectionBackground"])) < 4.5:
            raise ValueError(f"{theme_id}: source terminal selection contrast below 4.5:1")
        lines.extend([
            "    .{",
            f"        .id = {json.dumps(theme_id)},",
            f"        .appearance = .{entry['appearance']},",
            "        .theme = .{",
            f"            .name = {json.dumps(entry['name'], ensure_ascii=False)},",
            *(
                f"            .{field} = {rgba_literal(rgb(source[key]))},"
                for key, field in TERMINAL_KEYS.items()
            ),
            *(["            .monochrome = true,"] if monochrome else []),
            "            .ansi = .{ " + ", ".join(rgba_literal(color) for color in ansi) + " },",
            "            .display_p3 = .{",
            *(
                f"                .{field} = {p3_literal(p3[key])},"
                for key, field in TERMINAL_KEYS.items()
            ),
            "                .ansi = .{",
            *(f"                    {p3_literal(p3['ansi'][str(index)])}," for index in range(16)),
            "                },",
            "            },",
            "        },",
            "        .tokens = .{",
            *(
                f"            .{field} = {value},"
                for field, value in ui_colors(source, entry["appearance"] == "dark").items()
            ),
            "        },",
            "    },",
        ])
    return "\n".join([*lines, "};", ""])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=SOURCE)
    parser.add_argument(
        "--check", action="store_true", help="verify committed data without writing it"
    )
    args = parser.parse_args()
    generated = render(json.loads(args.source.read_text(encoding="utf-8")))
    if args.check:
        if DESTINATION.read_text(encoding="utf-8") != generated:
            parser.exit(1, f"{DESTINATION} differs from the Rex source; rerun without --check\n")
    else:
        DESTINATION.write_text(generated, encoding="utf-8")

    # Validate the generated data against the production Zig solver, so future
    # interaction states are covered without a second copy of the UI policy.
    subprocess.run(
        ["zig", "build", "test-ui", "-j2", "-Dui-test-filter=app_theme"],
        cwd=ROOT,
        check=True,
    )


if __name__ == "__main__":
    main()
