//! An intentionally bounded mathematical notation subset for native Note
//! layout. This is not TeX execution: only the enumerated symbols/constructs
//! below are accepted, with no package, macro, file, URL, or callback resolver.
//! Unknown/incomplete expressions must stay editable as their original source.
const std = @import("std");

pub const Range = struct {
    start: usize,
    end: usize,

    pub fn text(self: Range, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }
};

pub const Limits = struct {
    bytes: usize = 12 * 1024,
    nodes: usize = 2048,
    depth: usize = 40,
};

pub const Ref = u16;
pub const AtomClass = enum { ordinary, number, binary, relation, open, close, punctuation, operator, large_operator, text };
pub const FontStyle = enum { roman, italic, bold };
pub const FractionStyle = enum { inherit, text, display };
pub const LimitsPlacement = enum { side, display_vertical };
pub const Accent = enum { hat, bar, vector, dot, double_dot, tilde };

pub const Node = struct {
    /// Original UTF-8 range, including command spelling and delimiters.
    range: Range,
    /// Only direct members of a row are in its sibling chain.
    next: ?Ref = null,
    value: Value,

    pub const Value = union(enum) {
        row: ?Ref,
        literal: struct { display: Range, class: AtomClass },
        symbol: Symbol,
        /// Explicit signed mu spacing (1mu = 1/18 of the math em).
        spacing: i8,
        fraction: struct { numerator: Ref, denominator: Ref, style: FractionStyle },
        radical: struct { degree: ?Ref, body: Ref },
        script: struct { base: Ref, lower: ?Ref, upper: ?Ref },
        styled: struct { style: FontStyle, body: Ref },
        accent: struct { style: Accent, body: Ref },
    };
};

pub const Parsed = struct {
    allocator: std.mem.Allocator,
    nodes: []const Node,
    root: Ref,

    pub fn deinit(self: Parsed) void {
        self.allocator.free(self.nodes);
    }
};

pub const ParseError = std.mem.Allocator.Error || error{ Empty, ByteLimit, NodeLimit, DepthLimit, InvalidUtf8, Incomplete, UnexpectedControl, UnsupportedCommand, UnsupportedCharacter, DuplicateScript };

pub fn parse(a: std.mem.Allocator, source: []const u8, requested: Limits) ParseError!Parsed {
    const defaults: Limits = .{};
    const limits: Limits = .{
        .bytes = @min(defaults.bytes, requested.bytes),
        .nodes = @min(defaults.nodes, requested.nodes),
        .depth = @min(defaults.depth, requested.depth),
    };
    if (source.len > limits.bytes) return error.ByteLimit;
    if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
    var parser: Parser = .{ .allocator = a, .source = source, .limits = limits };
    errdefer parser.nodes.deinit(a);
    const root = try parser.row(0, null, 0);
    if (parser.nodes.items[root].value.row == null) return error.Empty;
    return .{ .allocator = a, .nodes = try parser.nodes.toOwnedSlice(a), .root = root };
}

const Parser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    limits: Limits,
    offset: usize = 0,
    nodes: std.ArrayList(Node) = .empty,

    fn add(self: *Parser, start: usize, value: Node.Value) ParseError!Ref {
        if (self.nodes.items.len >= self.limits.nodes) return error.NodeLimit;
        const index: Ref = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, .{ .range = .{ .start = start, .end = self.offset }, .value = value });
        return index;
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.offset < self.source.len) return self.source[self.offset];
        return null;
    }

    fn skipSpace(self: *Parser) void {
        while (self.peek()) |byte| {
            if (!white(byte)) break;
            self.offset += 1;
        }
    }

    fn row(self: *Parser, start: usize, end: ?u8, depth: usize) ParseError!Ref {
        if (depth > self.limits.depth) return error.DepthLimit;
        var first: ?Ref = null;
        var last: ?Ref = null;
        while (true) {
            self.skipSpace();
            const byte = self.peek() orelse {
                if (end != null) return error.Incomplete;
                break;
            };
            if (end == byte) {
                self.offset += 1;
                break;
            }
            if (byte == '}' or byte == '^' or byte == '_') return error.UnexpectedControl;
            const item = try self.atomWithScripts(depth);
            if (last) |previous| self.nodes.items[previous].next = item else first = item;
            last = item;
        }
        return self.add(start, .{ .row = first });
    }

    fn atomWithScripts(self: *Parser, depth: usize) ParseError!Ref {
        const base = try self.primary(false, depth);
        var lower: ?Ref = null;
        var upper: ?Ref = null;
        var boundary = self.offset;
        while (true) {
            self.skipSpace();
            const byte = self.peek() orelse break;
            if (byte != '_' and byte != '^') break;
            self.offset += 1;
            const slot = if (byte == '_') &lower else &upper;
            if (slot.* != null) return error.DuplicateScript;
            self.skipSpace();
            slot.* = try self.primary(true, depth + 1);
            boundary = self.offset;
        }
        self.offset = boundary;
        if (lower == null and upper == null) return base;
        return self.add(self.nodes.items[base].range.start, .{ .script = .{ .base = base, .lower = lower, .upper = upper } });
    }

    fn primary(self: *Parser, one: bool, depth: usize) ParseError!Ref {
        if (depth > self.limits.depth) return error.DepthLimit;
        const byte = self.peek() orelse return error.Incomplete;
        const start = self.offset;
        if (byte == '{') {
            self.offset += 1;
            return self.row(start, '}', depth + 1);
        }
        if (byte == '\\') return self.command(depth + 1);
        if (byte == '}' or byte == '_' or byte == '^') return error.UnexpectedControl;
        if (byte == '$' or byte == '#' or byte == '%' or byte == '&' or byte == '~') return error.UnsupportedCharacter;
        const width = std.unicode.utf8ByteSequenceLength(byte) catch return error.InvalidUtf8;
        const scalar = std.unicode.utf8Decode(self.source[self.offset..][0..width]) catch return error.InvalidUtf8;
        if (!safeScalar(scalar)) return error.UnsupportedCharacter;
        self.offset += width;
        var class = atomClass(scalar);
        if (!one and std.ascii.isDigit(byte)) {
            while (self.peek()) |next| {
                if (!std.ascii.isDigit(next)) break;
                self.offset += 1;
            }
            if (self.offset + 1 < self.source.len and self.source[self.offset] == '.' and std.ascii.isDigit(self.source[self.offset + 1])) {
                self.offset += 2;
                while (self.peek()) |next| {
                    if (!std.ascii.isDigit(next)) break;
                    self.offset += 1;
                }
            }
            class = .number;
        }
        return self.add(start, .{ .literal = .{ .display = .{ .start = start, .end = self.offset }, .class = class } });
    }

    fn group(self: *Parser, depth: usize) ParseError!Ref {
        self.skipSpace();
        const byte = self.peek() orelse return error.Incomplete;
        if (byte != '{') return error.UnexpectedControl;
        return self.primary(false, depth);
    }

    fn command(self: *Parser, depth: usize) ParseError!Ref {
        if (depth > self.limits.depth) return error.DepthLimit;
        const start = self.offset;
        self.offset += 1;
        const byte = self.peek() orelse return error.Incomplete;
        if (!std.ascii.isAlphabetic(byte)) {
            self.offset += 1;
            if (escaped.get(byte)) |glyph| return self.add(start, .{ .symbol = glyph });
            if (punctuation_spacing.get(byte)) |space| return self.add(start, .{ .spacing = space });
            return error.UnsupportedCommand;
        }
        const name_start = self.offset;
        while (self.peek()) |next| {
            if (!std.ascii.isAlphabetic(next)) break;
            self.offset += 1;
            if (self.offset - name_start > 24) return error.UnsupportedCommand;
        }
        const name = self.source[name_start..self.offset];
        if (symbols.get(name)) |symbol| return self.add(start, .{ .symbol = symbol });
        if (named_spacing.get(name)) |spacing| return self.add(start, .{ .spacing = spacing });
        if (std.mem.eql(u8, name, "frac") or std.mem.eql(u8, name, "dfrac") or std.mem.eql(u8, name, "tfrac")) {
            const numerator = try self.group(depth + 1);
            const denominator = try self.group(depth + 1);
            const style: FractionStyle = if (name[0] == 'd') .display else if (name[0] == 't') .text else .inherit;
            return self.add(start, .{ .fraction = .{ .numerator = numerator, .denominator = denominator, .style = style } });
        }
        if (std.mem.eql(u8, name, "sqrt")) {
            self.skipSpace();
            const degree = if (self.peek() == '[') optional: {
                self.offset += 1;
                break :optional try self.row(self.offset - 1, ']', depth + 1);
            } else null;
            const inside = try self.group(depth + 1);
            return self.add(start, .{ .radical = .{ .degree = degree, .body = inside } });
        }
        if (std.mem.eql(u8, name, "text") or std.mem.eql(u8, name, "operatorname")) {
            return self.textGroup(start, if (std.mem.eql(u8, name, "text")) .text else .operator);
        }
        if (styles.get(name)) |style| {
            const contents = try self.group(depth + 1);
            return self.add(start, .{ .styled = .{ .style = style, .body = contents } });
        }
        if (accents.get(name)) |style| {
            self.skipSpace();
            const contents = try self.primary(true, depth + 1);
            return self.add(start, .{ .accent = .{ .style = style, .body = contents } });
        }
        return error.UnsupportedCommand;
    }

    fn textGroup(self: *Parser, start: usize, class: AtomClass) ParseError!Ref {
        self.skipSpace();
        const opening = self.peek() orelse return error.Incomplete;
        if (opening != '{') return error.UnexpectedControl;
        self.offset += 1;
        const text_start = self.offset;
        while (self.peek()) |byte| {
            if (byte == '}') {
                const end = self.offset;
                self.offset += 1;
                return self.add(start, .{ .literal = .{ .display = .{ .start = text_start, .end = end }, .class = class } });
            }
            // No nested command or format syntax even inside a text island.
            if (byte == '{' or byte == '\\') return error.UnsupportedCommand;
            const width = std.unicode.utf8ByteSequenceLength(byte) catch return error.InvalidUtf8;
            const scalar = std.unicode.utf8Decode(self.source[self.offset..][0..width]) catch return error.InvalidUtf8;
            if (!safeScalar(scalar) and byte != ' ') return error.UnsupportedCharacter;
            self.offset += width;
        }
        return error.Incomplete;
    }
};

fn white(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn safeScalar(scalar: u21) bool {
    return scalar >= 0x20 and scalar != 0x7f and (scalar < 0x80 or scalar > 0x9f) and
        scalar != 0x061c and scalar != 0x200e and scalar != 0x200f and
        !(scalar >= 0x202a and scalar <= 0x202e) and !(scalar >= 0x2066 and scalar <= 0x2069);
}

fn atomClass(scalar: u21) AtomClass {
    return switch (scalar) {
        '0'...'9' => .number,
        '+', '-', '*', '/', '±', '−', '×', '÷', '⋅', '∩', '∪' => .binary,
        '=', '<', '>', '≤', '≥', '≠', '≈', '∈', '∉', '→', '↔' => .relation,
        '(', '[', '⟨' => .open,
        ')', ']', '⟩' => .close,
        ',', ';', ':' => .punctuation,
        '∫', '∑', '∏' => .large_operator,
        else => .ordinary,
    };
}

pub const Symbol = struct { glyph: []const u8, class: AtomClass = .ordinary, limits: LimitsPlacement = .side };

fn sym(glyph: []const u8) Symbol {
    return .{ .glyph = glyph };
}
fn bin(glyph: []const u8) Symbol {
    return .{ .glyph = glyph, .class = .binary };
}
fn rel(glyph: []const u8) Symbol {
    return .{ .glyph = glyph, .class = .relation };
}
fn op(glyph: []const u8) Symbol {
    return .{ .glyph = glyph, .class = .operator };
}
fn large(glyph: []const u8) Symbol {
    const stack = std.mem.eql(u8, glyph, "∑") or std.mem.eql(u8, glyph, "∏");
    return .{ .glyph = glyph, .class = .large_operator, .limits = if (stack) .display_vertical else .side };
}

const symbols = std.StaticStringMap(Symbol).initComptime(.{
    .{ "alpha", sym("α") },
    .{ "beta", sym("β") },
    .{ "gamma", sym("γ") },
    .{ "delta", sym("δ") },
    .{ "epsilon", sym("ϵ") },
    .{ "varepsilon", sym("ε") },
    .{ "zeta", sym("ζ") },
    .{ "eta", sym("η") },
    .{ "theta", sym("θ") },
    .{ "vartheta", sym("ϑ") },
    .{ "iota", sym("ι") },
    .{ "kappa", sym("κ") },
    .{ "lambda", sym("λ") },
    .{ "mu", sym("μ") },
    .{ "nu", sym("ν") },
    .{ "xi", sym("ξ") },
    .{ "pi", sym("π") },
    .{ "varpi", sym("ϖ") },
    .{ "rho", sym("ρ") },
    .{ "varrho", sym("ϱ") },
    .{ "sigma", sym("σ") },
    .{ "varsigma", sym("ς") },
    .{ "tau", sym("τ") },
    .{ "upsilon", sym("υ") },
    .{ "phi", sym("ϕ") },
    .{ "varphi", sym("φ") },
    .{ "chi", sym("χ") },
    .{ "psi", sym("ψ") },
    .{ "omega", sym("ω") },
    .{ "Gamma", sym("Γ") },
    .{ "Delta", sym("Δ") },
    .{ "Theta", sym("Θ") },
    .{ "Lambda", sym("Λ") },
    .{ "Xi", sym("Ξ") },
    .{ "Pi", sym("Π") },
    .{ "Sigma", sym("Σ") },
    .{ "Upsilon", sym("Υ") },
    .{ "Phi", sym("Φ") },
    .{ "Psi", sym("Ψ") },
    .{ "Omega", sym("Ω") },
    .{ "infty", sym("∞") },
    .{ "partial", sym("∂") },
    .{ "nabla", sym("∇") },
    .{ "ell", sym("ℓ") },
    .{ "hbar", sym("ℏ") },
    .{ "forall", sym("∀") },
    .{ "exists", sym("∃") },
    .{ "emptyset", sym("∅") },
    .{ "pm", bin("±") },
    .{ "mp", bin("∓") },
    .{ "times", bin("×") },
    .{ "div", bin("÷") },
    .{ "cdot", bin("⋅") },
    .{ "cup", bin("∪") },
    .{ "cap", bin("∩") },
    .{ "oplus", bin("⊕") },
    .{ "otimes", bin("⊗") },
    .{ "le", rel("≤") },
    .{ "leq", rel("≤") },
    .{ "ge", rel("≥") },
    .{ "geq", rel("≥") },
    .{ "neq", rel("≠") },
    .{ "approx", rel("≈") },
    .{ "sim", rel("∼") },
    .{ "equiv", rel("≡") },
    .{ "in", rel("∈") },
    .{ "notin", rel("∉") },
    .{ "subset", rel("⊂") },
    .{ "subseteq", rel("⊆") },
    .{ "superset", rel("⊃") },
    .{ "supseteq", rel("⊇") },
    .{ "to", rel("→") },
    .{ "rightarrow", rel("→") },
    .{ "leftarrow", rel("←") },
    .{ "leftrightarrow", rel("↔") },
    .{ "Rightarrow", rel("⇒") },
    .{ "sum", large("∑") },
    .{ "prod", large("∏") },
    .{ "int", large("∫") },
    .{ "iint", large("∬") },
    .{ "oint", large("∮") },
    .{ "sin", op("sin") },
    .{ "cos", op("cos") },
    .{ "tan", op("tan") },
    .{ "ln", op("ln") },
    .{ "log", op("log") },
    .{ "exp", op("exp") },
    .{ "lim", op("lim") },
    .{ "min", op("min") },
    .{ "max", op("max") },
    .{ "dots", sym("…") },
    .{ "ldots", sym("…") },
    .{ "cdots", sym("⋯") },
    .{ "langle", Symbol{ .glyph = "⟨", .class = .open } },
    .{ "rangle", Symbol{ .glyph = "⟩", .class = .close } },
});

const styles = std.StaticStringMap(FontStyle).initComptime(.{ .{ "mathrm", .roman }, .{ "mathbf", .bold }, .{ "mathit", .italic } });
const accents = std.StaticStringMap(Accent).initComptime(.{ .{ "hat", .hat }, .{ "bar", .bar }, .{ "vec", .vector }, .{ "dot", .dot }, .{ "ddot", .double_dot }, .{ "tilde", .tilde } });
const named_spacing = std.StaticStringMap(i8).initComptime(.{ .{ "quad", 18 }, .{ "qquad", 36 }, .{ "enspace", 9 } });

const escaped = struct {
    fn get(byte: u8) ?Symbol {
        return switch (byte) {
            '{' => .{ .glyph = "{", .class = .open },
            '}' => .{ .glyph = "}", .class = .close },
            '%' => sym("%"),
            '#' => sym("#"),
            '_' => sym("_"),
            '$' => sym("$"),
            '&' => sym("&"),
            '|' => sym("‖"),
            else => null,
        };
    }
};

const punctuation_spacing = struct {
    fn get(byte: u8) ?i8 {
        return switch (byte) {
            ' ' => 6,
            ',' => 3,
            ':' => 4,
            ';' => 5,
            '!' => -3,
            else => null,
        };
    }
};

pub const InlineForm = enum { dollar, latex };
pub const InlineSpan = struct { form: InlineForm, outer: Range, expression: Range };

/// A candidate within a SINGLE plain Markdown line. The document parser
/// must make the higher-level eligibility decision (no code/link destinations,
/// HTML, or escaped rendering contexts). Currency and adjacent `$$` stay raw.
pub fn inlineAt(line: []const u8, start: usize) ?InlineSpan {
    var work = (Limits{}).bytes + 8;
    return probeInline(line, start, &work);
}

pub fn probeInline(line: []const u8, start: usize, work: *usize) ?InlineSpan {
    if (start >= line.len or !spendProbe(work) or escapedBefore(line, start, work)) return null;
    const remaining = line[start..];
    const form: InlineForm = if (std.mem.startsWith(u8, remaining, "\\(")) .latex else if (remaining[0] == '$') .dollar else return null;
    const open_len: usize = if (form == .latex) 2 else 1;
    if (remaining.len <= open_len or white(remaining[open_len])) return null;
    if (form == .dollar and (remaining[1] == '$' or (start > 0 and line[start - 1] == '$'))) return null;
    const inner = start + open_len;
    const numeric_dollar = form == .dollar and std.ascii.isDigit(line[inner]);
    var i = inner;
    var braces: usize = 0;
    const limit = @min(line.len, inner + (Limits{}).bytes + 2);
    while (i < limit) : (i += 1) {
        if (!spendProbe(work)) return null;
        if (i - inner > (Limits{}).bytes) return null;
        // A price followed by CJK prose punctuation must not span the rest
        // of the sentence to a later or escaped dollar. In actual formulas
        // wide text punctuation is still available in `\text{...}` or via
        // the unambiguous `\(...\)` notation.
        if (numeric_dollar and braces == 0 and sentencePunctuation(line[i..limit])) return null;
        switch (line[i]) {
            '\r', '\n' => return null,
            '{' => braces += 1,
            '}' => braces -|= 1,
            '\\' => {
                if (i + 1 >= limit) return null;
                if (form == .latex and braces == 0 and line[i + 1] == ')' and i > inner) {
                    return .{ .form = form, .outer = .{ .start = start, .end = i + 2 }, .expression = .{ .start = inner, .end = i } };
                }
                if (line[i + 1] == '\r' or line[i + 1] == '\n') return null;
                i += 1;
            },
            '$' => {
                if (form != .dollar or braces != 0) continue;
                // Another opener, a currency amount, or a doubled marker
                // terminates this probe rather than being folded into it.
                if (i == inner or white(line[i - 1])) return null;
                if (i + 1 < line.len and (line[i + 1] == '$' or std.ascii.isDigit(line[i + 1]))) return null;
                return .{ .form = form, .outer = .{ .start = start, .end = i + 1 }, .expression = .{ .start = inner, .end = i } };
            },
            else => {},
        }
    }
    return null;
}

fn sentencePunctuation(tail: []const u8) bool {
    if (tail[0] != 0xe3 and tail[0] != 0xef) return false;
    for ([_][]const u8{ "，", "。", "、", "；", "：", "！", "？" }) |mark| {
        if (std.mem.startsWith(u8, tail, mark)) return true;
    }
    return false;
}

fn spendProbe(work: *usize) bool {
    if (work.* == 0) return false;
    work.* -= 1;
    return true;
}

fn escapedBefore(line: []const u8, start: usize, work: *usize) bool {
    var i = start;
    var odd = false;
    while (i > 0 and line[i - 1] == '\\') {
        i -= 1;
        odd = !odd;
        // The caller may pass a huge plain line; do not scan an unbounded
        // escape run just to choose whether an optional preview is possible.
        if (!spendProbe(work) or start - i > (Limits{}).bytes) return true;
    }
    return odd;
}

pub const DisplayMarker = enum { dollar, latex_open, latex_close };

/// Delimiter-only block lines. The document parser owns pairing and container
/// rules, and may also route a fenced language `math` to the same AST.
pub fn displayMarker(plain_line: []const u8) ?DisplayMarker {
    if (plain_line.len > (Limits{}).bytes) return null;
    const raw = std.mem.trim(u8, plain_line, " \t\r");
    if (std.mem.eql(u8, raw, "$$")) return .dollar;
    if (std.mem.eql(u8, raw, "\\[")) return .latex_open;
    if (std.mem.eql(u8, raw, "\\]")) return .latex_close;
    return null;
}

const t = std.testing;

fn firstAtom(parsed: Parsed) Ref {
    return parsed.nodes[parsed.root].value.row.?;
}

test "native math expression creates true nested fraction, radical and paired scripts" {
    const source = "\\dfrac{x_i^{2}+\\alpha}{\\sqrt[3]{y}}";
    const parsed = try parse(t.allocator, source, .{});
    defer parsed.deinit();
    const top = parsed.nodes[firstAtom(parsed)];
    try t.expectEqualStrings(source, top.range.text(source));
    const fraction = top.value.fraction;
    try t.expectEqual(FractionStyle.display, fraction.style);
    const scripts = parsed.nodes[parsed.nodes[fraction.numerator].value.row.?];
    try t.expectEqualStrings("x_i^{2}", scripts.range.text(source));
    try t.expectEqualStrings("x", parsed.nodes[scripts.value.script.base].range.text(source));
    try t.expectEqualStrings("i", parsed.nodes[scripts.value.script.lower.?].range.text(source));
    try t.expectEqualStrings("{2}", parsed.nodes[scripts.value.script.upper.?].range.text(source));
    const addition = parsed.nodes[scripts.next.?];
    const alpha = parsed.nodes[addition.next.?];
    try t.expectEqualStrings("+", addition.range.text(source));
    try t.expectEqualStrings("\\alpha", alpha.range.text(source));
    try t.expectEqualStrings("α", alpha.value.symbol.glyph);
    const root = parsed.nodes[parsed.nodes[fraction.denominator].value.row.?];
    try t.expectEqualStrings("[3]", parsed.nodes[root.value.radical.degree.?].range.text(source));
    try t.expectEqualStrings("{y}", parsed.nodes[root.value.radical.body].range.text(source));
}

test "native math payload retains UTF-8, original braces, whitespace, and CRLF" {
    const source = "  \\text{中文😀}\\quad\\mathbf{v}= \\vec{r}\r\n";
    const parsed = try parse(t.allocator, source, .{});
    defer parsed.deinit();
    try t.expectEqualStrings(source, parsed.nodes[parsed.root].range.text(source));
    const note = parsed.nodes[firstAtom(parsed)];
    try t.expectEqualStrings("\\text{中文😀}", note.range.text(source));
    try t.expectEqualStrings("中文😀", note.value.literal.display.text(source));
    try t.expectEqual(@as(i8, 18), parsed.nodes[note.next.?].value.spacing);
    const vector = parsed.nodes[parsed.nodes[note.next.?].next.?];
    try t.expectEqual(FontStyle.bold, vector.value.styled.style);
    const accent = parsed.nodes[parsed.nodes[vector.next.?].next.?];
    try t.expectEqual(Accent.vector, accent.value.accent.style);
    for (parsed.nodes) |node| try t.expect(std.unicode.utf8ValidateSlice(node.range.text(source)));
}

test "native math unbraced scripts consume one atom and preserve large-operator policy" {
    const source = "\\sum_{i=1}^n x^12+\\int_0^1";
    const parsed = try parse(t.allocator, source, .{});
    defer parsed.deinit();
    const summation = parsed.nodes[firstAtom(parsed)];
    const sum = parsed.nodes[summation.value.script.base].value.symbol;
    try t.expectEqualStrings("∑", sum.glyph);
    try t.expectEqual(LimitsPlacement.display_vertical, sum.limits);
    const power = parsed.nodes[summation.next.?];
    try t.expectEqualStrings("1", parsed.nodes[power.value.script.upper.?].range.text(source));
    const trailing = parsed.nodes[power.next.?];
    try t.expectEqualStrings("2", trailing.range.text(source));
    const integral = parsed.nodes[parsed.nodes[trailing.next.?].next.?];
    try t.expectEqual(LimitsPlacement.side, parsed.nodes[integral.value.script.base].value.symbol.limits);
}

test "native math refuses unverifiable commands, malformed UTF-8, and controls without partial AST" {
    for ([_][]const u8{
        "\\input{file}",         "\\include{data}",           "\\openout{file}",         "\\write{literal}",    "\\def\\value{x}",
        "\\newcommand{\\x}{0}",  "\\url{example}",            "\\href{url}{x}",          "\\usepackage{shell}", "\\begin{matrix}1\\end{matrix}",
        "\\text{\\input{file}}", "\\csname input\\endcsname", "\\sqrt[\\read{file}]{x}",
    }) |source| try t.expectError(error.UnsupportedCommand, parse(t.allocator, source, .{}));
    try t.expectError(error.Empty, parse(t.allocator, " \t\r\n", .{}));
    try t.expectError(error.Incomplete, parse(t.allocator, "\\frac{1}{2", .{}));
    try t.expectError(error.Incomplete, parse(t.allocator, "x^", .{}));
    try t.expectError(error.UnexpectedControl, parse(t.allocator, "x}", .{}));
    try t.expectError(error.DuplicateScript, parse(t.allocator, "x_1_2", .{}));
    try t.expectError(error.UnsupportedCharacter, parse(t.allocator, "x\u{202e}2", .{}));
    try t.expectError(error.InvalidUtf8, parse(t.allocator, "x\xff", .{}));
}

test "native math honors hard byte, depth, and allocation limits" {
    const bytes: [(Limits{}).bytes + 1]u8 = @splat('x');
    try t.expectError(error.ByteLimit, parse(t.allocator, &bytes, .{ .bytes = std.math.maxInt(usize) }));
    try t.expectError(error.NodeLimit, parse(t.allocator, "a+b+c", .{ .nodes = 2 }));
    try t.expectError(error.DepthLimit, parse(t.allocator, "{{{{x}}}}", .{ .depth = 2 }));
    const check = struct {
        fn parseOwned(a: std.mem.Allocator) !void {
            const p = try parse(a, "\\frac{x^2+\\sqrt[3]{y}}{\\sum_{i=0}^{n}\\alpha_i}", .{});
            defer p.deinit();
            try t.expect(p.nodes.len > 9);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, check.parseOwned, .{});
}

test "native math inline candidates do not grab dollar amounts, fenced markers, or escaped dollar" {
    const source = "前 $x_{1} + \\alpha$，也有 \\(x^2\\)。";
    const i = std.mem.indexOfScalar(u8, source, '$').?;
    const dollar = inlineAt(source, i).?;
    try t.expectEqualStrings("$x_{1} + \\alpha$", dollar.outer.text(source));
    try t.expectEqualStrings("x_{1} + \\alpha", dollar.expression.text(source));
    const second = std.mem.indexOf(u8, source, "\\(").?;
    const latex = inlineAt(source, second).?;
    try t.expectEqual(InlineForm.latex, latex.form);
    try t.expectEqualStrings("x^2", latex.expression.text(source));
    for ([_][]const u8{ "$20 and $50", "$ 3$", "$x $", "$x\ny$", "$$x$$", "$x$12", "$not-closed", "$x\\$" }) |line| try t.expect(inlineAt(line, 0) == null);
    try t.expect(inlineAt("\\$x$", 1) == null);
    try t.expect(inlineAt("\\\\(x\\)", 1) == null);
    try t.expectEqual(@as(?DisplayMarker, .dollar), displayMarker(" $$ \r"));
    try t.expectEqual(@as(?DisplayMarker, .latex_open), displayMarker("\\["));
    try t.expectEqual(@as(?DisplayMarker, .latex_close), displayMarker("\\]"));
    try t.expect(displayMarker("text$$") == null);
}
