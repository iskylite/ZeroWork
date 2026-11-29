// CLI fixture only; the application never imports this test producer.
const std = @import("std");
const html = @import("note_html_export");
const red_png = "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" ++
    "\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
    "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x00\x05\x00\x01\xff\x89\x99\x3d\x1d" ++
    "\x00\x00\x00\x00IEND\xae\x42\x60\x82";

const Fixture = struct {
    fn load(_: *anyopaque, a: std.mem.Allocator, _: []const u8, maximum: usize) !?html.Image {
        if (maximum < red_png.len) return null;
        return .{ .bytes = try a.dupe(u8, red_png), .width = 1, .height = 1 };
    }
};

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const target = args.next() orelse return error.MissingFixturePath;
    if (args.next() != null or !std.fs.path.isAbsolute(target)) return error.InvalidFixturePath;
    const a = init.gpa;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(red_png, &digest, .{});
    const hash = std.fmt.bytesToHex(digest, .lower);
    const note = try std.fmt.allocPrint(a, "# 中文 笔记\n\n**中文正文** $x^2$\n\n$$\\frac{{1}}{{2}}$$\n\n" ++
        "$\\text{{</mtext><img>}}$\n\n$\\unknown$\n\n" ++
        "~~~mermaid\nflowchart LR\nA[起点] -->|文本| B(目的)\n~~~\n\n" ++
        "~~~mermaid\nsequenceDiagram\nA->>B: 不支持\n~~~\n\n![红色合成图](assets/{s}.png)\n\n" ++
        "![不加载](https://example.invalid/never-load.png)\n\n<!-- <script>不要执行</script> -->\n", .{&hash});
    defer a.free(note);
    var fixture: Fixture = .{};
    const output = try html.render(a, "离线合成笔记", note, .{ .assets = .{ .context = &fixture, .read = Fixture.load } });
    defer output.deinit(a);
    const destination = try std.Io.Dir.openDirAbsolute(init.io, std.fs.path.dirname(target) orelse return error.InvalidFixturePath, .{ .follow_symlinks = false });
    defer destination.close(init.io);
    try html.publishNew(init.io, destination, std.fs.path.basename(target), output.bytes, null);
}
