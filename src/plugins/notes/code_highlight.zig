//! Bounded syntax ink for a physical code line. No shell, file/network access,
//! mutation, allocations, external grammars, or interpretation of fence text.
//! Byte spans refer to the supplied line, never to a rewritten UTF-8 string.
const std = @import("std");

pub const max_line_bytes = 16 * 1024;
pub const max_line_tokens = 256;
pub const max_context_lines = 64;
pub const max_context_bytes = 24 * 1024;

pub const Kind = enum { keyword, string, number, comment, literal };
pub const Token = struct { start: usize, end: usize, kind: Kind };
pub const Language = enum {
    zig,
    c,
    cpp,
    go,
    rust,
    python,
    shell,
    javascript,
    typescript,
    json,
    sql,
};

pub fn languageOf(info: []const u8) ?Language {
    const leading = std.mem.trimStart(u8, info[0..@min(info.len, 26)], " \t");
    if (leading.len == 0) return null;
    const skip = @min(info.len, 26) - leading.len;
    var raw = info[skip..];
    if (std.mem.startsWith(u8, raw, "{.")) raw = raw[2..];
    const n = std.mem.indexOfAny(u8, raw[0..@min(raw.len, 25)], " \t\r\n}") orelse raw.len;
    if (n == 0 or n > 24) return null;
    var lower: [24]u8 = undefined;
    const name = std.ascii.lowerString(lower[0..n], raw[0..n]);
    return aliases.get(name);
}

const aliases = std.StaticStringMap(Language).initComptime(.{
    .{ "zig", .zig },
    .{ "c", .c },
    .{ "h", .c },
    .{ "cpp", .cpp },
    .{ "c++", .cpp },
    .{ "cc", .cpp },
    .{ "cxx", .cpp },
    .{ "go", .go },
    .{ "golang", .go },
    .{ "rust", .rust },
    .{ "rs", .rust },
    .{ "python", .python },
    .{ "python3", .python },
    .{ "py", .python },
    .{ "sh", .shell },
    .{ "shell", .shell },
    .{ "bash", .shell },
    .{ "zsh", .shell },
    .{ "js", .javascript },
    .{ "javascript", .javascript },
    .{ "mjs", .javascript },
    .{ "cjs", .javascript },
    .{ "ts", .typescript },
    .{ "typescript", .typescript },
    .{ "mts", .typescript },
    .{ "json", .json },
    .{ "sql", .sql },
});

const Quote = struct {
    byte: u8,
    width: u2 = 1,
    ending_hashes: u8 = 0,
    escape_backslash: bool = true,
    escape_doubled: bool = false,
    carry: bool = false,
};

pub const State = union(enum) { normal, block_comment: u8, quote: Quote };
pub const Result = struct { count: usize, next: State };
pub const ScanError = error{ LineTooLong, InvalidUtf8, TokenLimit, UnsupportedConstruct };

/// `out == null` tracks only quote/comment state for a bounded prefix. A
/// caller should discard any partial ink on error and present the raw line.
/// The output range is at most `min(out.len, max_line_tokens)` entries.
pub fn scan(line: []const u8, lang: Language, before: State, out: ?[]Token) ScanError!Result {
    if (line.len > max_line_bytes) return error.LineTooLong;
    if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidUtf8;
    var state = before;
    if (before == .block_comment and (before.block_comment == 0 or before.block_comment > 32)) return error.UnsupportedConstruct;
    if (line.len == 0 and before == .quote and !before.quote.carry) state = .normal;
    var i: usize = 0;
    var count: usize = 0;
    while (i < line.len) {
        const start = i;
        switch (state) {
            .block_comment => |initial| {
                var depth = initial;
                i = try blockEnd(line, i, lang == .rust, &depth);
                state = if (depth == 0) .normal else .{ .block_comment = depth };
                try emit(out, &count, start, i, .comment);
                continue;
            },
            .quote => |quote| {
                if (quoteEnd(line, i, quote)) |end| {
                    i = end;
                    state = .normal;
                } else {
                    i = line.len;
                    if (!quote.carry and !escapedLineEnd(line)) state = .normal;
                }
                try emit(out, &count, start, i, .string);
                continue;
            },
            .normal => {},
        }
        const byte = line[i];
        const rest = line[i..];
        if (std.ascii.isWhitespace(byte)) {
            i += 1;
            continue;
        }
        if (lineComment(lang, line, i)) {
            try emit(out, &count, start, line.len, .comment);
            break;
        }
        if (supportsBlockComments(lang) and std.mem.startsWith(u8, rest, "/*")) {
            var depth: u8 = 1;
            i = try blockEnd(line, i + 2, lang == .rust, &depth);
            if (depth != 0) state = .{ .block_comment = depth };
            try emit(out, &count, start, i, .comment);
            continue;
        }
        if (lang == .zig and std.mem.startsWith(u8, rest, "\\\\") and std.mem.trim(u8, line[0..i], " \t").len == 0) {
            try emit(out, &count, start, line.len, .string);
            break;
        }
        // C++ custom raw delimiters and shell heredocs need syntax beyond this
        // bounded lexer. Never color subsequent code from a guessed state.
        if ((lang == .cpp and std.mem.startsWith(u8, rest, "R\"")) or
            (lang == .shell and std.mem.startsWith(u8, rest, "<<") and !std.mem.startsWith(u8, rest, "<<<"))) return error.UnsupportedConstruct;
        if (quoteStart(lang, rest)) |opening| {
            if (quoteEnd(line, i + opening.bytes, opening.quote)) |end| {
                i = end;
            } else {
                i = line.len;
                if (opening.quote.carry or escapedLineEnd(line)) state = .{ .quote = opening.quote };
            }
            try emit(out, &count, start, i, .string);
            continue;
        }
        if (std.ascii.isDigit(byte) or (lang == .json and byte == '-' and rest.len > 1 and std.ascii.isDigit(rest[1]))) {
            i += numberEnd(rest, lang);
            try emit(out, &count, start, i, .number);
            continue;
        }
        if (isIdentifierStart(byte)) {
            i += 1;
            while (i < line.len and (isIdentifierStart(line[i]) or std.ascii.isDigit(line[i]))) i += 1;
            if (out != null) if (classifyWord(lang, line[start..i])) |kind| try emit(out, &count, start, i, kind);
            continue;
        }
        i += 1;
    }
    return .{ .count = count, .next = state };
}

fn emit(out: ?[]Token, count: *usize, start: usize, end: usize, kind: Kind) ScanError!void {
    const tokens = out orelse return;
    if (start == end) return;
    if (count.* >= @min(tokens.len, max_line_tokens)) return error.TokenLimit;
    tokens[count.*] = .{ .start = start, .end = end, .kind = kind };
    count.* += 1;
}

fn isIdentifierStart(byte: u8) bool {
    // Keep an ASCII keyword within a Unicode identifier unstyled.
    return std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$' or byte >= 0x80;
}

fn lineComment(lang: Language, line: []const u8, index: usize) bool {
    const rest = line[index..];
    return switch (lang) {
        .python => rest[0] == '#',
        .shell => rest[0] == '#' and (index == 0 or std.ascii.isWhitespace(line[index - 1]) or std.mem.indexOfScalar(u8, ";|&()", line[index - 1]) != null),
        .sql => std.mem.startsWith(u8, rest, "--"),
        .json => false,
        else => std.mem.startsWith(u8, rest, "//"),
    };
}

fn supportsBlockComments(lang: Language) bool {
    return switch (lang) {
        .c, .cpp, .go, .rust, .javascript, .typescript, .sql => true,
        else => false,
    };
}

fn blockEnd(line: []const u8, start: usize, nested: bool, depth: *u8) ScanError!usize {
    var i = start;
    while (i + 1 < line.len) : (i += 1) {
        if (line[i] == '*' and line[i + 1] == '/') {
            depth.* -= 1;
            if (depth.* == 0) return i + 2;
            i += 1;
        } else if (nested and line[i] == '/' and line[i + 1] == '*') {
            if (depth.* == 32) return error.UnsupportedConstruct;
            depth.* += 1;
            i += 1;
        }
    }
    return line.len;
}

const Opening = struct { bytes: usize, quote: Quote };

fn quoteStart(lang: Language, text: []const u8) ?Opening {
    const byte = text[0];
    if (lang == .rust and byte == 'r') {
        var i: usize = 1;
        while (i < text.len and text[i] == '#' and i < 33) i += 1;
        if (i < text.len and text[i] == '"') return .{ .bytes = i + 1, .quote = .{ .byte = '"', .ending_hashes = @intCast(i - 1), .escape_backslash = false, .carry = true } };
    }
    if (byte == '`') {
        return switch (lang) {
            .go => .{ .bytes = 1, .quote = .{ .byte = byte, .escape_backslash = false, .carry = true } },
            .javascript, .typescript, .shell => .{ .bytes = 1, .quote = .{ .byte = byte, .carry = true } },
            else => null,
        };
    }
    if (byte != '"' and (byte != '\'' or lang == .json)) return null;
    if (lang == .rust and byte == '\'') {
        // Rust lifetimes are unquoted identifiers. Only treat a single
        // scalar or backslash escape followed by a quote as a char literal.
        if (text.len < 3) return null;
        if (text[1] != '\\') {
            const scalar_size = std.unicode.utf8ByteSequenceLength(text[1]) catch return null;
            if (1 + @as(usize, scalar_size) >= text.len or text[1 + @as(usize, scalar_size)] != '\'') return null;
        }
    }
    if (lang == .python and text.len >= 3 and text[1] == byte and text[2] == byte) return .{ .bytes = 3, .quote = .{ .byte = byte, .width = 3, .carry = true } };
    return .{ .bytes = 1, .quote = .{
        .byte = byte,
        .escape_backslash = lang != .sql and !(lang == .shell and byte == '\''),
        .escape_doubled = lang == .sql,
        .carry = lang == .sql or lang == .shell,
    } };
}

fn quoteEnd(line: []const u8, start: usize, quote: Quote) ?usize {
    var i = start;
    while (i < line.len) : (i += 1) {
        if (quote.escape_backslash and line[i] == '\\') {
            if (i + 1 < line.len) i += 1;
            continue;
        }
        const width = @as(usize, quote.width);
        const total = width + quote.ending_hashes;
        if (i + total > line.len or line[i] != quote.byte) continue;
        if (!std.mem.allEqual(u8, line[i..][0..width], quote.byte)) continue;
        if (!std.mem.allEqual(u8, line[i + width ..][0..quote.ending_hashes], '#')) continue;
        if (quote.escape_doubled and i + 1 < line.len and line[i + 1] == quote.byte) {
            i += 1;
            continue;
        }
        return i + total;
    }
    return null;
}

fn escapedLineEnd(line: []const u8) bool {
    var end = line.len;
    var odd = false;
    while (end > 0 and line[end - 1] == '\\') : (end -= 1) odd = !odd;
    return odd;
}

fn numberEnd(line: []const u8, lang: Language) usize {
    var i: usize = if (line[0] == '-') 1 else 0;
    const separators = lang != .json and lang != .sql;
    if (separators and i + 2 < line.len and line[i] == '0') {
        const radix: u8 = switch (std.ascii.toLower(line[i + 1])) {
            'b' => 2,
            'o' => 8,
            'x' => 16,
            else => 0,
        };
        if (radix != 0 and digitFor(line[i + 2], radix)) {
            i += 3;
            while (i < line.len and (digitFor(line[i], radix) or line[i] == '_')) i += 1;
            return i;
        }
    }
    i += 1;
    while (i < line.len and (std.ascii.isDigit(line[i]) or (separators and line[i] == '_'))) i += 1;
    if (i + 1 < line.len and line[i] == '.' and std.ascii.isDigit(line[i + 1])) {
        i += 2;
        while (i < line.len and (std.ascii.isDigit(line[i]) or (separators and line[i] == '_'))) i += 1;
    }
    if (i + 1 < line.len and std.ascii.toLower(line[i]) == 'e') {
        var exponent = i + 1;
        if (line[exponent] == '-' or line[exponent] == '+') exponent += 1;
        if (exponent < line.len and std.ascii.isDigit(line[exponent])) {
            i = exponent + 1;
            while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
        }
    }
    return i;
}

fn digitFor(byte: u8, radix: u8) bool {
    const lower = std.ascii.toLower(byte);
    return if (std.ascii.isDigit(lower)) lower - '0' < radix else lower >= 'a' and lower <= 'f' and lower - 'a' + 10 < radix;
}

fn wordIn(word: []const u8, table: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, table, ' ');
    while (words.next()) |candidate| if (std.mem.eql(u8, candidate, word)) return true;
    return false;
}

const KeywordSet = struct { keywords: []const u8 = "", literals: []const u8 = "" };
const javascript_keywords = "async await break case catch class const continue debugger default delete do else export extends finally for function if import in instanceof let new of return static super switch this throw try typeof var void while with yield";
const js_literals = "false null true undefined NaN Infinity";

fn classifyWord(lang: Language, word: []const u8) ?Kind {
    if (word.len > 20) return null;
    var lower: [20]u8 = undefined;
    const token = if (lang == .sql) std.ascii.lowerString(lower[0..word.len], word) else word;
    const set: KeywordSet = switch (lang) {
        .zig => .{ .keywords = "addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline noalias noinline nosuspend opaque or orelse packed pub resume return linksection struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while", .literals = "true false null undefined" },
        .c => .{ .keywords = "auto break case char const continue default do double else enum extern float for goto if inline int long register return short signed sizeof static struct switch typedef union unsigned void volatile while restrict", .literals = "true false NULL nullptr" },
        .cpp => .{ .keywords = "alignas auto bool break case catch char class concept const constexpr consteval continue decltype default delete do double else enum explicit export extern float for friend if inline int long namespace new noexcept operator private protected public requires return short sizeof static struct switch template this throw try typedef typename union unsigned using virtual void while", .literals = "true false NULL nullptr" },
        .go => .{ .keywords = "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var", .literals = "true false nil iota" },
        .rust => .{ .keywords = "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while", .literals = "true false None Some Ok Err" },
        .python => .{ .keywords = "and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield", .literals = "True False None" },
        .shell => .{ .keywords = "case do done elif else esac export fi for function if in local readonly return select then time trap unset until while", .literals = "true false" },
        .javascript => .{ .keywords = javascript_keywords, .literals = js_literals },
        .typescript => .{ .keywords = javascript_keywords ++ " abstract any asserts as bigint boolean declare enum infer interface is keyof namespace never number override private protected public readonly satisfies string symbol type unknown", .literals = js_literals },
        .json => .{ .literals = "false null true" },
        .sql => .{ .keywords = "add alter and as asc avg begin between by case check column commit count create default delete desc distinct drop else end exists from full group having in index inner insert into is join left like limit not offset on or order outer primary references right rollback select set sum table then union unique update values view when where with", .literals = "false null true" },
    };
    return if (wordIn(token, set.literals)) .literal else if (wordIn(token, set.keywords)) .keyword else null;
}

pub const Palette = [@typeInfo(Kind).@"enum".field_names.len]u24;

/// Dark and light ink are independently tuned, not inversions. For a custom
/// surface where a hue cannot meet WCAG's 4.5:1 normal-text contrast threshold,
/// use contrast-safe body ink; no content is conveyed solely through color.
pub fn palette(canvas: u24, preferred_plain: u24) Palette {
    const background = luminance(canvas);
    const regular = if (contrast(luminance(preferred_plain), background) >= 4.5) preferred_plain else if (background >= 0.179) @as(u24, 0x000000) else 0xffffff;
    const standard: Palette = if (background >= 0.30)
        .{ 0x23487c, 0x285f3c, 0x693775, 0x505b70, 0x773757 }
    else
        .{ 0x9cc0ff, 0xa4dda6, 0xf0c98c, 0xb3c3d4, 0xe5b4ef };
    var result: Palette = undefined;
    for (standard, &result) |ink, *output| output.* = if (contrast(luminance(ink), background) >= 4.5) ink else regular;
    return result;
}

fn contrast(a: f64, b: f64) f64 {
    return (@max(a, b) + 0.05) / (@min(a, b) + 0.05);
}

fn luminance(raw: u24) f64 {
    return 0.2126 * linear(@truncate(raw >> 16)) + 0.7152 * linear(@truncate(raw >> 8)) + 0.0722 * linear(@truncate(raw));
}

fn linear(channel: u8) f64 {
    const value: f64 = @as(f64, @floatFromInt(channel)) / 255;
    return if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
}

const expect = std.testing;
const Expected = struct { text: []const u8, kind: Kind };
fn testLine(line: []const u8, language: Language, before: State, predicted: []const Expected) !State {
    var tokens: [max_line_tokens]Token = undefined;
    const parsed = try scan(line, language, before, &tokens);
    try expect.expectEqual(predicted.len, parsed.count);
    var end: usize = 0;
    for (tokens[0..parsed.count], predicted) |token, wanted| {
        try expect.expect(token.start >= end and token.end <= line.len and token.start < token.end);
        try expect.expect(std.unicode.utf8ValidateSlice(line[token.start..token.end]));
        try expect.expectEqual(wanted.kind, token.kind);
        try expect.expectEqualStrings(wanted.text, line[token.start..token.end]);
        end = token.end;
    }
    const only_state = try scan(line, language, before, null);
    try expect.expectEqual(@as(usize, 0), only_state.count);
    try expect.expectEqualDeep(parsed.next, only_state.next);
    return parsed.next;
}

test "notes fenced language aliases use bounded explicit opt-in" {
    try expect.expectEqual(@as(?Language, .python), languageOf(" Python3 linenums="));
    try expect.expectEqual(@as(?Language, .cpp), languageOf("{.C++ .references}"));
    try expect.expectEqual(@as(?Language, .typescript), languageOf("TS"));
    try expect.expectEqual(@as(?Language, .shell), languageOf("zsh"));
    try expect.expect(languageOf("shellshock") == null);
    try expect.expect(languageOf("javascript:alert(1)") == null);
    try expect.expect(languageOf("../../path") == null);
    try expect.expect(languageOf("mermaid") == null);
    try expect.expect(languageOf("") == null);
    const large_label: [70000]u8 = @splat('x');
    try expect.expect(languageOf(&large_label) == null);
}

test "notes fenced code spans stay on canonical UTF-8 byte boundaries" {
    const raw = "const 測定return = \"汉😀 // not a comment\"; const n = 0xFF + 2.5e-3; // 注释";
    const end = try testLine(raw, .zig, .normal, &.{
        .{ .text = "const", .kind = .keyword },
        .{ .text = "\"汉😀 // not a comment\"", .kind = .string },
        .{ .text = "const", .kind = .keyword },
        .{ .text = "0xFF", .kind = .number },
        .{ .text = "2.5e-3", .kind = .number },
        .{ .text = "// 注释", .kind = .comment },
    });
    try expect.expectEqualDeep(@as(State, .normal), end);
}

test "notes fenced Python triple-quoted prose does not become code or comment" {
    const open = try testLine("def f(): \"\"\"中文 # 不是注释", .python, .normal, &.{ .{ .text = "def", .kind = .keyword }, .{ .text = "\"\"\"中文 # 不是注释", .kind = .string } });
    const continued = try testLine("return True # still literal", .python, open, &.{.{ .text = "return True # still literal", .kind = .string }});
    _ = try testLine("收尾\"\"\"; return None", .python, continued, &.{ .{ .text = "收尾\"\"\"", .kind = .string }, .{ .text = "return", .kind = .keyword }, .{ .text = "None", .kind = .literal } });
}

test "notes fenced nested Rust block comments, lifetimes and raw strings" {
    const open = try testLine("/* outer /* 内层", .rust, .normal, &.{.{ .text = "/* outer /* 内层", .kind = .comment }});
    const nested_end = try testLine("inner */ still outer", .rust, open, &.{.{ .text = "inner */ still outer", .kind = .comment }});
    const quote = try testLine("*/ fn g<'l>() { r##\"# x", .rust, nested_end, &.{ .{ .text = "*/", .kind = .comment }, .{ .text = "fn", .kind = .keyword }, .{ .text = "r##\"# x", .kind = .string } });
    _ = try testLine("\"wrong#; \"##; '字' }", .rust, quote, &.{ .{ .text = "\"wrong#; \"##", .kind = .string }, .{ .text = "'字'", .kind = .string } });
}

test "notes fenced shell, JSON, JS and SQL treat comments in the language context" {
    _ = try testLine("if [ \"${var#prefix}\" ]; then echo '#x'; fi # 注释", .shell, .normal, &.{
        .{ .text = "if", .kind = .keyword }, .{ .text = "\"${var#prefix}\"", .kind = .string }, .{ .text = "then", .kind = .keyword }, .{ .text = "'#x'", .kind = .string }, .{ .text = "fi", .kind = .keyword },
        .{ .text = "# 注释", .kind = .comment },
    });
    _ = try testLine("{\"中\": -3.14e+2, \"boolean\": true}", .json, .normal, &.{ .{ .text = "\"中\"", .kind = .string }, .{ .text = "-3.14e+2", .kind = .number }, .{ .text = "\"boolean\"", .kind = .string }, .{ .text = "true", .kind = .literal } });
    const js = try testLine("const s = `模板", .typescript, .normal, &.{ .{ .text = "const", .kind = .keyword }, .{ .text = "`模板", .kind = .string } });
    _ = try testLine("\"kind` as string;", .typescript, js, &.{ .{ .text = "\"kind`", .kind = .string }, .{ .text = "as", .kind = .keyword }, .{ .text = "string", .kind = .keyword } });
    _ = try testLine("SeLeCt 'don''t -- comment', NULL -- 真注释", .sql, .normal, &.{ .{ .text = "SeLeCt", .kind = .keyword }, .{ .text = "'don''t -- comment'", .kind = .string }, .{ .text = "NULL", .kind = .literal }, .{ .text = "-- 真注释", .kind = .comment } });
}

test "notes fenced lexer caps giant inputs, overfull lines and unsupported syntax" {
    var output: [max_line_tokens]Token = undefined;
    const huge: [max_line_bytes + 1]u8 = @splat('x');
    const many: [(max_line_tokens + 1) * 7]u8 = @bitCast(@as([max_line_tokens + 1][7]u8, @splat("return ".*)));
    try expect.expectError(error.LineTooLong, scan(&huge, .zig, .normal, &output));
    try expect.expectError(error.TokenLimit, scan(&many, .zig, .normal, &output));
    try expect.expectError(error.InvalidUtf8, scan("const \xff", .zig, .normal, &output));
    try expect.expectError(error.UnsupportedConstruct, scan("cat <<EOF", .shell, .normal, &output));
    try expect.expectError(error.UnsupportedConstruct, scan("R\"tag(opaque)", .cpp, .normal, &output));
    try expect.expectEqual(@as(usize, 0), (try scan(&many, .zig, .normal, null)).count);
}

test "notes fenced code color ink meets normal text contrast on standard and custom backgrounds" {
    for ([_]u24{ 0xffffff, 0xf1f4f7, 0x161820, 0x20242a, 0x775533, 0x737373, 0xc1a0aa, 0x000000 }) |canvas| {
        const ink = palette(canvas, 0x555555);
        for (ink) |token| try expect.expect(contrast(luminance(token), luminance(canvas)) >= 4.5);
    }
    const light = palette(0xffffff, 0x000000);
    const dark = palette(0x181b23, 0xffffff);
    try expect.expectEqual(@as(usize, 5), light.len);
    try expect.expect(light[0] != light[1] and dark[0] != dark[1]);
}

/// Small, revision-scoped native viewport checkpoints. They store lexical
/// state only, never code bytes, URLs, or colored ranges. A far random jump
/// with no trustworthy nearby state stays uncolored rather than scanning an
/// arbitrarily large fence or guessing that a comment/string has closed.
pub const Context = struct {
    const capacity = 32;
    const Checkpoint = struct { fence: usize, language: Language, next_line: usize, state: ?State };

    revision: ?u64 = null,
    used: usize = 0,
    cursor: usize = 0,
    checkpoints: [capacity]Checkpoint = undefined,

    pub fn beforeLine(
        self: *Context,
        revision: u64,
        fence: usize,
        language: Language,
        first_line: usize,
        target_line: usize,
        source: anytype,
        comptime lineAt: fn (@TypeOf(source), usize) ?[]const u8,
    ) ?State {
        if (target_line < first_line) return null;
        self.advanceRevision(revision);
        var current: Checkpoint = .{ .fence = fence, .language = language, .next_line = first_line, .state = .normal };
        for (self.checkpoints[0..self.used]) |saved| {
            if (saved.fence == fence and saved.language == language and saved.next_line >= current.next_line and saved.next_line <= target_line) current = saved;
        }
        if (current.state == null or target_line - current.next_line > max_context_lines) return null;
        var read_bytes: usize = 0;
        while (current.next_line < target_line) {
            const raw = lineAt(source, current.next_line) orelse return null;
            read_bytes += raw.len;
            if (read_bytes > max_context_bytes) return null;
            current.state = if (scan(raw, language, current.state.?, null)) |parsed| parsed.next else |_| null;
            current.next_line += 1;
            if (current.state == null) {
                self.put(current);
                return null;
            }
        }
        self.put(current);
        return current.state;
    }

    pub fn advance(self: *Context, revision: u64, fence: usize, language: Language, line: usize, after: State) void {
        self.advanceRevision(revision);
        self.put(.{ .fence = fence, .language = language, .next_line = line + 1, .state = after });
    }

    fn advanceRevision(self: *Context, revision: u64) void {
        if (self.revision == revision) return;
        self.revision = revision;
        self.used = 0;
        self.cursor = 0;
    }

    fn put(self: *Context, next: Checkpoint) void {
        for (self.checkpoints[0..self.used]) |*previous| {
            if (previous.fence == next.fence and previous.language == next.language and previous.next_line == next.next_line) {
                previous.state = next.state;
                return;
            }
        }
        self.checkpoints[self.cursor] = next;
        self.used = @min(capacity, self.used + 1);
        self.cursor = (self.cursor + 1) % capacity;
    }
};

test "notes fenced context caps far seek, reuses bounded checkpoints and fences exact source revisions" {
    const Fixture = struct {
        lines: []const []const u8,
        reads: usize = 0,
        fn lineAt(self: *@This(), line: usize) ?[]const u8 {
            self.reads += 1;
            return if (line < self.lines.len) self.lines[line] else null;
        }
    };
    var fixture = Fixture{ .lines = &.{ "print(\"\"\"open", "return True", "close\"\"\")", "return False" } };
    var context: Context = .{};
    try expect.expect(context.beforeLine(12, 0, .python, 0, 1_000_000, &fixture, Fixture.lineAt) == null);
    try expect.expectEqual(@as(usize, 0), fixture.reads);
    try expect.expect(context.beforeLine(12, 0, .python, 0, 1, &fixture, Fixture.lineAt).? == .quote);
    try expect.expectEqual(@as(usize, 1), fixture.reads);
    try expect.expect(context.beforeLine(12, 0, .python, 0, 1, &fixture, Fixture.lineAt).? == .quote);
    try expect.expectEqual(@as(usize, 1), fixture.reads);
    fixture.lines = &.{ "plain = True", "return True" };
    try expect.expect(context.beforeLine(13, 0, .python, 0, 1, &fixture, Fixture.lineAt).? == .normal);
    try expect.expectEqual(@as(usize, 2), fixture.reads);
    context.advance(13, 203, .python, 900_000, .normal);
    try expect.expect(context.beforeLine(13, 203, .python, 0, 900_001, &fixture, Fixture.lineAt).? == .normal);
    try expect.expectEqual(@as(usize, 2), fixture.reads);

    fixture.lines = &.{ "cat <<EOF", "no guessed tokens", "EOF" };
    try expect.expect(context.beforeLine(14, 0, .shell, 0, 1, &fixture, Fixture.lineAt) == null);
    try expect.expect(context.beforeLine(14, 0, .shell, 0, 2, &fixture, Fixture.lineAt) == null);
    try expect.expectEqual(@as(usize, 3), fixture.reads);
}

test "notes fenced million-line sources and large predecessor lines do not expand viewport work" {
    const large_line: [2048]u8 = @splat('x');
    const Fixture = struct {
        row: []const u8,
        reads: usize = 0,
        fn lineAt(self: *@This(), line: usize) ?[]const u8 {
            self.reads += 1;
            return if (line < 1_000_001) self.row else null;
        }
    };
    var fixture = Fixture{ .row = &large_line };
    var context: Context = .{};
    try expect.expect(context.beforeLine(1, 0, .go, 1, 1_000_000, &fixture, Fixture.lineAt) == null);
    try expect.expectEqual(@as(usize, 0), fixture.reads);
    try expect.expect(context.beforeLine(1, 0, .go, 1, 49, &fixture, Fixture.lineAt) == null);
    try expect.expectEqual(max_context_bytes / large_line.len + 1, fixture.reads);
    context.advance(1, 0, .go, 999_999, .normal);
    try expect.expect(context.beforeLine(1, 0, .go, 1, 1_000_000, &fixture, Fixture.lineAt).? == .normal);
    try expect.expectEqual(max_context_bytes / large_line.len + 1, fixture.reads);
}
