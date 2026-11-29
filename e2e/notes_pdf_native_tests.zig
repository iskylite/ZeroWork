//! Isolated real PDFKit selection/repaint verification for the Quartz writer.
const std = @import("std");
const builtin = @import("builtin");
const pdf = @import("note_pdf_export");

const Probe = extern struct {
    pages: usize,
    occurrences: usize,
    pages_with_text: usize,
    rendered_ink_pixels: usize,
    width: f64,
    height: f64,
    selected_left: f64,
    selected_right: f64,
    selected_bottom: f64,
    selected_top: f64,
    annotations: usize,
    render_left: usize,
    render_right: usize,
    render_min_row: usize,
    render_max_row: usize,
    selection_ink_pixels: usize,
    markers: [125]u8,
    red_pixels: usize,
    blue_pixels: usize,
    red_first_row: usize,
    blue_first_row: usize,
    blue_last_row: usize,
    image_objects: usize,
    max_image_edge: usize,
};
extern fn zw_notes_pdf_fixture_probe([*]const u8, usize, [*]const u8, usize, usize, *Probe) bool;

fn probe(result: pdf.Result, needle: []const u8, index: usize) !Probe {
    var out: Probe = undefined;
    try std.testing.expect(zw_notes_pdf_fixture_probe(result.bytes.ptr, result.bytes.len, needle.ptr, needle.len, index, &out));
    return out;
}

test "native PDF reopens with real CJK text selection and ink, no actions or rasterized page" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const source = "## 章节\r\n\r\n正文 **可以选择** *italic* ~~crossed~~ `x+y` $x^2$\r\n\r\n" ++
        "> 3. [x] 已完成\r\n>    - 里面\r\n>\r\n> ```zig\r\n>\r\n> A < B\r\n>\r\n> SECOND\r\n> ```\r\n\r\n" ++
        "[点击](https://example.invalid/only-text)\r\n\r\n![](https://example.invalid/image.png)\r\n\r\n<!-- <script>不执行</script> -->\r\n\r\n" ++
        "| X | Y |\r\n| --- | --- |\r\n| 1 | 2 |\r\n";
    const result = try pdf.render(a, "中文标题", source, .{});
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), result.pages);
    try std.testing.expectEqual(@as(usize, 3), result.source_fallbacks);
    for ([_][]const u8{ "中文标题", "可以选择", "italic", "crossed", "3. [x] 已完成", "里面", "A < B", "点击", "![](https://example.invalid/image.png)", "<script>不执行</script>", "| 1 | 2 |" }) |token| {
        const actual = try probe(result, token, 0);
        if (actual.occurrences != 1) std.debug.print("PDF selection did not match {s}; occurrences={d}\n", .{ token, actual.occurrences });
        try std.testing.expectEqual(@as(usize, 1), actual.occurrences);
        try std.testing.expectEqual(@as(usize, 0), actual.annotations);
        try std.testing.expect(actual.selected_left >= 52 and actual.selected_right <= actual.width - 51);
        try std.testing.expect(actual.selected_bottom > 51 and actual.selected_top < actual.height - 51);
        try std.testing.expect(actual.rendered_ink_pixels > 100);
        if (actual.selection_ink_pixels < 5) std.debug.print("PDF selection lacks drawn ink for '{s}' at {d},{d}:{d},{d}: {d} pixels\n", .{ token, actual.selected_left, actual.selected_bottom, actual.selected_right, actual.selected_top, actual.selection_ink_pixels });
        try std.testing.expect(actual.selection_ink_pixels >= 5);
        try std.testing.expect(actual.render_left >= 51 and actual.render_right < @as(usize, @intFromFloat(actual.width)) - 49);
        try std.testing.expect(actual.render_max_row - actual.render_min_row > 100);
    }
}

test "native PDF paginates independently of the editor viewport and preserves every marker exactly once" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    for (0..125) |k| {
        var scratch: [320]u8 = undefined;
        const paragraph = try std.fmt.bufPrint(&scratch, "¶p{d:0>3}· 中文分段 abcdefghijklmnopqrstuvwxyz continues here with natural text and a **strong visual run**.\n\n", .{k});
        try source.appendSlice(a, paragraph);
    }
    const result = try pdf.render(a, "Stable page title", source.items, .{ .paper = .letter });
    defer result.deinit(a);
    try std.testing.expect(result.pages >= 4 and result.pages <= 12);
    const middle = try probe(result, "中文分段", result.pages / 2);
    try std.testing.expectEqual(result.pages, middle.pages);
    try std.testing.expectEqual(result.pages, middle.pages_with_text);
    try std.testing.expectEqual(@as(usize, 125), middle.occurrences);
    for (middle.markers) |count| try std.testing.expectEqual(@as(u8, 1), count);
    try std.testing.expectApproxEqAbs(@as(f64, 612), middle.width, 0.1);
    try std.testing.expectApproxEqAbs(@as(f64, 792), middle.height, 0.1);
    try std.testing.expect(middle.rendered_ink_pixels > 2000);
    try std.testing.expectEqual(@as(usize, 1), (try probe(result, "¶p000·", 0)).occurrences);
    try std.testing.expectEqual(@as(usize, 1), (try probe(result, "¶p124·", result.pages - 1)).occurrences);
    try std.testing.expectEqual(@as(usize, 0), middle.annotations);
}

test "native PDF bounds unbroken runs and fails atomically on output, page and input budgets" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    const long_token = "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM";
    const repetitions: [48 * long_token.len]u8 = @bitCast(@as([48][long_token.len]u8, @splat(long_token.*)));
    const many = "BEGIN " ++ repetitions ++ " END-CHECK";
    const result = try pdf.render(a, "wide", "*Italic f*j\n\n" ++ many, .{});
    defer result.deinit(a);
    try std.testing.expect(result.pages <= 3);
    const wrapped = try probe(result, "END-CHECK", result.pages - 1);
    try std.testing.expectEqual(@as(usize, 1), wrapped.occurrences);
    try std.testing.expect(wrapped.render_left >= 51 and wrapped.render_right <= 544);
    const paragraph = "段落 long test paragraph\n\n";
    const long_collection: [180 * paragraph.len]u8 = @bitCast(@as([180][paragraph.len]u8, @splat(paragraph.*)));
    try std.testing.expectError(error.PdfPageLimit, pdf.render(a, "Limited", &long_collection, .{ .limits = .{ .pages = 1 } }));
    try std.testing.expectError(error.PdfPageLimit, pdf.render(a, "Limited", "X", .{ .limits = .{ .pages = 0 } }));
    try std.testing.expectError(error.PdfOutputLimit, pdf.render(a, "Limited", "Y", .{ .limits = .{ .output_bytes = 500 } }));
    try std.testing.expectError(error.PdfBlockLimit, pdf.render(a, "Limited", "YYYYYYYYYYYYYYYYYYYYYYYYYYYYYYYY", .{ .limits = .{ .block_bytes = 16 } }));
    try std.testing.expectError(error.PdfPrintLimit, pdf.render(a, "Limited", "12345678", .{ .limits = .{ .print_bytes = 12 } }));
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.ExportCancelled, pdf.render(a, "Cancelled", "Y", .{ .cancel = &cancel }));
}

extern fn zw_notes_pdf_fixture_encode(bool, usize, usize, [*]const u8, usize, [*]u8, usize) usize;

const ImageFixture = struct {
    pixels: []u8,
    memory: []u8,
    filename: [75]u8,
    width: u32,
    height: u32,
    length: usize,
    accessed: usize = 0,
    releases: usize = 0,
    corrupt: bool = false,
    deny: bool = false,

    fn init(width: u32, height: u32, jpeg: bool) !ImageFixture {
        const a = std.testing.allocator;
        const pixels = try a.alloc(u8, @as(usize, width) * height * 4);
        errdefer a.free(pixels);
        const memory = try a.alloc(u8, 1024 * 1024);
        errdefer a.free(memory);
        for (0..height) |y| {
            const row = pixels[y * width * 4 ..][0 .. width * 4];
            const rgba: [4]u8 = if (y < height / 2) .{ 239, 0, 1, 255 } else .{ 0, 5, 240, 255 };
            for (0..width) |x| row[x * 4 ..][0..4].* = rgba;
        }
        const length = zw_notes_pdf_fixture_encode(jpeg, width, height, pixels.ptr, pixels.len, memory.ptr, memory.len);
        try std.testing.expect(length > 0);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(memory[0..length], &digest, .{});
        return .{
            .pixels = pixels,
            .memory = memory,
            .length = length,
            .filename = "assets/".* ++ std.fmt.bytesToHex(digest, .lower) ++ (if (jpeg) ".jpg" else ".png").*,
            .width = width,
            .height = height,
        };
    }

    fn deinit(self: *ImageFixture) void {
        const a = std.testing.allocator;
        a.free(self.pixels);
        a.free(self.memory);
    }

    fn read(raw: *anyopaque, path: []const u8, budget: pdf.RasterBudget) !?pdf.Raster {
        const self: *ImageFixture = @ptrCast(@alignCast(raw));
        self.accessed += 1;
        if (self.deny or !std.mem.eql(u8, path, &self.filename) or
            self.length > budget.bytes or self.width > budget.dimension or self.height > budget.dimension or
            @as(usize, self.width) * self.height > budget.pixels) return null;
        return .{
            .encoded = self.memory[0 .. self.length - @as(usize, @intFromBool(self.corrupt))],
            .pixels = self.pixels,
            .width = self.width,
            .height = self.height,
            .lease = .{ .context = self, .release = release },
        };
    }

    fn release(raw: *anyopaque) void {
        const self: *ImageFixture = @ptrCast(@alignCast(raw));
        self.releases += 1;
    }

    fn loader(self: *ImageFixture) pdf.RasterLoader {
        return .{ .context = self, .read = read };
    }
};

test "native PDF prints owned PNG with a selectable caption on the next page, fitting aspect and preserving orientation" {
    const a = std.testing.allocator;
    var png = try ImageFixture.init(192, 500, false);
    defer png.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    for (0..22) |_| try source.appendSlice(a, "分页前的正文锚点。\r\n\r\n");
    const image_line = try std.fmt.allocPrint(a, "最后的前置段\r\n![中文图片说明]({s})\r\n之后完整保留。\r\n", .{&png.filename});
    defer a.free(image_line);
    try source.appendSlice(a, image_line);
    const result = try pdf.render(a, "测试图像", source.items, .{ .images = png.loader() });
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), result.images_embedded);
    try std.testing.expectEqual(@as(usize, 0), result.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 1), png.accessed);
    try std.testing.expectEqual(@as(usize, 1), png.releases);
    try std.testing.expectEqual(@as(usize, 2), result.pages);
    const first = try probe(result, "中文图片说明", 0);
    const next = try probe(result, "中文图片说明", 1);
    try std.testing.expect(first.red_pixels == 0 and first.blue_pixels == 0 and first.selection_ink_pixels == 0);
    try std.testing.expectEqual(@as(usize, 0), first.image_objects);
    try std.testing.expectEqual(@as(usize, 1), next.occurrences);
    try std.testing.expectEqual(@as(usize, 1), next.image_objects);
    try std.testing.expectEqual(@as(usize, 500), next.max_image_edge);
    try std.testing.expect(next.selection_ink_pixels > 5 and next.red_pixels > 22_000 and next.blue_pixels > 22_000);
    try std.testing.expect(next.red_first_row < next.blue_first_row and next.blue_last_row - next.red_first_row >= 365);
    try std.testing.expect(next.selected_top < next.height - @as(f64, @floatFromInt(next.blue_last_row)));
    try std.testing.expectEqual(@as(usize, 0), next.annotations);
    try std.testing.expectEqual(@as(usize, 1), (try probe(result, "之后完整保留", 1)).occurrences);
    try std.testing.expectEqual(@as(usize, 0), (try probe(result, &png.filename, 1)).occurrences);
}

test "native PDF downsamples owned JPEG and safely keeps forbidden or over-budget images as inert source" {
    const a = std.testing.allocator;
    var jpeg = try ImageFixture.init(1900, 1000, true);
    defer jpeg.deinit();
    const local = try std.fmt.allocPrint(a, "![有效JPEG]({s})", .{&jpeg.filename});
    defer a.free(local);
    const result = try pdf.render(a, "JPEG", local, .{ .images = jpeg.loader() });
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), result.images_embedded);
    try std.testing.expectEqual(@as(usize, 0), result.source_fallbacks);
    const actual = try probe(result, "有效JPEG", 0);
    try std.testing.expectEqual(@as(usize, 1), actual.image_objects);
    try std.testing.expectEqual(@as(usize, 1600), actual.max_image_edge);
    try std.testing.expect(actual.red_first_row < actual.blue_first_row and actual.red_pixels > 20_000);
    try std.testing.expectEqual(@as(usize, 0), actual.annotations);

    const mixed = try std.fmt.allocPrint(a, "![远端](https://example.invalid/art.jpg)\n\n同行 {s}\n\n{s}", .{ local, local });
    defer a.free(mixed);
    const limited = try pdf.render(a, "Not embedded", mixed, .{ .images = jpeg.loader(), .limits = .{ .image_pixels = 500 } });
    defer limited.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), limited.images_embedded);
    try std.testing.expectEqual(@as(usize, 3), limited.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 2), jpeg.accessed); // neither inline nor remote reached loader
    const literal = try probe(limited, "https://example.invalid/art.jpg", 0);
    try std.testing.expectEqual(@as(usize, 1), literal.occurrences);
    try std.testing.expectEqual(@as(usize, 0), literal.image_objects);

    jpeg.corrupt = true;
    const invalid = try pdf.render(a, "Digest mismatch", local, .{ .images = jpeg.loader() });
    defer invalid.deinit(a);
    try std.testing.expectEqual(@as(usize, 0), invalid.images_embedded);
    try std.testing.expectEqual(@as(usize, 1), invalid.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 2), jpeg.releases); // both the accepted and rejected candidate were released

    jpeg.corrupt = false;
    const repeated = try std.fmt.allocPrint(a, "{s}\r\n\r\n{s}", .{ local, local });
    defer a.free(repeated);
    const budgeted = try pdf.render(a, "Second image exceeds print pixel budget", repeated, .{
        .images = jpeg.loader(),
        .limits = .{ .total_print_image_pixels = 1_400_000 },
    });
    defer budgeted.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), budgeted.images_embedded);
    try std.testing.expectEqual(@as(usize, 1), budgeted.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 4), jpeg.releases);

    // A writer failure must release the raster and expose no partial bytes.
    try std.testing.expectError(error.PdfOutputLimit, pdf.render(a, "Refused", local, .{
        .images = jpeg.loader(),
        .limits = .{ .output_bytes = 32 },
    }));
    try std.testing.expectEqual(@as(usize, 5), jpeg.releases);
}

extern fn zw_notes_pdf_fixture_longest_rule([*]const u8, usize, usize, f64, f64, f64, f64) usize;

fn occurrenceAt(r: pdf.Result, token: []const u8, page: usize) !Probe {
    const b = try probe(r, token, page);
    if (b.occurrences != 1 or b.selection_ink_pixels < 2)
        std.debug.print("missing real selection on page {d}: {s}, count={d}, selected ink={d}\n", .{ page + 1, token, b.occurrences, b.selection_ink_pixels });
    try std.testing.expectEqual(@as(usize, 1), b.occurrences);
    try std.testing.expect(b.selection_ink_pixels >= 2);
    try std.testing.expectEqual(@as(usize, 0), b.annotations);
    try std.testing.expectEqual(@as(usize, 0), b.image_objects);
    try std.testing.expect(b.selected_left >= 52 and b.selected_right <= b.width - 51 and b.selected_bottom > 51 and b.selected_top < b.height - 51);
    return b;
}

test "native PDF prints inline and block fractions and two distinct selectable vector diagrams across a page break" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(a);
    try data.appendSlice(a, "开头正文 $\\frac{\\text{分子甲}}{\\text{分母乙}}$ 后续正文。\n\n" ++
        "```mermaid\nflowchart LR\nA[甲起点] -->|决策| B(甲终点)\n```\n\n" ++
        "$$\\sqrt{\\text{平方根}}$$\n\n");
    for (0..19) |_| try data.appendSlice(a, "分页正文。\n\n");
    try data.appendSlice(a, "第二图之前。\r\n\r\n~~~mermaid\r\ngraph TD\r\nA{乙起点} -.-> B((乙终点))\r\n~~~\r\n\r\n" ++
        "第二图之后。\n\n~~~math\n\\frac{\\text{上层丙}}{\\text{下层丁}}\n~~~\n\n" ++
        "~~~mermaid\nsequenceDiagram\nA->>B: unsupported\n~~~\n\n尾部正文。");
    const frozen = try a.dupe(u8, data.items);
    defer a.free(frozen);
    const result = try pdf.render(a, "几何验收", data.items, .{});
    defer result.deinit(a);
    try std.testing.expectEqualSlices(u8, frozen, data.items);
    try std.testing.expectEqual(@as(usize, 1), result.source_fallbacks);
    try std.testing.expectEqual(@as(usize, 2), result.pages);
    const numerator = try occurrenceAt(result, "分子甲", 0);
    const denominator = try occurrenceAt(result, "分母乙", 0);
    const before = try occurrenceAt(result, "开头正文", 0);
    const after = try occurrenceAt(result, "后续正文", 0);
    try std.testing.expect(before.selected_right + 1 < numerator.selected_left);
    try std.testing.expect(after.selected_left > denominator.selected_right + 1);
    // PDFKit may group the numerator with adjacent prose into one typographic
    // line; compare centers, not touching selection boxes, and inspect actual ink.
    const num_center = (numerator.selected_bottom + numerator.selected_top) * 0.5;
    const den_center = (denominator.selected_bottom + denominator.selected_top) * 0.5;
    try std.testing.expect(num_center - den_center > 7);
    try std.testing.expect(@abs(numerator.selected_left - denominator.selected_left) < 3);
    try std.testing.expectApproxEqAbs(before.selected_bottom, after.selected_bottom, 0.5);
    // Reopen and actually raster the *gap* between the glyph runs: a vector fraction bar crosses it.
    const bar = zw_notes_pdf_fixture_longest_rule(result.bytes.ptr, result.bytes.len, 0, numerator.selected_left - 2, den_center + 1, numerator.selected_right + 2, num_center - 1);
    try std.testing.expect(bar >= 12); // in PDF points
    const left = try occurrenceAt(result, "甲起点", 0);
    const right = try occurrenceAt(result, "甲终点", 0);
    try std.testing.expect(left.selected_right + 30 < right.selected_left);
    _ = try occurrenceAt(result, "决策", 0);
    _ = try occurrenceAt(result, "平方根", 0);
    const t = try occurrenceAt(result, "乙起点", 1);
    const b = try occurrenceAt(result, "乙终点", 1);
    try std.testing.expect(t.selected_bottom > b.selected_top + 25);
    try std.testing.expectApproxEqAbs(t.selected_left, b.selected_left, 2);
    try std.testing.expect((try probe(result, "乙起点", 0)).selection_ink_pixels == 0);
    try std.testing.expect((try probe(result, "甲终点", 1)).selection_ink_pixels == 0);
    for ([_][]const u8{ "上层丙", "下层丁", "第二图之后", "sequenceDiagram", "A->>B: unsupported", "尾部正文" }) |token|
        _ = try occurrenceAt(result, token, 1);
    // Prove an actual boundary, not just that some prose and figures occupy two pages.
    // This marker is on the first sheet with less room than the complete second diagram.
    const prior = try occurrenceAt(result, "第二图之前", 0);
    try std.testing.expect(prior.selected_bottom > 55 and prior.selected_bottom - 55 < t.selected_top - b.selected_bottom);
    for ([_][]const u8{ "\\frac", "flowchart LR", "graph TD", "\\sqrt", "ï¿¼" }) |token|
        try std.testing.expectEqual(@as(usize, 0), (try probe(result, token, 0)).occurrences);
}

test "native PDF falls back visibly for blocked math and Mermaid, nested fences and exhausted geometry budgets" {
    const a = std.testing.allocator;
    const body = "$\\href{x}{y}$\n\n> ```mermaid\n> graph TD\n> A-->B\n> ```\n\n" ++
        "~~~mermaid\r\ngraph LR\r\nA-->B\r\nclick A \"https://example.invalid\"\r\n~~~\r\n\r\n" ++
        "```mermaid\nflowchart LR\nA[后备起点] --> B[后备终点]\n```\n\n$z^2$";
    const result = try pdf.render(a, "Inert", body, .{ .limits = .{ .vector_marks = 0 } });
    defer result.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), result.source_fallbacks);
    for ([_][]const u8{ "$\\href{x}{y}$", "后备起点", "click A \"https://example.invalid\"", "$z^2$" }) |token| _ = try occurrenceAt(result, token, 0);
    const allowed = try pdf.render(a, "Restricted data", body, .{});
    defer allowed.deinit(a);
    try std.testing.expectEqual(@as(usize, 2), allowed.source_fallbacks);
    _ = try occurrenceAt(allowed, "$\\href{x}{y}$", 0);
    _ = try occurrenceAt(allowed, "click A \"https://example.invalid\"", 0);
    _ = try occurrenceAt(allowed, "后备起点", 0);
}

test "wrapped inline math moves as a whole to a new selectable line and never steals prose or links" {
    const a = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    // Choose the prefix by the installed CoreText font's actual PDF selection,
    // not an assumption about a particular SDK's default system font advance.
    var crossed = false;
    for (36..55) |n| {
        line.clearRetainingCapacity();
        for (0..n) |_| try line.append(a, 'W');
        try line.appendSlice(a, " 锚点甲 $\\frac{\\text{宽分子测试}}{\\text{宽分母测试}}$ 后接乙 [标签丙](https://example.invalid/)");
        const r = try pdf.render(a, "折行", line.items, .{});
        defer r.deinit(a);
        try std.testing.expectEqual(@as(usize, 0), r.source_fallbacks);
        const prefix = try occurrenceAt(r, "锚点甲", 0);
        const up = try occurrenceAt(r, "宽分子测试", 0);
        const down = try occurrenceAt(r, "宽分母测试", 0);
        const following = try occurrenceAt(r, "后接乙", 0);
        _ = try occurrenceAt(r, "标签丙", 0);
        if (up.selected_left < prefix.selected_left - 30 and prefix.selected_bottom > up.selected_top) {
            crossed = true;
            try std.testing.expectApproxEqAbs(up.selected_left, down.selected_left, 2);
            try std.testing.expect(following.selected_left > down.selected_right);
            try std.testing.expect(down.selected_top < up.selected_top);
            break;
        }
    }
    try std.testing.expect(crossed);
}

test "diagram budget exhaustion retains the second original and neither receives active actions" {
    const a = std.testing.allocator;
    const r = try pdf.render(a, "预算", "```mermaid\ngraph TD\nA[甲节点] --> B[乙节点]\n```\n\n~~~mermaid\ngraph LR\nC[丙节点] --> D[丁节点]\n~~~", .{ .limits = .{ .diagram_attempts = 1 } });
    defer r.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), r.source_fallbacks);
    for ([_][]const u8{ "甲节点", "乙节点", "graph LR", "C[丙节点] --> D[丁节点]" }) |token| _ = try occurrenceAt(r, token, 0);
    try std.testing.expectEqual(@as(usize, 0), (try probe(r, "graph TD", 0)).occurrences);
}
