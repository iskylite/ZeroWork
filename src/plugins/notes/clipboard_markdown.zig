//! Translate a bounded, declarative subset of a clipboard HTML fragment into
//! editable Markdown. Never invokes a browser, evaluates CSS, loads a URL or
//! resolves a file. Unknown structure is not partially pasted: the caller can
//! ask the platform for its independent plain-text representation instead.
const std = @import("std");
const A = std.mem.Allocator;
const Error = error{ Unsupported, OutOfMemory };
pub const max_html_bytes = 256 * 1024;
const max_output = 512 * 1024;
const max_nodes = 8192;
const max_depth = 24;
const max_cols = 64;

const Tag = enum {
    text,
    html,
    head,
    meta,
    body,
    div,
    p,
    span,
    b,
    strong,
    i,
    em,
    del,
    s,
    a,
    br,
    code,
    pre,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    blockquote,
    ul,
    ol,
    li,
    table,
    colgroup,
    col,
    thead,
    tbody,
    tfoot,
    tr,
    th,
    td,
};
const Node = struct {
    tag: Tag,
    end: usize, // next sibling, after this node's contiguous subtree
    value: []const u8 = "", // borrowed text or href
    start: u32 = 1,
    bold: bool = false,
    italic: bool = false,
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}
fn white(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t' or c == 12;
}
fn spacesOnly(s: []const u8) bool {
    for (s) |c| if (!white(c)) return false;
    return true;
}
fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x0c");
}
fn named(s: []const u8) Error!Tag {
    var lower: [12]u8 = undefined;
    if (s.len == 0 or s.len > lower.len) return error.Unsupported;
    const tag = std.meta.stringToEnum(Tag, std.ascii.lowerString(&lower, s)) orelse return error.Unsupported;
    return if (tag == .text) error.Unsupported else tag;
}

const Out = struct {
    a: A,
    bytes: std.ArrayList(u8) = .empty,
    fn deinit(o: *Out) void {
        o.bytes.deinit(o.a);
    }
    fn write(o: *Out, s: []const u8) Error!void {
        if (s.len > max_output - o.bytes.items.len) return error.Unsupported;
        try o.bytes.appendSlice(o.a, s);
    }
    fn repeat(o: *Out, c: u8, n: usize) Error!void {
        if (n > max_output - o.bytes.items.len) return error.Unsupported;
        try o.bytes.appendNTimes(o.a, c, n);
    }
    fn breakBlock(o: *Out) Error!void {
        if (o.bytes.items.len == 0) return;
        if (!std.mem.endsWith(u8, o.bytes.items, "\n")) try o.write("\n");
        if (!std.mem.endsWith(u8, o.bytes.items, "\n\n")) try o.write("\n");
    }
};

/// Data attributes/styles do not enter the Markdown. Admit common rich-text
/// wrappers; map the two semantic font declarations only. Hidden content or
/// table layouts requiring HTML cannot be represented faithfully.
fn attribute(n: *Node, name: []const u8, val: []const u8) Error!void {
    if (eq(name, "hidden") or (eq(name, "aria-hidden") and eq(trim(val), "true"))) return error.Unsupported;
    if (eq(name, "href") and n.tag == .a) {
        if (n.value.len != 0) return error.Unsupported;
        n.value = val;
    }
    if ((n.tag == .td or n.tag == .th) and (eq(name, "rowspan") or eq(name, "colspan")) and !eq(trim(val), "1")) return error.Unsupported;
    if ((n.tag == .ol and (eq(name, "reversed") or (eq(name, "type") and !eq(trim(val), "1")))) or
        (n.tag == .li and eq(name, "value"))) return error.Unsupported;
    if (n.tag == .ol and eq(name, "start")) {
        const v = trim(val);
        if (v.len == 0 or v.len > 9) return error.Unsupported;
        for (v) |c| if (!std.ascii.isDigit(c)) return error.Unsupported;
        n.start = std.fmt.parseUnsigned(u32, v, 10) catch return error.Unsupported;
    }
    if (eq(name, "style")) {
        var decls = std.mem.tokenizeScalar(u8, val, ';');
        while (decls.next()) |decl| {
            const d = std.mem.indexOfScalar(u8, decl, ':') orelse continue;
            const key = trim(decl[0..d]);
            const v = trim(decl[d + 1 ..]);
            if ((eq(key, "display") and std.ascii.startsWithIgnoreCase(v, "none")) or
                (eq(key, "visibility") and !eq(v, "visible"))) return error.Unsupported;
            if (n.tag == .span and eq(key, "font-weight"))
                n.bold = eq(v, "bold") or eq(v, "bolder") or ((std.fmt.parseUnsigned(u16, v, 10) catch 0) >= 600);
            if (n.tag == .span and eq(key, "font-style")) n.italic = eq(v, "italic") or eq(v, "oblique");
        }
    }
}

fn parse(a: A, html: []const u8, nodes: *std.ArrayList(Node)) Error!void {
    var parents: [max_depth]usize = undefined;
    var depth: usize = 0;
    var i: usize = 0;
    while (i < html.len) {
        if (nodes.items.len == max_nodes) return error.Unsupported;
        const index = nodes.items.len;
        if (html[i] != '<') {
            const end = std.mem.indexOfScalarPos(u8, html, i, '<') orelse html.len;
            try nodes.append(a, .{ .tag = .text, .end = index + 1, .value = html[i..end] });
            i = end;
            continue;
        }
        if (std.mem.startsWith(u8, html[i..], "<!--")) {
            const end = std.mem.indexOfPos(u8, html, i + 4, "-->") orelse return error.Unsupported;
            i = end + 3;
            continue;
        }
        if (std.ascii.startsWithIgnoreCase(html[i..], "<!doctype html>")) {
            i += "<!doctype html>".len;
            continue;
        }
        i += 1;
        const closing = i < html.len and html[i] == '/';
        if (closing) i += 1;
        const begin = i;
        while (i < html.len and std.ascii.isAlphanumeric(html[i])) i += 1;
        const tag = try named(html[begin..i]);
        if (closing) {
            while (i < html.len and white(html[i])) i += 1;
            if (i == html.len or html[i] != '>' or depth == 0 or nodes.items[parents[depth - 1]].tag != tag) return error.Unsupported;
            depth -= 1;
            nodes.items[parents[depth]].end = index;
            i += 1;
            continue;
        }
        var n: Node = .{ .tag = tag, .end = index + 1 };
        var count: usize = 0;
        var self_closed = false;
        while (true) {
            if (i == html.len) return error.Unsupported;
            if (html[i] == '>') {
                i += 1;
                break;
            }
            if (std.mem.startsWith(u8, html[i..], "/>")) {
                self_closed = true;
                i += 2;
                break;
            }
            if (!white(html[i])) return error.Unsupported;
            while (i < html.len and white(html[i])) i += 1;
            if (i == html.len or html[i] == '>' or html[i] == '/') continue;
            const key = i;
            while (i < html.len and (std.ascii.isAlphanumeric(html[i]) or html[i] == '-' or html[i] == '_' or html[i] == ':')) i += 1;
            if (key == i or count == 48) return error.Unsupported;
            count += 1;
            const name = html[key..i];
            var j = i;
            while (j < html.len and white(html[j])) j += 1;
            var value: []const u8 = "";
            if (j < html.len and html[j] == '=') {
                i = j + 1;
                while (i < html.len and white(html[i])) i += 1;
                if (i == html.len) return error.Unsupported;
                if (html[i] == '"' or html[i] == 39) {
                    const quote = html[i];
                    i += 1;
                    const end = std.mem.indexOfScalarPos(u8, html, i, quote) orelse return error.Unsupported;
                    value = html[i..end];
                    i = end + 1;
                } else {
                    const v = i;
                    while (i < html.len and !white(html[i]) and html[i] != '>') {
                        if (std.mem.indexOfScalar(u8, "<`=\"'", html[i]) != null) return error.Unsupported;
                        i += 1;
                    }
                    if (v == i) return error.Unsupported;
                    value = html[v..i];
                }
            }
            try attribute(&n, name, value);
        }
        // HTML, unlike XML, does not allow self-closing non-void tags.
        const void_tag = tag == .br or tag == .meta or tag == .col;
        if (self_closed and !void_tag) return error.Unsupported;
        try nodes.append(a, n);
        if (!void_tag) {
            if (depth == max_depth) return error.Unsupported;
            parents[depth] = index;
            depth += 1;
        }
    }
    if (depth != 0) return error.Unsupported;
}

fn validScalar(cp: u21) bool {
    return cp != 0 and (cp >= 32 or cp == 9 or cp == 10 or cp == 13) and !(cp >= 0x7f and cp <= 0x9f);
}

/// Decode the entities needed for ordinary clipboard fragments. Unknown named
/// entities intentionally defer to the OS plaintext rather than changing words.
fn unescape(a: A, s: []const u8) Error![]u8 {
    var o: Out = .{ .a = a };
    defer o.deinit();
    var i: usize = 0;
    while (i < s.len) {
        const amp = std.mem.indexOfScalarPos(u8, s, i, '&') orelse s.len;
        try o.write(s[i..amp]);
        i = amp;
        if (i == s.len) break;
        i += 1;
        const begin = i;
        while (i < s.len and i - begin < 32 and (std.ascii.isAlphanumeric(s[i]) or s[i] == '#')) i += 1;
        if (i == begin or i == s.len or s[i] != ';') {
            try o.write("&");
            i = begin;
            continue;
        }
        const e = s[begin..i];
        i += 1;
        const names = std.StaticStringMap(u21).initComptime(.{
            .{ "amp", '&' },      .{ "quot", '"' },     .{ "apos", 39 },      .{ "lt", '<' },       .{ "gt", '>' },
            .{ "nbsp", 160 },     .{ "copy", 169 },     .{ "reg", 174 },      .{ "ndash", 0x2013 }, .{ "mdash", 0x2014 },
            .{ "lsquo", 0x2018 }, .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201c }, .{ "rdquo", 0x201d }, .{ "hellip", 0x2026 },
        });
        const cp: u21 = if (e[0] == '#') blk: {
            const hex = e.len > 1 and (e[1] == 'x' or e[1] == 'X');
            const digits = e[if (hex) @as(usize, 2) else 1..];
            if (digits.len == 0) return error.Unsupported;
            for (digits) |c| if (!(if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return error.Unsupported;
            break :blk std.fmt.parseUnsigned(u21, digits, if (hex) 16 else 10) catch return error.Unsupported;
        } else names.get(e) orelse return error.Unsupported;
        if (!validScalar(cp)) return error.Unsupported;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return error.Unsupported;
        try o.write(buf[0..len]);
    }
    return o.bytes.toOwnedSlice(a);
}

fn safeHref(s: []const u8) bool {
    if (s.len > 4096) return false;
    for (s) |c| if (c <= ' ' or c == 127 or std.mem.indexOfScalar(u8, "\\<>\"'", c) != null) return false;
    for ([_][]const u8{ "https://", "http://" }) |p| {
        if (std.ascii.startsWithIgnoreCase(s, p)) {
            const tail = s[p.len..];
            const host_end = std.mem.indexOfAny(u8, tail, "/?#") orelse tail.len;
            return host_end > 0;
        }
    }
    return std.ascii.startsWithIgnoreCase(s, "mailto:") and s.len > 7;
}

fn destination(o: *Out, s: []const u8) Error!void {
    for (s) |c| switch (c) {
        '(' => try o.write("%28"),
        ')' => try o.write("%29"),
        '|' => try o.write("%7C"),
        else => try o.write(&.{c}),
    };
}

const Inline = struct {
    out: Out,
    leading: bool = false,
    pending: bool = false,
    cell: bool = false,
    link: bool = false,
    fn gap(self: *Inline) void {
        if (self.out.bytes.items.len == 0) self.leading = true else self.pending = true;
    }
    fn flush(self: *Inline) Error!void {
        if (self.pending and !std.mem.endsWith(u8, self.out.bytes.items, "\n")) try self.out.write(" ");
        self.pending = false;
    }
    fn literal(self: *Inline, text: []const u8) Error!void {
        for (text, 0..) |c, i| {
            if (white(c)) {
                self.gap();
                continue;
            }
            try self.flush();
            // In particular, external text cannot mint a local image/file link,
            // table, raw HTML, heading, reference definition or code fence.
            const line = self.out.bytes.items;
            const at_start = line.len == 0 or line[line.len - 1] == '\n';
            const special = std.mem.indexOfScalar(u8, "\\`*_[]!<>|~&", c) != null;
            const only_start = at_start and (c == '+' or c == '-' or c == '=' or c == '#');
            var numbered = false;
            if ((c == '.' or c == ')') and (i + 1 == text.len or white(text[i + 1]))) {
                var pos = line.len;
                while (pos > 0 and line.len - pos < 9 and std.ascii.isDigit(line[pos - 1])) pos -= 1;
                numbered = pos < line.len and (pos == 0 or line[pos - 1] == '\n');
            }
            if (special or only_start or numbered) try self.out.write("\\");
            try self.out.write(&.{c});
        }
    }
};

fn isInline(t: Tag) bool {
    return switch (t) {
        .text, .span, .b, .strong, .i, .em, .del, .s, .a, .br, .code, .meta => true,
        else => false,
    };
}
fn codeWidth(s: []const u8) usize {
    var largest: usize = 0;
    var run: usize = 0;
    for (s) |c| {
        if (c == '`') {
            run += 1;
            largest = @max(largest, run);
        } else run = 0;
    }
    return largest + 1;
}
const Render = struct {
    a: A,
    nodes: []const Node,

    fn rawText(self: Render, from: usize, end: usize, o: *Out, allow_code: bool) Error!void {
        var i = from;
        while (i < end) : (i = self.nodes[i].end) {
            const n = self.nodes[i];
            if (n.tag == .text) {
                const s = try unescape(self.a, n.value);
                defer self.a.free(s);
                try o.write(s);
            } else if (allow_code and n.tag == .code) {
                try self.rawText(i + 1, n.end, o, false);
            } else return error.Unsupported;
        }
    }
    fn inlines(self: Render, from: usize, end: usize, w: *Inline) Error!void {
        var i = from;
        while (i < end) : (i = self.nodes[i].end) {
            const n = self.nodes[i];
            switch (n.tag) {
                .text => {
                    const s = try unescape(self.a, n.value);
                    defer self.a.free(s);
                    try w.literal(s);
                },
                .meta => {},
                .br => {
                    if (w.cell) return error.Unsupported;
                    w.pending = false;
                    try w.out.write("  \n");
                },
                .code => {
                    var raw: Out = .{ .a = self.a };
                    defer raw.deinit();
                    try self.rawText(i + 1, n.end, &raw, false);
                    const s = raw.bytes.items;
                    if (s.len == 0) continue;
                    if (std.mem.indexOfAny(u8, s, "\r\n") != null or (w.cell and std.mem.indexOfScalar(u8, s, '|') != null)) return error.Unsupported;
                    const width = codeWidth(s);
                    const pad = s[0] == '`' or s[s.len - 1] == '`' or (s[0] == ' ' and s[s.len - 1] == ' ' and trim(s).len != 0);
                    try w.flush();
                    try w.out.repeat('`', width);
                    if (pad) try w.out.write(" ");
                    try w.out.write(s);
                    if (pad) try w.out.write(" ");
                    try w.out.repeat('`', width);
                },
                .span, .b, .strong, .i, .em, .del, .s, .a => {
                    if (w.link and n.tag == .a) return error.Unsupported;
                    var c: Inline = .{ .out = .{ .a = self.a }, .cell = w.cell, .link = w.link or n.tag == .a };
                    defer c.out.deinit();
                    try self.inlines(i + 1, n.end, &c);
                    if (c.leading) w.gap();
                    if (c.out.bytes.items.len != 0) {
                        const strong = n.bold or n.tag == .b or n.tag == .strong;
                        const em = n.italic or n.tag == .i or n.tag == .em;
                        const mark: []const u8 = if (strong and em) "***" else if (strong) "**" else if (em) "*" else if (n.tag == .s or n.tag == .del) "~~" else "";
                        const href = if (n.tag == .a) try unescape(self.a, n.value) else null;
                        defer if (href) |s| self.a.free(s);
                        const use_link = if (href) |s| safeHref(s) else false;
                        try w.flush();
                        if (use_link) try w.out.write("[");
                        try w.out.write(mark);
                        try w.out.write(c.out.bytes.items);
                        try w.out.write(mark);
                        if (use_link) {
                            try w.out.write("](");
                            try destination(&w.out, href.?);
                            try w.out.write(")");
                        }
                    }
                    if (c.pending) w.gap();
                },
                else => return error.Unsupported,
            }
        }
    }

    fn list(self: Render, at: usize, o: *Out) Error!void {
        const n = self.nodes[at];
        var i = at + 1;
        var num = n.start;
        while (i < n.end) : (i = self.nodes[i].end) {
            const item = self.nodes[i];
            if (item.tag == .text and spacesOnly(item.value)) continue;
            if (item.tag != .li or num > 999999999) return error.Unsupported;
            var body: Out = .{ .a = self.a };
            defer body.deinit();
            try self.blocks(i + 1, item.end, &body);
            var b: [12]u8 = undefined;
            const mark: []const u8 = if (n.tag == .ul) "- " else std.fmt.bufPrint(&b, "{d}. ", .{num}) catch return error.Unsupported;
            if (o.bytes.items.len != 0 and !std.mem.endsWith(u8, o.bytes.items, "\n")) try o.write("\n");
            try o.write(mark);
            var lines = std.mem.splitScalar(u8, body.bytes.items, '\n');
            try o.write(lines.next().?);
            while (lines.next()) |line| {
                try o.write("\n");
                if (line.len != 0) {
                    try o.repeat(' ', mark.len);
                    try o.write(line);
                }
            }
            num += 1;
        }
    }

    const Table = struct { rows: usize = 0, cols: usize = 0 };
    fn separator(o: *Out, count: usize, header: bool) Error!void {
        try o.write("|");
        for (0..count) |_| try o.write(if (header) "  |" else " --- |");
        try o.write("\n");
    }
    fn ignoreSpaces(self: Render, from: usize, end: usize) usize {
        var i = from;
        while (i < end and self.nodes[i].tag == .text and spacesOnly(self.nodes[i].value)) i = self.nodes[i].end;
        return i;
    }
    fn rows(self: Render, from: usize, end: usize, container: bool, head: bool, state: *Table, o: *Out) Error!void {
        var i = from;
        while (i < end) : (i = self.nodes[i].end) {
            const n = self.nodes[i];
            if (n.tag == .text and spacesOnly(n.value)) continue;
            // Column widths/groups do not change the cell grid or its data.
            if (!container and state.rows == 0 and n.tag == .colgroup) {
                var k = self.ignoreSpaces(i + 1, n.end);
                while (k < n.end) {
                    if (self.nodes[k].tag != .col) return error.Unsupported;
                    k = self.ignoreSpaces(self.nodes[k].end, n.end);
                }
                continue;
            }
            if (!container and (n.tag == .tbody or n.tag == .thead or n.tag == .tfoot)) {
                try self.rows(i + 1, n.end, true, n.tag == .thead, state, o);
                continue;
            }
            if (n.tag != .tr or (state.rows > 0 and head)) return error.Unsupported;
            var row: Out = .{ .a = self.a };
            defer row.deinit();
            var cols: usize = 0;
            var th: usize = 0;
            var c = i + 1;
            try row.write("|");
            while (c < n.end) : (c = self.nodes[c].end) {
                const cell = self.nodes[c];
                if (cell.tag == .text and spacesOnly(cell.value)) continue;
                if ((cell.tag != .td and cell.tag != .th) or cols == max_cols) return error.Unsupported;
                var content: Inline = .{ .out = .{ .a = self.a }, .cell = true };
                defer content.out.deinit();
                var lo = self.ignoreSpaces(c + 1, cell.end);
                var hi = cell.end;
                if (lo < hi and (self.nodes[lo].tag == .p or self.nodes[lo].tag == .div) and self.ignoreSpaces(self.nodes[lo].end, hi) == hi) {
                    hi = self.nodes[lo].end;
                    lo += 1;
                }
                try self.inlines(lo, hi, &content);
                try row.write(" ");
                try row.write(content.out.bytes.items);
                try row.write(" |");
                cols += 1;
                if (cell.tag == .th) th += 1;
            }
            if (cols == 0 or (state.rows > 0 and (cols != state.cols or th > 0)) or (th > 0 and th != cols)) return error.Unsupported;
            if (state.rows == 0) {
                state.cols = cols;
                // A <td>-only sheet has data, not headings. Do not promote or
                // lose its first row just because GFM requires a header.
                if (th == 0 and !head) {
                    try separator(o, cols, true);
                    try separator(o, cols, false);
                }
            } else try o.write("\n");
            try o.write(row.bytes.items);
            if (state.rows == 0 and (th > 0 or head)) {
                try o.write("\n");
                try separator(o, cols, false);
                _ = o.bytes.pop();
            }
            state.rows += 1;
        }
    }

    fn blocks(self: Render, from: usize, end: usize, o: *Out) Error!void {
        var i = from;
        while (i < end) {
            const n = self.nodes[i];
            if (isInline(n.tag)) {
                const start = i;
                while (i < end and isInline(self.nodes[i].tag)) i = self.nodes[i].end;
                var w: Inline = .{ .out = .{ .a = self.a } };
                defer w.out.deinit();
                try self.inlines(start, i, &w);
                if (w.out.bytes.items.len != 0) {
                    try o.breakBlock();
                    try o.write(w.out.bytes.items);
                }
                continue;
            }
            var part: Out = .{ .a = self.a };
            defer part.deinit();
            switch (n.tag) {
                .html, .body, .div => try self.blocks(i + 1, n.end, &part),
                .head => {
                    var k = i + 1;
                    while (k < n.end) : (k = self.nodes[k].end) if (self.nodes[k].tag != .meta and !(self.nodes[k].tag == .text and spacesOnly(self.nodes[k].value))) return error.Unsupported;
                },
                .p, .h1, .h2, .h3, .h4, .h5, .h6 => {
                    var content: Inline = .{ .out = .{ .a = self.a } };
                    defer content.out.deinit();
                    try self.inlines(i + 1, n.end, &content);
                    if (n.tag != .p) {
                        try part.repeat('#', @backingInt(n.tag) - @backingInt(Tag.h1) + 1);
                        try part.write(" ");
                    }
                    try part.write(content.out.bytes.items);
                },
                .ul, .ol => try self.list(i, &part),
                .table => {
                    var table: Table = .{};
                    try self.rows(i + 1, n.end, false, false, &table, &part);
                    if (table.rows == 0) return error.Unsupported;
                },
                .blockquote => {
                    var inner: Out = .{ .a = self.a };
                    defer inner.deinit();
                    try self.blocks(i + 1, n.end, &inner);
                    var lines = std.mem.splitScalar(u8, inner.bytes.items, '\n');
                    while (lines.next()) |line| {
                        if (part.bytes.items.len != 0) try part.write("\n");
                        try part.write(if (line.len == 0) ">" else "> ");
                        try part.write(line);
                    }
                },
                .pre => {
                    var raw: Out = .{ .a = self.a };
                    defer raw.deinit();
                    try self.rawText(i + 1, n.end, &raw, true);
                    const width = @max(@as(usize, 3), codeWidth(raw.bytes.items));
                    try part.repeat('`', width);
                    try part.write("\n");
                    try part.write(raw.bytes.items);
                    if (!std.mem.endsWith(u8, raw.bytes.items, "\n")) try part.write("\n");
                    try part.repeat('`', width);
                },
                else => return error.Unsupported,
            }
            if (part.bytes.items.len != 0) {
                try o.breakBlock();
                try o.write(part.bytes.items);
            }
            i = n.end;
        }
    }
};

fn convert(a: A, html: []const u8) Error![]u8 {
    if (html.len == 0 or html.len > max_html_bytes or !std.unicode.utf8ValidateSlice(html)) return error.Unsupported;
    for (html) |b| if ((b < 32 and !white(b)) or b == 127) return error.Unsupported;
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(a);
    try parse(a, if (std.mem.startsWith(u8, html, "\xef\xbb\xbf")) html[3..] else html, &nodes);
    var out: Out = .{ .a = a };
    defer out.deinit();
    try (Render{ .a = a, .nodes = nodes.items }).blocks(0, nodes.items.len, &out);
    if (out.bytes.items.len == 0) return error.Unsupported;
    return out.bytes.toOwnedSlice(a);
}

/// Returns one owned replacement, or null without changing the note if the
/// original plain-text paste is a better representation. Only OOM is an error.
pub fn fromHtml(a: A, html: []const u8) error{OutOfMemory}!?[]u8 {
    return convert(a, html) catch |err| switch (err) {
        error.Unsupported => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn exact(a: A, html: []const u8, md: []const u8) !void {
    const value = (try fromHtml(a, html)) orelse return error.TestUnexpectedResult;
    defer a.free(value);
    try std.testing.expectEqualStrings(md, value);
}

test "paste semantic HTML paragraphs CJK emoji spaces list and link as exact Markdown" {
    try exact(std.testing.allocator, "<html><head><meta charset='utf-8'></head><body><!--StartFragment--><h2>运维 🪶</h2><p>甲 <b> 粗体 </b>再接<em>斜体</em>。" ++
        "<a href=\"https://example.test/a(b)?one=2&amp;x=3\" onclick=\"ignored()\">文档</a></p>" ++
        "<ol start='4'><li>一</li><li>二<ul><li>深层</li></ul></li></ol><!--EndFragment--></body></html>", "## 运维 🪶\n\n甲 **粗体** 再接*斜体*。[文档](https://example.test/a%28b%29?one=2&x=3)\n\n4. 一\n5. 二\n\n   - 深层");
}

test "GFM table with explicit headings or a data-only first row" {
    try exact(std.testing.allocator, "<table><thead><tr><th>节点</th><th>备注</th></tr></thead><tbody>\n<tr><td>p3</td><td><p>A|B <b>ok</b></p></td></tr></tbody></table>", "| 节点 | 备注 |\n| --- | --- |\n| p3 | A\\|B **ok** |");
    try exact(std.testing.allocator, "<table><tr><td>1</td><td>2</td></tr><tr><td>3</td><td></td></tr></table>", "|  |  |\n| --- | --- |\n| 1 | 2 |\n| 3 |  |");
}

test "no implicit images or unsafe links, encoded protocol cannot escape scope" {
    try exact(std.testing.allocator, "<p>![read](file:///tmp) &lt;unsafe&gt; &#x1F9B9; <a href='java&#x73;cript:foo'>bad</a> " ++
        "<a href='file:///secret'>file</a> <a href='//other.test'>off</a> <a href='https://example.test/a%20b'>safe</a></p>", "\\!\\[read\\](file:///tmp) \\<unsafe\\> 🦹 bad file off [safe](https://example.test/a%20b)");
}

test "typography span code quotes and nested code fences" {
    try exact(std.testing.allocator, "<div><p><span style='font-style:italic; font-weight:700;color:red'>A</span><br/>B <code>`c</code></p><blockquote><p>abc</p></blockquote><pre><code>a\n```\nb</code></pre></div>", "***A***  \nB `` `c ``\n\n> abc\n\n````\na\n```\nb\n````");
}

test "unsupported hostile or malformed markup returns no partial replacement" {
    const inputs = [_][]const u8{
        "<p>safe</p><script>bad</script>",                                 "<p><img src='file:///secret'></p>",
        "<iframe src='https://example.test'></iframe>",                    "<svg></svg>",
        "<!DOCTYPE html [<!ENTITY x SYSTEM 'file:///secret'>]>",           "<p><span hidden>secret</span></p>",
        "<span style='display:none'>not visible</span>",                   "<table><tr><th>A</th></tr><tr><td rowspan='2'>B</td></tr></table>",
        "<table><tr><td>A</td><td>B</td></tr><tr><td>B</td></tr></table>", "<table><tr><td>A<br>B</td></tr></table>",
        "<p><b>wrong</p></b>",                                             "<p>No end",
        "<p/>",                                                            "<a href='https://a'><a href='https://b'>x</a></a>",
        "\xff",                                                            "<p>\x00</p>",
        "<p>&#xD800;</p>",                                                 "<p>&#0;</p>",
        "<p>&NoSuchEntity;</p>",                                           "<ol reversed><li>a</li></ol>",
        "<pre><span>unsupported styling</span></pre>",                     "<!-- bad",
    };
    for (inputs) |s| {
        const result = try fromHtml(std.testing.allocator, s);
        defer if (result) |v| std.testing.allocator.free(v);
        try std.testing.expect(result == null);
    }
}

test "bounded input, depth, node count and equivalent empty paste" {
    const a = std.testing.allocator;
    for ([_][]const u8{ " ", "<p></p>", "<meta charset='utf8'>" }) |s| try std.testing.expect((try fromHtml(a, s)) == null);
    const huge = try a.alloc(u8, max_html_bytes + 1);
    defer a.free(huge);
    @memset(huge, 'x');
    try std.testing.expect((try fromHtml(a, huge)) == null);
    var deep: Out = .{ .a = a };
    defer deep.deinit();
    for (0..max_depth + 1) |_| try deep.write("<span>");
    try deep.write("x");
    for (0..max_depth + 1) |_| try deep.write("</span>");
    try std.testing.expect((try fromHtml(a, deep.bytes.items)) == null);
    const many = try a.alloc(u8, (max_nodes + 1) * 4);
    defer a.free(many);
    for (0..max_nodes + 1) |i| @memcpy(many[i * 4 ..][0..4], "<br>");
    try std.testing.expect((try fromHtml(a, many)) == null);
}

test "failed allocations never return partial Markdown and release scratch" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exact, .{ "<table><tr><th>x</th></tr><tr><td><a href='https://example.test'><b>&amp;</b></a></td></tr></table>", "| x |\n| --- |\n| [**\\&**](https://example.test) |" });
}

test "spreadsheet geometry is decorative but actual merged nested or ambiguous cells fall back atomically" {
    const a = std.testing.allocator;
    try exact(a, "\xef\xbb\xbf<table><colgroup> \n<col width='90'>\n<col/> </colgroup><tbody><tr><td>\n <p>node-1, rate=3.14</p> \n</td><td>\n<div><em>值</em></div>\n</td></tr></tbody></table>", "|  |  |\n| --- | --- |\n| node-1, rate=3.14 | *值* |");
    for ([_][]const u8{
        "<p>部分文本不应先插入</p><table><tr><td colspan=2>x</td></tr></table>",
        "<table><tr><td><table><tr><td>x</td></tr></table></td></tr></table>",
        "<table><tr><td><p>x</p><p>y</p></td></tr></table>",
        "<table><thead><tr><th>x</th></tr><tr><th>y</th></tr></thead></table>",
        "<table><tr><td>x</td></tr><colgroup><col></colgroup></table>",
        "<table><colgroup><p>not decorative</p></colgroup><tr><td>x</td></tr></table>",
    }) |html| {
        const val = try fromHtml(a, html);
        defer if (val) |v| a.free(v);
        try std.testing.expect(val == null);
    }
}

test "safe links and literal punctuation do not invent source syntax or unnecessarily escape identifiers" {
    try exact(std.testing.allocator, "<p><a href='MAILTO:someone@example.test'>联系</a> p3c0-1 3.14 x=1 C++</p><p>1. not an ordered list</p><p># heading as text</p><p>- bullet as text</p>", "[联系](MAILTO:someone@example.test) p3c0-1 3.14 x=1 C++\n\n1\\. not an ordered list\n\n\\# heading as text\n\n\\- bullet as text");
}

test "converted clipboard replacement respects document identity stale revision and selection and undoes once" {
    const model = @import("text_document.zig");
    const a = std.testing.allocator;
    const original = "头\n\n选择👩‍💻\n\n尾";
    var d = try model.Document.init(a, .{ .library_id = @splat(1), .note_id = @splat(2), .session_id = 3, .session_generation = 4, .lease_epoch = 5 }, 17, original);
    defer d.deinit();
    const mark = d.stamp();
    const selection: model.Selection = .{ .anchor = "头\n\n选择👩‍💻".len, .head = "头\n\n".len };
    try d.setSelection(mark, selection);
    const md = (try fromHtml(a, "<p><b>新🙂</b></p><ol><li>第一项</li></ol>")).?;
    defer a.free(md);
    const edit: model.Replacement = .{ .range = selection.ordered(), .text = md };
    const after = model.Selection.caret(selection.ordered().start + md.len);
    var bad = mark;
    bad.scope.lease_epoch += 1;
    try std.testing.expectError(error.WrongDocument, d.apply(bad, edit, after));
    bad = mark;
    bad.revision -= 1;
    try std.testing.expectError(error.StaleRevision, d.apply(bad, edit, after));
    try std.testing.expectEqual(selection, d.selection);
    try std.testing.expectEqualStrings(original, d.borrowText());
    _ = try d.apply(mark, edit, after);
    try std.testing.expectEqualStrings("头\n\n**新🙂**\n\n1. 第一项\n\n尾", d.borrowText());
    try std.testing.expectEqual(@as(usize, 1), d.previewUndo().?.count());
    _ = (try d.undo(d.stamp())).?;
    try std.testing.expect(d.previewUndo() == null);
    try std.testing.expectEqual(selection, d.selection);
    try std.testing.expectEqualStrings(original, d.borrowText());
}
