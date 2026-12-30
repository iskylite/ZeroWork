//! Appearance font preparation using the host's existing registry. Resolving
//! does not publish settings or mutate any window. Use the returned family id,
//! size and weight with this same registry when painting the terminal.
const std = @import("std");
const builtin = @import("builtin");
const FontRegistry = @import("zenit_app").FontRegistry;

/// Suggested terminal families; bundled faces are process-local, other faces belong to the user.
/// Custom input also accepts families outside this list, including Nerd Fonts.
pub const families = [_][]const u8{
    "JetBrains Mono", "Menlo",          "Monaco",                  "SF Mono",       "Fira Code",
    "Cascadia Code",  "Cascadia Mono",  "Source Code Pro",         "IBM Plex Mono", "Iosevka",
    "Hack",           "Inconsolata",    "Ubuntu Mono",             "Roboto Mono",   "Victor Mono",
    "Maple Mono",     "Sarasa Mono SC", "JetBrainsMono Nerd Font", "MesloLGS NF",   "CommitMono",
};

/// Bundled fonts are registered from original resources before any window opens.
pub fn isBundled(family: []const u8) bool {
    for ([_][]const u8{ "JetBrains Mono", "Fira Code", "Source Code Pro" }) |name| {
        if (std.mem.eql(u8, family, name)) return true;
    }
    return false;
}

/// Additional installed monospace families, including user-installed Nerd Fonts.
/// Owns all names; callers may merge these with suggestions and free after copying.
pub const InstalledFamilies = struct {
    allocator: std.mem.Allocator,
    names: [][]u8,
    pub fn deinit(self: *InstalledFamilies) void {
        for (self.names) |name| self.allocator.free(name);
        self.allocator.free(self.names);
    }
};

pub fn installedMonospaceFamilies(allocator: std.mem.Allocator) !InstalledFamilies {
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |name| allocator.free(name);
        result.deinit(allocator);
    }
    if (builtin.os.tag == .macos) {
        const count = platform.coretext_family_count();
        if (count > 0) {
            const names = try allocator.alloc(?[*:0]u8, @intCast(count));
            defer allocator.free(names);
            @memset(names, null);
            const copied = platform.coretext_copy_family_names(names.ptr, count);
            defer for (names) |name| if (name) |text| platform.coretext_free_c_string(text);
            for (names[0..@intCast(@max(0, @min(copied, count)))]) |maybe_name| {
                const native = maybe_name orelse continue;
                const name = std.mem.span(native);
                if (name.len == 0 or name.len > family_name_capacity or !std.unicode.utf8ValidateSlice(name) or !isInstalled(name)) continue;
                var info: platform.FamilyInfo = undefined;
                if (platform.coretext_family_info(native, &info) != 0 or info.has_latin == 0 or info.is_symbolic != 0 or !hasMonospaceAscii(native)) continue;
                const owned = try allocator.dupe(u8, name);
                errdefer allocator.free(owned);
                try result.append(allocator, owned);
            }
        }
    }
    std.mem.sort([]u8, result.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    return .{ .allocator = allocator, .names = try result.toOwnedSlice(allocator) };
}

pub const NotesFontPreset = struct { value: []const u8, label: []const u8 };

pub const notes_font_presets = [_]NotesFontPreset{
    .{ .value = "system", .label = "系统默认（无衬线）" },
    .{ .value = "serif", .label = "衬线阅读" },
    .{ .value = "mono", .label = "等宽写作" },
};

pub const notes_suggested_families = [_][]const u8{
    "PingFang SC",    "Hiragino Sans GB", "Songti SC",    "Kaiti SC",
    "Inter",          "SF Pro Text",      "Helvetica Neue", "Avenir Next",
    "New York",       "Georgia",          "Palatino",     "Noto Sans SC",
    "Noto Serif SC",  "LXGW WenKai",      "Sarasa Gothic SC",
};

pub fn notesFontDisplayLabel(value: []const u8) []const u8 {
    for (notes_font_presets) |preset| {
        if (std.mem.eql(u8, preset.value, value)) return preset.label;
    }
    return value;
}

fn isValidNotesFontName(value: []const u8) bool {
    if (value.len == 0 or value.len > family_name_capacity) return false;
    if (std.mem.trim(u8, value, " \t\r\n").len == 0) return false;
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
        switch (byte) {
            '"', '\\', ';', '{', '}', '\n', '\r' => return false,
            else => {},
        }
    }
    return true;
}

/// Enumerates proportional and monospace installed text fonts for Notes prose.
/// Excludes hidden dot-prefixed system faces, symbolic fonts, and unsafe names.
pub fn installedTextFamilies(allocator: std.mem.Allocator) !InstalledFamilies {
    var result: std.ArrayList([]u8) = .empty;
    errdefer {
        for (result.items) |name| allocator.free(name);
        result.deinit(allocator);
    }
    if (builtin.os.tag == .macos) {
        const count = platform.coretext_family_count();
        if (count > 0) {
            const names = try allocator.alloc(?[*:0]u8, @intCast(count));
            defer allocator.free(names);
            @memset(names, null);
            const copied = platform.coretext_copy_family_names(names.ptr, count);
            defer for (names) |name| if (name) |text| platform.coretext_free_c_string(text);
            for (names[0..@intCast(@max(0, @min(copied, count)))]) |maybe_name| {
                const native = maybe_name orelse continue;
                const name = std.mem.span(native);
                if (name.len == 0 or name[0] == '.' or !isValidNotesFontName(name) or !isInstalled(name)) continue;
                var info: platform.FamilyInfo = undefined;
                if (platform.coretext_family_info(native, &info) != 0 or info.is_symbolic != 0 or info.can_render_name == 0) continue;
                const owned = try allocator.dupe(u8, name);
                errdefer allocator.free(owned);
                try result.append(allocator, owned);
            }
        }
    }
    std.mem.sort([]u8, result.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
    return .{ .allocator = allocator, .names = try result.toOwnedSlice(allocator) };
}

test "installedTextFamilies returns valid non-hidden text families" {
    var installed = try installedTextFamilies(std.testing.allocator);
    defer installed.deinit();
    if (builtin.os.tag == .macos) {
        try std.testing.expect(installed.names.len > 0);
    }
    for (installed.names) |name| {
        try std.testing.expect(name.len > 0 and name[0] != '.');
        try std.testing.expect(isValidNotesFontName(name));
    }
}

/// Terminal cells need equal printable ASCII advances. Nerd Font patching and
/// some coding fonts omit the native monospace trait; measure the actual face
/// instead of treating that metadata flag as the source of truth.
fn hasMonospaceAscii(family: [*:0]const u8) bool {
    const name = platform.CFStringCreateWithCString(null, family, platform.utf8) orelse return false;
    defer platform.CFRelease(name);
    const font = platform.CTFontCreateWithName(name, 24, null) orelse return false;
    defer platform.CFRelease(font);
    var characters: [95]u16 = undefined;
    for (&characters, 0..) |*character, i| character.* = @intCast(0x20 + i);
    var glyphs: [95]u16 = undefined;
    if (platform.CTFontGetGlyphsForCharacters(font, &characters, &glyphs, glyphs.len) == 0) return false;
    var advances: [95]platform.Size = undefined;
    _ = platform.CTFontGetAdvancesForGlyphs(font, 0, &glyphs, &advances, glyphs.len);
    const width = advances[0].width;
    if (!std.math.isFinite(width) or width <= 0) return false;
    for (advances) |advance| {
        if (!std.math.isFinite(advance.width) or @abs(advance.width - width) > 0.01) return false;
    }
    return true;
}

pub fn isInstalled(family: []const u8) bool {
    if (builtin.os.tag != .macos or family.len == 0 or family.len > family_name_capacity or
        std.mem.indexOfScalar(u8, family, 0) != null) return false;
    var buffer: [family_name_capacity + 1]u8 = undefined;
    @memcpy(buffer[0..family.len], family);
    buffer[family.len] = 0;
    return platform.coretext_family_exists(@ptrCast(&buffer)) != 0;
}

pub const Weight = @import("font_weight.zig").Weight;
pub const parseWeight = @import("font_weight.zig").parse;
pub const WeightRange = struct { min: u16, max: u16, default: u16 };

pub const SupportedWeights = struct {
    values: [9]Weight = undefined,
    len: usize = 0,
    variable: ?WeightRange = null,

    pub fn slice(self: *const SupportedWeights) []const Weight {
        return self.values[0..self.len];
    }

    pub fn contains(self: *const SupportedWeights, name: []const u8) bool {
        const value = parseWeight(name) orelse return false;
        if (self.variable) |range| return @backingInt(value) >= range.min and @backingInt(value) <= range.max;
        for (self.slice()) |weight| if (weight == value) return true;
        return false;
    }
};

/// Offer only weights understood by the current config and present in the
/// native family. Missing families use the same explicit fallback as resolve.
pub fn supportedWeights(family: []const u8) SupportedWeights {
    var result: SupportedWeights = .{};
    if (builtin.os.tag != .macos) return result;
    const selected = if (isInstalled(family)) family else fallback_family;
    var name: [family_name_capacity + 1]u8 = undefined;
    @memcpy(name[0..selected.len], selected);
    name[selected.len] = 0;
    var minimum: c_int = 0;
    var maximum: c_int = 0;
    var default: c_int = 0;
    if (platform.coretext_font_weight_range(@ptrCast(&name), &minimum, &maximum, &default) != 0 and minimum >= 1 and maximum <= 1000 and minimum < maximum) {
        result.variable = .{ .min = @intCast(minimum), .max = @intCast(maximum), .default = @intCast(std.math.clamp(default, minimum, maximum)) };
        return result;
    }
    var available: [16]c_int = undefined;
    const count = platform.coretext_family_weights(@ptrCast(&name), &available, available.len);
    if (count <= 0 or count > available.len) return result;
    for ([_]Weight{ .thin, .extra_light, .light, .regular, .medium, .semibold, .bold, .extra_bold, .black }) |weight| {
        for (available[0..@intCast(count)]) |value| {
            if (value != @backingInt(weight)) continue;
            result.values[result.len] = weight;
            result.len += 1;
            break;
        }
    }
    return result;
}

pub fn problemMessage(problem: anyerror) []const u8 {
    return switch (problem) {
        error.UnsupportedWeight => "当前字体不支持所选字重，请选择其他字重。",
        error.InvalidWeight => "字重无效，请重新选择。",
        error.InvalidFamily => "字体名称无效，请输入不超过 64 个 UTF-8 字节且不含控制字符的名称。",
        error.InvalidSize => "字体大小无效，请输入 8–48 的整数。",
        error.FontUnavailable => "无法加载字体，请选择其他字体后重试。",
        error.InvalidMetrics => "无法读取有效的字体尺寸，请选择其他字体。",
        error.OutOfMemory => "内存不足，无法加载字体，请稍后重试。",
        else => "字体设置验证失败，请重新选择字体或字重。",
    };
}

/// Letter spacing adjusts the logical cell advance before physical-pixel snapping.
pub fn cellAdvance(measured: f32, letter_spacing: f32) f32 {
    return measured + letter_spacing;
}

pub const FallbackReason = enum { family_not_installed };

pub const Request = struct {
    family: []const u8,
    size: f32,
    weight: []const u8 = "regular",
};

/// Strings are owned by this value; the face remains owned by the supplied
/// FontRegistry. Metrics are logical pixels from that exact, verified face.
pub const Resolved = struct {
    requested_family: []u8,
    requested_size: f32,
    requested_weight: Weight,
    actual_family: []u8,
    actual_weight: Weight,
    family_id: u16,
    cell_width: f32,
    ascent: f32,
    descent: f32,
    fallback_reason: ?FallbackReason,

    pub fn deinit(self: *Resolved, allocator: std.mem.Allocator) void {
        allocator.free(self.requested_family);
        allocator.free(self.actual_family);
        self.* = undefined;
    }
};

pub const ResolveError = std.mem.Allocator.Error || error{
    InvalidFamily,
    InvalidSize,
    InvalidWeight,
    UnsupportedWeight,
    FontUnavailable,
    InvalidMetrics,
};

const fallback_family = "Menlo";
// FontRegistry.intern currently stores at most 64 UTF-8 bytes. Refuse a name
// it would truncate rather than report that a different family was selected.
const family_name_capacity = 64;

test "suggested font families report native installation and keep stable valid identities" {
    for (families, 0..) |family, i| {
        try std.testing.expect(family.len > 0 and family.len <= family_name_capacity);
        try std.testing.expect(std.unicode.utf8ValidateSlice(family));
        for (families[0..i]) |previous| try std.testing.expect(!std.mem.eql(u8, family, previous));
    }
    try std.testing.expect(!isInstalled(""));
    try std.testing.expect(!isInstalled("missing zeroWork terminal family"));
    try std.testing.expect(!isInstalled("Menlo\x00Other"));
    if (builtin.os.tag == .macos) {
        try std.testing.expect(isInstalled("Menlo"));
        try std.testing.expect(isInstalled("Monaco"));
    }
}

/// Validates before looking up a face. An absent family uses explicit Menlo
/// fallback without overwriting the requested family. A weight absent from the
/// selected family, or one CoreText actually substituted, is a typed error.
/// Main/controller thread only, like the supplied FontRegistry.
pub fn resolve(allocator: std.mem.Allocator, registry: *FontRegistry, request: Request) ResolveError!Resolved {
    if (request.family.len == 0 or request.family.len > family_name_capacity or
        std.mem.trim(u8, request.family, " \t\r\n").len == 0 or
        !std.unicode.utf8ValidateSlice(request.family)) return error.InvalidFamily;
    for (request.family) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidFamily;
    if (!std.math.isFinite(request.size) or request.size < 8 or request.size > 48) return error.InvalidSize;
    const weight = parseWeight(request.weight) orelse return error.InvalidWeight;
    if (builtin.os.tag != .macos or registry.font_system == null) return error.FontUnavailable;

    const requested_z = try allocator.dupeSentinel(u8, request.family, 0);
    defer allocator.free(requested_z);
    const missing = platform.coretext_family_exists(requested_z.ptr) == 0;
    const selected: [:0]const u8 = if (missing) fallback_family else requested_z;
    if (missing and platform.coretext_family_exists(selected.ptr) == 0) return error.FontUnavailable;

    // This is the same native family service used by text.font_catalog. Checking
    // it first prevents CoreText's silent Menlo Light / Monaco Bold downgrade.
    const supported = supportedWeights(selected);
    if (supported.variable == null and supported.len == 0) return error.FontUnavailable;
    if (!supported.contains(request.weight)) return error.UnsupportedWeight;

    const family_id = try registry.intern(selected);
    const font = registry.resolve(family_id, request.size, @backingInt(weight), false) orelse return error.FontUnavailable;
    // Font.weight contains the requested number. Query the actual native face
    // instead; no second font system, face creation, or debug-name parsing.
    const actual_family = try nativeFamily(allocator, font.ct_font);
    errdefer allocator.free(actual_family);
    if (!std.mem.eql(u8, actual_family, selected)) return error.FontUnavailable;
    const actual_weight = try nativeWeight(font.ct_font);
    if (actual_weight != weight) return error.UnsupportedWeight;

    const width = font.measureWidth("M");
    const ascent = font.getAscent();
    const descent = font.getDescent();
    if (!std.math.isFinite(width) or width <= 0 or !std.math.isFinite(ascent) or ascent <= 0 or
        !std.math.isFinite(descent) or descent < 0) return error.InvalidMetrics;
    const requested_family = try allocator.dupe(u8, request.family);
    return .{
        .requested_family = requested_family,
        .requested_size = request.size,
        .requested_weight = weight,
        .actual_family = actual_family,
        .actual_weight = actual_weight,
        .family_id = @backingInt(family_id),
        .cell_width = width,
        .ascent = ascent,
        .descent = descent,
        .fallback_reason = if (missing) .family_not_installed else null,
    };
}

fn nativeFamily(allocator: std.mem.Allocator, font: *anyopaque) ResolveError![]u8 {
    const family = platform.CTFontCopyFamilyName(font) orelse return error.FontUnavailable;
    defer platform.CFRelease(family);
    const maximum = platform.CFStringGetMaximumSizeForEncoding(platform.CFStringGetLength(family), platform.utf8);
    if (maximum < 0 or maximum == std.math.maxInt(isize)) return error.FontUnavailable;
    const buffer = try allocator.alloc(u8, @as(usize, @intCast(maximum)) + 1);
    defer allocator.free(buffer);
    if (platform.CFStringGetCString(family, buffer.ptr, @intCast(buffer.len), platform.utf8) == 0) return error.FontUnavailable;
    const length = std.mem.indexOfScalar(u8, buffer, 0) orelse return error.FontUnavailable;
    if (length == 0) return error.FontUnavailable;
    return allocator.dupe(u8, buffer[0..length]);
}

fn nativeWeight(font: *anyopaque) ResolveError!Weight {
    const variable = platform.coretext_font_weight_value(font);
    if (std.math.isFinite(variable) and variable >= 0.5 and variable < 1000.5) {
        // Legacy GX fonts quantize native coordinates. Compare the readback
        // at the control's integer precision, then verify it against the request.
        return @fromBackingInt(@as(u16, @intFromFloat(@round(variable))));
    }
    const traits = platform.CTFontCopyTraits(font) orelse return error.FontUnavailable;
    defer platform.CFRelease(traits);
    const number = platform.CFDictionaryGetValue(traits, platform.kCTFontWeightTrait) orelse return error.FontUnavailable;
    var native: f64 = undefined;
    if (platform.CFNumberGetValue(number, platform.number_double, &native) == 0 or !std.math.isFinite(native)) return error.FontUnavailable;
    // Match the existing font_catalog/CoreText bridge's CSS trait anchors. Read
    // the real trait, then reject a substituted tier; never echo Font.weight.
    const anchors = [_]struct { native: f64, css: u16 }{
        .{ .native = -0.80, .css = 100 }, .{ .native = -0.60, .css = 200 },
        .{ .native = -0.40, .css = 300 }, .{ .native = 0.00, .css = 400 },
        .{ .native = 0.23, .css = 500 },  .{ .native = 0.30, .css = 600 },
        .{ .native = 0.40, .css = 700 },  .{ .native = 0.56, .css = 800 },
        .{ .native = 0.62, .css = 900 },
    };
    var best: u16 = 0;
    var distance = std.math.inf(f64);
    for (anchors) |anchor| {
        const next = @abs(native - anchor.native);
        if (next < distance) {
            best = anchor.css;
            distance = next;
        }
    }
    return @fromBackingInt(best);
}

// Read-only CoreText/CoreFoundation metadata on the FontRegistry-owned native
// face. Declarations follow the current macOS SDK headers. The family helpers
// are the existing Zenit CoreText bridge used by its public font_catalog.
const platform = struct {
    const utf8: u32 = 0x08000100; // kCFStringEncodingUTF8
    const number_double: c_int = 13; // kCFNumberDoubleType
    const FamilyInfo = extern struct {
        is_symbolic: c_int,
        can_render_name: c_int,
        is_variable: c_int,
        face_count: c_int,
        classification: c_int,
        has_latin: c_int,
        lang: [16]u8,
    };
    const Size = extern struct { width: f64, height: f64 };
    extern "CoreFoundation" fn CFStringCreateWithCString(allocator: ?*const anyopaque, text: [*:0]const u8, encoding: u32) ?*const anyopaque;
    extern "CoreText" fn CTFontCreateWithName(name: *const anyopaque, size: f64, matrix: ?*const anyopaque) ?*const anyopaque;
    extern "CoreText" fn CTFontGetGlyphsForCharacters(font: *const anyopaque, characters: [*]const u16, glyphs: [*]u16, count: isize) u8;
    extern "CoreText" fn CTFontGetAdvancesForGlyphs(font: *const anyopaque, orientation: u32, glyphs: [*]const u16, advances: [*]Size, count: isize) f64;
    const CoreTextShapedGlyph = extern struct {
        glyph_id: u32,
        cluster: u32,
        x_advance: f32,
        y_advance: f32,
        x_offset: f32,
        y_offset: f32,
        is_synthetic_italic: u32,
        is_fallback_font: u32,
        fallback_font_ref: ?*anyopaque,
    };
    extern fn coretext_shape_text(
        font_ptr: *anyopaque,
        text: [*]const u8,
        text_len: c_uint,
        out_glyphs: *?[*]CoreTextShapedGlyph,
        out_count: *c_uint,
        synthetic_italic: c_int,
        ligatures: c_int,
    ) c_int;
    extern fn coretext_free_shaped_glyphs(glyphs: ?[*]CoreTextShapedGlyph, count: c_uint) void;
    extern fn coretext_family_count() c_int;
    extern fn coretext_copy_family_names(out: [*]?[*:0]u8, capacity: c_int) c_int;
    extern fn coretext_family_info(family: [*:0]const u8, out: *FamilyInfo) c_int;
    extern fn coretext_free_c_string(text: [*:0]u8) void;
    extern fn coretext_family_exists(family: [*:0]const u8) c_int;
    extern fn coretext_family_weights(family: [*:0]const u8, out: [*]c_int, capacity: c_int) c_int;
    extern fn coretext_font_weight_range(family: [*:0]const u8, minimum: *c_int, maximum: *c_int, default: *c_int) c_int;
    extern fn coretext_font_weight_value(font: *anyopaque) f64;
    extern "CoreText" fn CTFontCopyFamilyName(font: *const anyopaque) ?*const anyopaque;
    extern "CoreText" fn CTFontCopyTraits(font: *const anyopaque) ?*const anyopaque;
    extern "CoreText" const kCTFontWeightTrait: *const anyopaque;
    extern "CoreFoundation" fn CFStringGetLength(string: *const anyopaque) isize;
    extern "CoreFoundation" fn CFStringGetMaximumSizeForEncoding(length: isize, encoding: u32) isize;
    extern "CoreFoundation" fn CFStringGetCString(string: *const anyopaque, buffer: [*]u8, capacity: isize, encoding: u32) u8;
    extern "CoreFoundation" fn CFDictionaryGetValue(dictionary: *const anyopaque, key: *const anyopaque) ?*const anyopaque;
    extern "CoreFoundation" fn CFNumberGetValue(number: *const anyopaque, kind: c_int, value: *f64) u8;
    extern "CoreFoundation" fn CFRelease(value: *const anyopaque) void;
};

const FontSystem = @typeInfo(@typeInfo(@TypeOf(@as(FontRegistry, undefined).font_system)).optional.child).pointer.child;

test "appearance font rejects invalid requests before resolving a face" {
    var registry = FontRegistry.init(std.testing.allocator);
    defer registry.deinit();
    for ([_]f32{ 7, 49, std.math.nan(f32), std.math.inf(f32) }) |size| {
        try std.testing.expectError(error.InvalidSize, resolve(std.testing.allocator, &registry, .{ .family = "Menlo", .size = size }));
    }
    for ([_][]const u8{ "", "   ", "Menlo\x00Other", "bad\xff" }) |family| {
        try std.testing.expectError(error.InvalidFamily, resolve(std.testing.allocator, &registry, .{ .family = family, .size = 14 }));
    }
    try std.testing.expectError(error.InvalidWeight, resolve(std.testing.allocator, &registry, .{ .family = "Menlo", .size = 14, .weight = "invalid" }));
    try std.testing.expectError(error.FontUnavailable, resolve(std.testing.allocator, &registry, .{ .family = "Menlo", .size = 14 }));
}

test "appearance font Menlo uses the same registry face for actual metrics and weight" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var system = try FontSystem.init(std.testing.allocator, std.testing.io);
    defer system.deinit();
    var registry = FontRegistry.init(std.testing.allocator);
    defer registry.deinit();
    registry.setFontSystem(&system);
    for ([_]f32{ 8, 14, 48 }) |size| {
        for ([_][]const u8{ "regular", "bold" }) |weight| {
            var value = try resolve(std.testing.allocator, &registry, .{ .family = "Menlo", .size = size, .weight = weight });
            defer value.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("Menlo", value.actual_family);
            try std.testing.expectEqual(std.meta.stringToEnum(Weight, weight).?, value.actual_weight);
            try std.testing.expect(value.fallback_reason == null);
            const face = registry.resolve(@fromBackingInt(value.family_id), size, @backingInt(value.actual_weight), false).?;
            try std.testing.expectEqual(face.measureWidth("M"), value.cell_width);
            try std.testing.expectEqual(face.getAscent(), value.ascent);
            try std.testing.expectEqual(face.getDescent(), value.descent);
        }
    }
    try std.testing.expectError(error.UnsupportedWeight, resolve(std.testing.allocator, &registry, .{ .family = "Menlo", .size = 14, .weight = "light" }));
    try std.testing.expectError(error.UnsupportedWeight, resolve(std.testing.allocator, &registry, .{ .family = "Menlo", .size = 14, .weight = "medium" }));
}

test "appearance font Monaco regular resolves and unsupported bold is explicit" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var system = try FontSystem.init(std.testing.allocator, std.testing.io);
    defer system.deinit();
    var registry = FontRegistry.init(std.testing.allocator);
    defer registry.deinit();
    registry.setFontSystem(&system);
    var value = try resolve(std.testing.allocator, &registry, .{ .family = "Monaco", .size = 18 });
    defer value.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Monaco", value.requested_family);
    try std.testing.expectEqualStrings("Monaco", value.actual_family);
    try std.testing.expectEqual(Weight.regular, value.actual_weight);
    try std.testing.expect(value.fallback_reason == null);
    try std.testing.expect(value.cell_width > 0 and value.ascent > 0 and value.descent >= 0);
    try std.testing.expectError(error.UnsupportedWeight, resolve(std.testing.allocator, &registry, .{ .family = "Monaco", .size = 18, .weight = "bold" }));
}

test "appearance font italic stays in requested family and shapes with synthetic skew when no italic face exists" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var system = try FontSystem.init(std.testing.allocator, std.testing.io);
    defer system.deinit();
    var registry = FontRegistry.init(std.testing.allocator);
    defer registry.deinit();
    registry.setFontSystem(&system);

    const monaco_id = try registry.intern("Monaco");
    const monaco_italic = registry.resolve(monaco_id, 14, 400, true) orelse return error.FontUnavailable;
    const monaco_family = try nativeFamily(std.testing.allocator, monaco_italic.ct_font);
    defer std.testing.allocator.free(monaco_family);
    try std.testing.expectEqualStrings("Monaco", monaco_family);

    var monaco_glyphs: ?[*]platform.CoreTextShapedGlyph = null;
    var monaco_count: c_uint = 0;
    try std.testing.expectEqual(@as(c_int, 0), platform.coretext_shape_text(monaco_italic.ct_font, "abc", 3, &monaco_glyphs, &monaco_count, 1, -1));
    defer platform.coretext_free_shaped_glyphs(monaco_glyphs, monaco_count);
    try std.testing.expectEqual(@as(c_uint, 3), monaco_count);
    for (monaco_glyphs.?[0..monaco_count]) |g| {
        try std.testing.expectEqual(@as(u32, 1), g.is_synthetic_italic);
        try std.testing.expectEqual(@as(u32, 0), g.is_fallback_font);
    }

    const menlo_id = try registry.intern("Menlo");
    const menlo_italic = registry.resolve(menlo_id, 14, 400, true) orelse return error.FontUnavailable;
    var menlo_glyphs: ?[*]platform.CoreTextShapedGlyph = null;
    var menlo_count: c_uint = 0;
    try std.testing.expectEqual(@as(c_int, 0), platform.coretext_shape_text(menlo_italic.ct_font, "abc", 3, &menlo_glyphs, &menlo_count, 1, -1));
    defer platform.coretext_free_shaped_glyphs(menlo_glyphs, menlo_count);
    try std.testing.expectEqual(@as(c_uint, 3), menlo_count);
    for (menlo_glyphs.?[0..menlo_count]) |g| {
        try std.testing.expectEqual(@as(u32, 0), g.is_synthetic_italic);
    }
}

test "appearance font missing family preserves request and reports actual fallback" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var system = try FontSystem.init(std.testing.allocator, std.testing.io);
    defer system.deinit();
    var registry = FontRegistry.init(std.testing.allocator);
    defer registry.deinit();
    registry.setFontSystem(&system);
    const missing = "ZeroWorkDefinitelyUninstalledFont_20261018";
    var value = try resolve(std.testing.allocator, &registry, .{ .family = missing, .size = 14 });
    defer value.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(missing, value.requested_family);
    try std.testing.expectEqualStrings("Menlo", value.actual_family);
    try std.testing.expectEqual(Weight.regular, value.actual_weight);
    try std.testing.expectEqual(FallbackReason.family_not_installed, value.fallback_reason.?);
    const same_face = registry.resolve(try registry.intern("Menlo"), 14, 400, false).?;
    try std.testing.expectEqual(same_face.measureWidth("M"), value.cell_width);
}

test "installed monospace catalog keeps real native families and owned sorted names" {
    var installed = try installedMonospaceFamilies(std.testing.allocator);
    defer installed.deinit();
    var found_menlo = false;
    for (installed.names, 0..) |name, i| {
        try std.testing.expect(isInstalled(name));
        if (i > 0) try std.testing.expect(!std.ascii.lessThanIgnoreCase(name, installed.names[i - 1]));
        found_menlo = found_menlo or std.mem.eql(u8, name, "Menlo");
    }
    if (builtin.os.tag == .macos) try std.testing.expect(found_menlo);
}

test "terminal font catalog measures ASCII widths without requiring the monospace metadata flag" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try std.testing.expect(hasMonospaceAscii("Menlo"));
    try std.testing.expect(!hasMonospaceAscii("Helvetica Neue"));
    var installed = try installedMonospaceFamilies(std.testing.allocator);
    defer installed.deinit();
    for ([_][:0]const u8{ "Comic Code Ligatures", "FiraCode Nerd Font", "JetBrainsMono Nerd Font", "OperatorMono Nerd Font", "Maple Mono NF", "Operator Mono" }) |family| {
        if (!isInstalled(family)) continue;
        try std.testing.expect(hasMonospaceAscii(family));
        var found = false;
        for (installed.names) |name| found = found or std.mem.eql(u8, name, family);
        try std.testing.expect(found);
    }
    for (installed.names) |name| {
        const native = try std.testing.allocator.dupeSentinel(u8, name, 0);
        defer std.testing.allocator.free(native);
        try std.testing.expect(hasMonospaceAscii(native));
    }
}
