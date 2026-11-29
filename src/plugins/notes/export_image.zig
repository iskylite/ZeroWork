//! The shared, inert content-addressed image boundary for Note exports.
//! These helpers grant no file access. The owning document's exporter must
//! authorize a bounded loader against its original library and snapshot.
const std = @import("std");
const A = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Encoded = struct {
    bytes: []u8,
    width: u32,
    height: u32,
};

pub const EncodedLoader = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, A, []const u8, usize) anyerror!?Encoded,
};

pub const RasterBudget = struct { bytes: usize, dimension: usize, pixels: usize };
pub const Raster = struct {
    encoded: []const u8,
    /// Borrowed, immutable premultiplied-last RGBA8, in the same row order
    /// as the existing Note renderer. Owner outlives the closed PDF writer.
    pixels: []const u8,
    width: u32,
    height: u32,
    lease: ?struct {
        context: *anyopaque,
        release: *const fn (*anyopaque) void,
    } = null,

    pub fn deinit(self: Raster) void {
        if (self.lease) |lease| lease.release(lease.context);
    }
};
pub const RasterLoader = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, []const u8, RasterBudget) anyerror!?Raster,
};

pub const Kind = enum { png, jpeg };
const prefix = "assets/";

pub fn kind(path: []const u8) ?Kind {
    if (path.len != prefix.len + 64 + ".png".len or !std.mem.startsWith(u8, path, prefix)) return null;
    for (path[prefix.len..][0..64]) |byte| if (!std.ascii.isDigit(byte) and (byte < 'a' or byte > 'f')) return null;
    return if (std.mem.endsWith(u8, path, ".png")) .png else if (std.mem.endsWith(u8, path, ".jpg")) .jpeg else null;
}

pub fn verify(path: []const u8, bytes: []const u8, width: u32, height: u32, limit: usize) bool {
    const image_kind = kind(path) orelse return false;
    if (bytes.len > limit or width == 0 or height == 0 or width > 8192 or height > 8192) return false;
    const signature: []const u8 = if (image_kind == .png) "\x89PNG\r\n\x1a\n" else "\xff\xd8\xff";
    if (!std.mem.startsWith(u8, bytes, signature)) return false;
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.mem.eql(u8, &hex, path[prefix.len..][0..64]);
}

pub fn verifyRaster(path: []const u8, raster: Raster, budget: RasterBudget) bool {
    if (!verify(path, raster.encoded, raster.width, raster.height, budget.bytes) or
        raster.width > budget.dimension or raster.height > budget.dimension) return false;
    const count = std.math.mul(usize, raster.width, raster.height) catch return false;
    if (count > budget.pixels) return false;
    return raster.pixels.len == (std.math.mul(usize, count, 4) catch return false);
}
