//! Tests that require a live Metal device.
//!
//! Keep this root separate from `render.zig`: `zig build test-headless` must be
//! runnable in a macOS session without a Metal device or WindowServer, while
//! `zig build test-metal` is a deliberate infrastructure contract.

const std = @import("std");
const gpu = @import("gpu");
const text = @import("text");
const atlas_mod = @import("glyph_atlas.zig");
const text_renderer_mod = @import("text_renderer.zig");

comptime {
    _ = @import("sdf_gpu_bench.zig");
    _ = @import("glass_material_tests.zig");
    _ = @import("packed_glyph_tests.zig");
}

const GlyphAtlas = atlas_mod.GlyphAtlas;
const PageFormat = atlas_mod.PageFormat;
const packSubpixelBin = atlas_mod.packSubpixelBin;

test "path slot rollback preserves distinct native buffer owners for retry" {
    const raw = gpu.Backend.metal_bindings.metal_create_system_default_device() orelse
        return error.MetalDeviceUnavailable;
    var device = gpu.Backend.Device{ .raw_device = raw, .features = .{}, .limits = .{} };
    defer device.deinit();
    var path = try @import("path_renderer.zig").PathRenderer.init(std.testing.allocator, &device);
    defer path.deinit();
    path.vertex_buffer = try device.createBuffer(std.testing.allocator, .{ .size = 256, .usage = .{ .vertex = true } });
    path.vertex_buffer_capacity = 256;
    path.parked_buffers[1] = try device.createBuffer(std.testing.allocator, .{ .size = 512, .usage = .{ .vertex = true } });
    path.parked_capacities[1] = 512;
    const previous = path.vertex_buffer.?.raw;
    const retry = path.parked_buffers[1].?.raw;
    path.restoreFrameBufferSlot(1);
    try std.testing.expectEqual(retry, path.vertex_buffer.?.raw);
    path.restoreFrameBufferSlot(0);
    try std.testing.expectEqual(previous, path.vertex_buffer.?.raw);
    try std.testing.expectEqual(retry, path.parked_buffers[1].?.raw);
    try std.testing.expectEqual(@as(usize, 256), path.vertex_buffer_capacity);
    try std.testing.expectEqual(@as(usize, 512), path.parked_capacities[1]);
    try std.testing.expect(path.parked_buffers[0] == null);
    path.restoreFrameBufferSlot(0); // Idempotent restoration cannot duplicate an owner.
    try std.testing.expect(path.parked_buffers[0] == null);
}

test "atlas first-page failure releases native sampler owners and permits clean retry" {
    const raw_device = gpu.Backend.metal_bindings.metal_create_system_default_device() orelse
        return error.MetalDeviceUnavailable;
    var device = gpu.Backend.Device{ .raw_device = raw_device, .features = .{}, .limits = .{} };
    defer device.deinit();
    device.fail_next_texture_for_testing = true;
    try std.testing.expectError(error.TextureCreationFailed, GlyphAtlas.init(std.testing.allocator, &device));
    try std.testing.expectEqual(@as(usize, 2), device.sampler_count);
    try std.testing.expectEqual(@as(usize, 0), device.samplers_live_for_testing);
    {
        var atlas = try GlyphAtlas.init(std.testing.allocator, &device);
        defer atlas.deinit();
        try std.testing.expectEqual(@as(u32, 1), atlas.page_count);
        try std.testing.expectEqual(@as(usize, 2), device.samplers_live_for_testing);
    }
    try std.testing.expectEqual(@as(usize, 0), device.samplers_live_for_testing);
}

test "metal preflight + atlas: color and grayscale pages coexist" {
    const testing = std.testing;
    const mtl = gpu.Backend.metal_bindings;

    // A missing device is an infrastructure failure for `test-metal`, not a
    // skipped unit test hidden inside the deterministic suite.
    const raw_device = mtl.metal_create_system_default_device() orelse
        return error.MetalDeviceUnavailable;
    var device = gpu.Backend.Device{
        .raw_device = raw_device,
        .features = .{},
        .limits = .{},
    };
    defer device.deinit();

    var atlas = try GlyphAtlas.init(testing.allocator, &device);
    defer atlas.deinit();

    try testing.expectEqual(@as(u32, 1), atlas.page_count);
    try testing.expectEqual(PageFormat.gray, atlas.getPageFormat(0).?);

    var fs = try text.FontSystem.init(testing.allocator, @import("std").testing.io);
    defer fs.deinit();
    const helvetica = try fs.findFont(.{ .family = "Helvetica", .size = 32 });
    defer helvetica.deinit();
    const emoji = try fs.findFont(.{ .family = "Apple Color Emoji", .size = 32 });
    defer emoji.deinit();

    const gray_region = try atlas.getOrInsert(helvetica, helvetica.glyphIndexForCodepoint('A'));
    try testing.expect(gray_region.width > 0);
    try testing.expect(!gray_region.is_color);
    try testing.expectEqual(PageFormat.gray, atlas.getPageFormat(gray_region.page_index).?);

    const emoji_glyph = emoji.glyphIndexForCodepoint(0x1F600);
    try testing.expect(emoji_glyph != 0);
    const color_region = try atlas.getOrInsert(emoji, emoji_glyph);
    try testing.expect(color_region.width > 0);
    try testing.expect(color_region.is_color);
    try testing.expectEqual(PageFormat.color, atlas.getPageFormat(color_region.page_index).?);
    try testing.expect(color_region.page_index != gray_region.page_index);

    try testing.expectEqual(@as(u32, 2), atlas.page_count);
    try testing.expectEqual(GlyphAtlas.PAGE_BYTES * 5, atlas.bytesUsed());

    const cache_before = atlas.getCacheSize();
    const same = try atlas.getOrInsertSubpixel(emoji, emoji_glyph, packSubpixelBin(2, 0));
    try testing.expectEqual(cache_before, atlas.getCacheSize());
    try testing.expectEqual(color_region.page_index, same.page_index);
    try testing.expect(same.is_color);
}

test "metal atlas: a scale change creates a new physical glyph entry" {
    const testing = std.testing;

    var inst = try gpu.Backend.Instance.init(testing.allocator, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer testing.allocator.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(testing.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();

    var atlas = try GlyphAtlas.init(testing.allocator, &dq.device);
    defer atlas.deinit();

    var fs = try text.FontSystem.init(testing.allocator, @import("std").testing.io);
    defer fs.deinit();
    const font = try fs.findFont(.{ .family = "Helvetica", .size = 32 });
    defer font.deinit();
    const glyph = font.glyphIndexForCodepoint('M');
    try testing.expect(glyph != 0);

    font.setScaleFactor(1.0);
    const one_x = try atlas.getOrInsert(font, glyph);
    const entries_after_1x = atlas.getCacheSize();
    try testing.expect(entries_after_1x >= 1);
    _ = try atlas.getOrInsert(font, glyph);
    try testing.expectEqual(entries_after_1x, atlas.getCacheSize());

    font.setScaleFactor(2.0);
    const two_x = try atlas.getOrInsert(font, glyph);
    try testing.expectEqual(entries_after_1x + 1, atlas.getCacheSize());
    try testing.expect(two_x.width > one_x.width);

    font.setScaleFactor(1.0);
    _ = try atlas.getOrInsert(font, glyph);
    try testing.expectEqual(entries_after_1x + 1, atlas.getCacheSize());

    const bin = packSubpixelBin(1, 2);
    const before_sub = atlas.getCacheSize();
    _ = try atlas.getOrInsertSubpixel(font, glyph, bin);
    const after_sub_1x = atlas.getCacheSize();
    try testing.expectEqual(before_sub + 1, after_sub_1x);
    _ = try atlas.getOrInsertSubpixel(font, glyph, bin);
    try testing.expectEqual(after_sub_1x, atlas.getCacheSize());

    font.setScaleFactor(2.0);
    _ = try atlas.getOrInsertSubpixel(font, glyph, bin);
    try testing.expectEqual(after_sub_1x + 1, atlas.getCacheSize());
}

test "metal command encoder rejects stale pass generations across render and blit" {
    const testing = std.testing;

    var inst = try gpu.Backend.Instance.init(testing.allocator, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer testing.allocator.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(testing.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();

    const texture_desc: gpu.TextureDescriptor = .{
        .size = .{ .width = 8, .height = 8 },
        .format = .bgra8_unorm,
        .usage = .{ .render_attachment = true, .copy_src = true, .copy_dst = true },
    };
    var source = try dq.device.createTexture(testing.allocator, texture_desc);
    defer source.destroy();
    var destination = try dq.device.createTexture(testing.allocator, texture_desc);
    defer destination.destroy();

    var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
    errdefer encoder.deinit();
    var source_view = source.binding().createView();
    defer source_view.destroy();

    var render_pass = try encoder.beginRenderPass(.{
        .color_attachments = &.{.{
            .view = source_view,
            .load_op = .clear,
            .store_op = .store,
            .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        }},
    });
    var stale_render_alias = render_pass;
    try testing.expect(render_pass.isActive());
    try testing.expect(stale_render_alias.isActive());
    try testing.expectError(error.InvalidEncoderState, encoder.finish());
    render_pass.end();
    try testing.expect(!render_pass.isActive());
    try testing.expect(!stale_render_alias.isActive());

    var blit_pass = try encoder.beginBlitPass();
    try testing.expect(blit_pass.isActive());
    // The old render alias must remain invalid even when Metal reuses an
    // Objective-C encoder address for this different pass kind.
    try testing.expect(!stale_render_alias.isActive());
    try blit_pass.copyTextureRegion(source.binding(), 0, 0, 8, 8, destination.binding(), 0, 0);
    blit_pass.end();
    try testing.expect(!blit_pass.isActive());

    var destination_view = destination.binding().createView();
    defer destination_view.destroy();
    var second_render_pass = try encoder.beginRenderPass(.{
        .color_attachments = &.{.{
            .view = destination_view,
            .load_op = .load,
            .store_op = .store,
            .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        }},
    });
    try testing.expect(second_render_pass.isActive());
    try testing.expect(!stale_render_alias.isActive());
    second_render_pass.end();

    var command_buffer = try encoder.finish();
    command_buffer.deinit();
}

test "metal text renderer: direct_animated 坐标连续无吸附, static 双侧吸附幂等" {
    const testing = std.testing;
    const mtl = gpu.Backend.metal_bindings;

    const raw_device = mtl.metal_create_system_default_device() orelse
        return error.MetalDeviceUnavailable;
    var device = gpu.Backend.Device{
        .raw_device = raw_device,
        .features = .{},
        .limits = .{},
    };
    defer device.deinit();

    // init compiles text.metal from embedded source, also verifies shader side changes of
    // shader_snap field.
    var tr = try text_renderer_mod.TextRenderer.init(testing.allocator, &device);
    defer tr.deinit();
    tr.setViewport(800, 600, 2.0); // 2x DPR: half-pixel snapping observable.

    var fs = try text.FontSystem.init(testing.allocator, @import("std").testing.io);
    defer fs.deinit();
    const font = try fs.findFont(.{ .family = "Helvetica", .size = 16 });
    defer font.deinit();

    const white = text_renderer_mod.Color.WHITE;
    const frac_x: f32 = 10.37;
    const frac_y: f32 = 20.13;

    // -- Static path: CPU snap to physical pixels + shader_snap=1 (shader round idempotent) --
    try tr.drawTextWithOptions("Hello", frac_x, frac_y, font, white, 16, false, null, false, true, 0);
    const static_nearest = tr.instances_nearest.items.len;
    const static_linear = tr.instances_linear.items.len;
    try testing.expect(static_nearest + static_linear > 0);
    for (tr.instances_nearest.items) |inst| {
        try testing.expect(inst.metadata.snaps());
        // CPU already snapped by round(x*scale)/scale -> position*scale should be integer
        const px = inst.position[0] * 2.0;
        const py = inst.position[1] * 2.0;
        try testing.expectApproxEqAbs(@round(px), px, 1e-3);
        try testing.expectApproxEqAbs(@round(py), py, 1e-3);
    }
    for (tr.instances_linear.items) |inst| {
        try testing.expect(inst.metadata.snaps());
    }

    // -- Animated path (direct_animated): continuous coords + shader_snap=0 --
    const anim_base_nearest = tr.instances_nearest.items.len;
    const anim_base_linear = tr.instances_linear.items.len;
    try tr.drawTextWithOptions("Hello", frac_x, frac_y, font, white, 16, false, null, true, false, 0);
    // force_linear -> all go in linear list
    try testing.expectEqual(anim_base_nearest, tr.instances_nearest.items.len);
    const anim_a_start = anim_base_linear;
    const anim_a_len = tr.instances_linear.items.len - anim_a_start;
    try testing.expect(anim_a_len > 0);
    for (tr.instances_linear.items[anim_a_start..]) |inst| {
        try testing.expect(!inst.metadata.snaps());
    }

    // same text translated sub-pixel 0.3px redraw: per-glyph position difference must be exactly
    // 0.3 (rounding either side discretizes 0.3 into 0 or 0.5 mix -> kerning jitter)
    const shift: f32 = 0.3;
    const b_start = tr.instances_linear.items.len;
    try tr.drawTextWithOptions("Hello", frac_x + shift, frac_y, font, white, 16, false, null, true, false, 0);
    const anim_b_len = tr.instances_linear.items.len - b_start;
    try testing.expectEqual(anim_a_len, anim_b_len);
    var gi: usize = 0;
    while (gi < anim_a_len) : (gi += 1) {
        const ia = tr.instances_linear.items[anim_a_start + gi];
        const ib = tr.instances_linear.items[b_start + gi];
        try testing.expectApproxEqAbs(ia.position[0] + shift, ib.position[0], 1e-3);
        try testing.expectApproxEqAbs(ia.position[1], ib.position[1], 1e-3);
    }
}

test "metal text renderer: overflow instance pool 同帧累加、跨帧复用不重建" {
    const testing = std.testing;

    var inst_gpu = try gpu.Backend.Instance.init(testing.allocator, .{});
    defer inst_gpu.deinit();
    const adapters = try inst_gpu.enumerateAdapters();
    defer testing.allocator.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(testing.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();

    var tr = try text_renderer_mod.TextRenderer.init(testing.allocator, &dq.device);
    defer tr.deinit();

    const GlyphInstance = std.meta.Elem(@TypeOf(tr.instances_nearest.items));
    const glyph = GlyphInstance{
        .position = .{ 0, 0 },
        .size = .{ 1, 1 },
        .uv_rect = @FieldType(GlyphInstance, "uv_rect").init(.{ 0, 0, 0, 0 }),
        .color = .{ 1, 1, 1, 1 },
    };
    // instance capacity of main instance buffer (inferred from buffer bytes, independent of private
    // constants)
    const max_instances: usize = @intCast(tr.instance_buffers[0].size / @sizeOf(GlyphInstance));

    var target = try dq.device.createTexture(testing.allocator, .{
        .size = .{ .width = 8, .height = 8 },
        .format = .bgra8_unorm,
        .usage = .{ .render_attachment = true },
    });
    defer target.destroy();
    var view = target.binding().createView();
    defer view.destroy();

    var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);

    const pass_desc: gpu.RenderPassDescriptor = .{
        .color_attachments = &.{.{
            .view = view,
            .load_op = .clear,
            .store_op = .store,
            .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        }},
    };

    // -- Frame A: overflow 8192 instances, allocate pool buffer for current slot --
    tr.beginFrame(8, 8, 1.0);
    try tr.instances_nearest.appendNTimes(testing.allocator, glyph, max_instances + 8192);
    {
        var pass = try encoder.beginRenderPass(pass_desc);
        try tr.endFrame(&pass);
        pass.end();
    }
    const slot = tr.current_buffer;
    try testing.expect(tr.overflow_buffers[slot] != null);
    const raw0 = tr.overflow_buffers[slot].?.raw;
    const cap0 = tr.overflow_capacities[slot];
    try testing.expectEqual(@sizeOf(GlyphInstance) * 8192, cap0);
    try testing.expectEqual(@sizeOf(GlyphInstance) * 8192, tr.overflow_write_offset);

    // -- idle BUFFER_COUNT-1 frames, wrap to same slot --
    var i: usize = 0;
    while (i < tr.overflow_buffers.len - 1) : (i += 1) {
        tr.beginFrame(8, 8, 1.0);
        var pass = try encoder.beginRenderPass(pass_desc);
        try tr.endFrame(&pass);
        pass.end();
    }

    // -- Frame C (same slot): smaller overflow must reuse existing buffer, don't create new --
    tr.beginFrame(8, 8, 1.0);
    try testing.expectEqual(slot, tr.current_buffer);
    try testing.expectEqual(@as(usize, 0), tr.overflow_write_offset);
    try tr.instances_nearest.appendNTimes(testing.allocator, glyph, max_instances + 4096);
    {
        var pass = try encoder.beginRenderPass(pass_desc);
        try tr.endFrame(&pass);
        // second flush in same frame: main buffer full, all go overflow path and accumulate in pool
        try tr.instances_nearest.appendNTimes(testing.allocator, glyph, 4096);
        try tr.flush(&pass);
        pass.end();
    }
    try testing.expectEqual(raw0, tr.overflow_buffers[slot].?.raw);
    try testing.expectEqual(cap0, tr.overflow_capacities[slot]);
    try testing.expectEqual(@sizeOf(GlyphInstance) * 8192, tr.overflow_write_offset);

    var command_buffer = try encoder.finish();
    command_buffer.deinit();
}

test "metal command encoder deinit ends a pass abandoned by an error path" {
    // AppRenderer.frame after beginRenderPass any `try` failure, only errdefer gpu_encoder.deinit()
    // left. deinit must endEncoding + release that live pass, or encoder leaks and command buffer
    // with unended encoder freed (Metal validation: MTL_DEBUG_LAYER=1 asserts crash).
    const testing = std.testing;

    var inst = try gpu.Backend.Instance.init(testing.allocator, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer testing.allocator.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(testing.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();

    var target = try dq.device.createTexture(testing.allocator, .{
        .size = .{ .width = 8, .height = 8 },
        .format = .bgra8_unorm,
        .usage = .{ .render_attachment = true, .copy_src = true },
    });
    defer target.destroy();
    var view = target.binding().createView();
    defer view.destroy();

    for (0..2) |kind| {
        var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
        if (kind == 0) {
            const pass = try encoder.beginRenderPass(.{
                .color_attachments = &.{.{
                    .view = view,
                    .load_op = .clear,
                    .store_op = .store,
                    .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
                }},
            });
            try testing.expect(pass.isActive());
        } else {
            const pass = try encoder.beginBlitPass();
            try testing.expect(pass.isActive());
        }
        try testing.expect(encoder.active_pass_raw != null);
        encoder.deinit(); // pass never ended
    }
}

test "175 percent drawable edges and encoded UNORM blending are exact" {
    var instance = try gpu.Backend.Instance.init(std.testing.allocator, .{});
    defer instance.deinit();
    const adapters = try instance.enumerateAdapters();
    defer std.testing.allocator.free(adapters);
    defer for (adapters) |*adapter| adapter.deinit();
    var dq = try adapters[0].requestDevice(std.testing.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    try @import("drawable_extent_contract.zig").run(std.testing.allocator, &dq.device, &dq.queue);
}

extern "c" fn zenit_test_fractional_layer(*f64, *f64) ?*anyopaque;
extern "c" fn zenit_test_fractional_layer_reset(*anyopaque, f64, f64) void;
extern "c" fn zenit_test_fractional_layer_destroy(*anyopaque) void;
extern "c" fn zenit_test_write_bgra8([*:0]const u8, [*]u8, u32, u32) void;

test "fractional Cocoa bounds use acquired Metal texture extent" {
    const allocator = std.testing.allocator;
    var width: f64 = 0;
    var height: f64 = 0;
    const layer = zenit_test_fractional_layer(&width, &height) orelse return error.MetalDeviceUnavailable;
    defer zenit_test_fractional_layer_destroy(layer);
    const raw = gpu.Backend.metal_bindings.metal_create_system_default_device() orelse return error.MetalDeviceUnavailable;
    var device = gpu.Backend.Device{ .raw_device = raw, .features = .{}, .limits = .{} };
    defer device.deinit();
    var queue = gpu.Backend.Queue{ .raw = gpu.Backend.metal_bindings.metal_device_new_command_queue(raw) orelse return error.MetalQueueUnavailable };
    defer queue.deinit();
    var surface = gpu.Backend.Surface.init(layer);
    defer surface.deinit();
    try surface.configure(allocator, &device, .{ .width = 800, .height = 600, .format = .bgra8_unorm, .usage = .color_target_and_read });
    const Encoder = @import("command_encoder.zig").RenderCommandEncoder;
    var sdf = try @import("sdf_renderer.zig").SdfRenderer.init(allocator, &device);
    defer sdf.deinit();
    var text_renderer = try text_renderer_mod.TextRenderer.init(allocator, &device);
    defer text_renderer.deinit();
    var pool = @import("offscreen_texture.zig").OffscreenTexturePool{};
    defer pool.deinit();
    var persistent = @import("command_encoder.zig").PersistentGpuCache{};
    defer persistent.deinit();
    persistent.path_renderer = try @import("path_renderer.zig").PathRenderer.init(allocator, &device);
    var encoder = Encoder.init(&sdf, &text_renderer, &pool, &persistent);
    defer encoder.deinit();
    for ([_]f64{ 400.2, 400.4, 400.75, 401.1 }, 0..) |logical_width, index| {
        width = logical_width;
        zenit_test_fractional_layer_reset(layer, width, height);
        var target = try surface.acquireTexture(allocator);
        defer target.deinit();
        const bindings = gpu.Backend.metal_bindings;
        const actual_w = bindings.metal_texture_get_width(target.texture.raw);
        const actual_h = bindings.metal_texture_get_height(target.texture.raw);
        try std.testing.expectEqual(actual_w, target.texture.size.width);
        try std.testing.expectEqual(actual_h, target.texture.size.height);
        encoder.beginFrame(@floatCast(width), @floatCast(height), 2);
        encoder.setDrawableExtent(actual_w, actual_h);
        try std.testing.expectEqual([2]u32{ actual_w, actual_h }, encoder.drawable_extent);
        try std.testing.expectEqual(@as(f32, @floatFromInt(actual_w)), encoder.sdf_renderer.viewport_width);
        try std.testing.expectEqual(@as(f32, @floatFromInt(actual_h)), encoder.text_renderer.viewport_height);
        var staging = try device.createTexture(allocator, .{ .size = target.texture.size, .format = .bgra8_unorm, .memory = .host_upload, .usage = .{ .copy_dst = true, .copy_src = true } });
        defer staging.destroy();
        var command_encoder = try gpu.Backend.CommandEncoder.init(&queue);
        var view = target.texture.binding().createView();
        defer view.destroy();
        var pass = try command_encoder.beginRenderPass(.{ .color_attachments = &.{.{ .view = view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 32.0 / 255.0, .g = 32.0 / 255.0, .b = 32.0 / 255.0, .a = 1 } }} });
        encoder.render_pass = &pass;
        encoder.applyOffscreenTargetViewport();
        var points = [_]f32{ -2, -2, @floatCast(width + 2), -2, @floatCast(width + 2), @floatCast(height + 2), -2, @floatCast(height + 2) };
        var path = &persistent.path_renderer.?;
        path.setRectClip(.{ 0, 0, @floatCast(width), @floatCast(height) });
        _ = try path.addFillPath(&.{@import("path_tessellator.zig").Contour{ .vertices = &points, .closed = true }}, .{ 240.0 / 255.0, 240.0 / 255.0, 240.0 / 255.0, 0.5 }, 0, 0);
        try path.flush(&pass);
        pass.end();
        encoder.render_pass = null;
        var blit = try command_encoder.beginBlitPass();
        try blit.copyTextureRegion(target.texture.binding(), 0, 0, actual_w, actual_h, staging.binding(), 0, 0);
        blit.end();
        var command = try command_encoder.finish();
        defer command.deinit();
        command.submit();
        command.waitUntilCompleted();
        const bytes = try allocator.alloc(u8, @as(usize, actual_w) * actual_h * 4);
        defer allocator.free(bytes);
        try staging.readBgra8(actual_w, actual_h, bytes, actual_w * 4);
        for (0..actual_h) |y| for (0..3) |channel| try std.testing.expectEqual(@as(u8, 136), bytes[(y * actual_w + actual_w - 1) * 4 + channel]);
        for (0..actual_w) |x| for (0..3) |channel| try std.testing.expectEqual(@as(u8, 136), bytes[((actual_h - 1) * @as(usize, actual_w) + x) * 4 + channel]);
        const artifacts = [_][*:0]const u8{ "/tmp/zenit-dpi-fractional-400.2.png", "/tmp/zenit-dpi-fractional-400.4.png", "/tmp/zenit-dpi-fractional-400.75.png", "/tmp/zenit-dpi-fractional-401.1.png" };
        zenit_test_write_bgra8(artifacts[index], bytes.ptr, actual_w, actual_h);
        std.debug.print("fractional Cocoa bounds={d}x{d} configured=800x600 acquired={d}x{d} viewport={any}\n", .{ width, height, actual_w, actual_h, encoder.drawable_extent });
    }
}

extern fn metal_command_buffer_track_engines(*anyopaque) void;
extern fn metal_command_buffer_engine_counts(*anyopaque, *[3]u32) void;

test "Metal render copy preserves bytes, offsets and untouched pixels without blit" {
    const t = std.testing;
    var inst = try gpu.Backend.Instance.init(t.allocator, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer t.allocator.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(t.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    for ([_]gpu.TextureFormat{ .bgra8_unorm, .bgra8_unorm_srgb }) |format| {
        const desc: gpu.TextureDescriptor = .{
            .size = .{ .width = 16, .height = 16 },
            .format = format,
            .usage = .{ .texture_binding = true, .render_attachment = true, .copy_src = true, .copy_dst = true },
            .memory = .host_upload,
        };
        var src = try dq.device.createTexture(t.allocator, desc);
        defer src.destroy();
        var dst = try dq.device.createTexture(t.allocator, desc);
        defer dst.destroy();
        var pixels: [16 * 16 * 4]u8 = undefined;
        for (&pixels, 0..) |*byte, i| byte.* = @truncate((i / 4) * 37 + (i % 4) * 73);
        const initial: [pixels.len]u8 = @splat(83);
        try src.writeRegion(0, 0, 0, 16, 16, &pixels, 16 * 4);
        {
            var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
            errdefer encoder.deinit();
            try gpu.copyTextureRegion(&encoder, src.binding(), 0, 0, 16, 16, dst.binding(), 0, 0, false);
            var command = try encoder.finish();
            defer command.deinit();
            command.submit();
            command.waitUntilCompleted();
            var actual: [pixels.len]u8 = undefined;
            try dst.readBgra8(16, 16, &actual, 16 * 4);
            try t.expectEqualSlices(u8, &pixels, &actual);
        }
        for ([_]bool{ false, true }) |clear| {
            try dst.writeRegion(0, 0, 0, 16, 16, &initial, 16 * 4);
            var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
            errdefer encoder.deinit();
            metal_command_buffer_track_engines(@ptrCast(encoder.raw));
            try gpu.copyTextureRegion(&encoder, src.binding(), 2, 1, 3, 3, dst.binding(), 1, 2, clear);
            try t.expectError(error.InvalidTextureRegion, gpu.copyTextureRegion(&encoder, src.binding(), 15, 0, 2, 1, dst.binding(), 0, 0, false));
            try t.expectError(error.InvalidTextureRegion, gpu.copyTextureRegion(&encoder, src.binding(), 0, 0, 1, 1, src.binding(), 0, 0, false));
            var counts: [3]u32 = undefined;
            metal_command_buffer_engine_counts(@ptrCast(encoder.raw), &counts);
            try t.expectEqual([3]u32{ 1, 0, 0 }, counts);
            var command = try encoder.finish();
            defer command.deinit();
            command.submit();
            command.waitUntilCompleted();
            var actual: [pixels.len]u8 = undefined;
            try dst.readBgra8(16, 16, &actual, 16 * 4);
            for (0..16) |y| for (0..16) |x| for (0..4) |c| {
                const expected = if (x >= 1 and x < 4 and y >= 2 and y < 5)
                    pixels[((y - 2 + 1) * 16 + x - 1 + 2) * 4 + c]
                else if (clear) @as(u8, 0) else initial[0];
                try t.expectEqual(expected, actual[(y * 16 + x) * 4 + c]);
            };
        }
    }
}

test "Metal render copy cache handles concurrent first use and formats" {
    const t = std.testing;
    var inst = try gpu.Backend.Instance.init(t.allocator, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer t.allocator.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(t.allocator, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    const Worker = struct {
        queue: *gpu.Backend.Queue,
        source: gpu.Backend.TextureBinding,
        destination: gpu.Backend.TextureBinding,
        start: *std.atomic.Value(bool),
        failure: ?anyerror = null,

        fn copy(self: *@This()) !void {
            var encoder = try gpu.Backend.CommandEncoder.init(self.queue);
            errdefer encoder.deinit();
            try gpu.copyTextureRegion(&encoder, self.source, 0, 0, 4, 4, self.destination, 0, 0, false);
            var command = try encoder.finish();
            defer command.deinit();
            command.submit();
            command.waitUntilCompleted();
        }
        fn run(self: *@This()) void {
            while (!self.start.load(.acquire)) std.atomic.spinLoopHint();
            self.copy() catch |err| {
                self.failure = err;
            };
        }
    };
    var sources: [4]gpu.Backend.Texture = undefined;
    var destinations: [4]gpu.Backend.Texture = undefined;
    var source_count: usize = 0;
    var destination_count: usize = 0;
    defer for (sources[0..source_count]) |*texture| texture.destroy();
    defer for (destinations[0..destination_count]) |*texture| texture.destroy();
    const pixels: [4 * 4 * 4]u8 = @splat(83);
    var start = std.atomic.Value(bool).init(false);
    var workers: [4]Worker = undefined;
    for (&workers, 0..) |*worker, i| {
        const format: gpu.TextureFormat = if (i % 2 == 0) .bgra8_unorm else .bgra8_unorm_srgb;
        sources[i] = try dq.device.createTexture(t.allocator, .{
            .size = .{ .width = 4, .height = 4 },
            .format = format,
            .usage = .{ .texture_binding = true },
            .memory = .host_upload,
        });
        source_count += 1;
        destinations[i] = try dq.device.createTexture(t.allocator, .{
            .size = .{ .width = 4, .height = 4 },
            .format = format,
            .usage = .{ .render_attachment = true },
            .memory = .host_upload,
        });
        destination_count += 1;
        try sources[i].writeRegion(0, 0, 0, 4, 4, &pixels, 16);
        worker.* = .{ .queue = &dq.queue, .source = sources[i].binding(), .destination = destinations[i].binding(), .start = &start };
    }
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer {
        start.store(true, .release);
        for (threads[0..started]) |thread| thread.join();
    }
    for (&workers, 0..) |*worker, i| {
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{worker});
        started += 1;
    }
    start.store(true, .release);
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (&workers, 0..) |*worker, i| {
        if (worker.failure) |err| return err;
        var actual: [pixels.len]u8 = undefined;
        try destinations[i].readBgra8(4, 4, &actual, 16);
        try t.expectEqualSlices(u8, &pixels, &actual);
    }
}

// Filler glyphs stay outside the viewport. Three visible markers straddle
// overflow allocation and growth, so their pixels must equal a three-glyph draw.
test "metal text renderer: over 40000 glyphs preserve pixels through overflow growth" {
    const a = std.testing.allocator;
    var inst = try gpu.Backend.Instance.init(a, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer a.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(a, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    var tr = try text_renderer_mod.TextRenderer.init(a, &dq.device);
    defer tr.deinit();
    var fs = try text.FontSystem.init(a, std.testing.io);
    defer fs.deinit();
    const font = try fs.findFont(.{ .family = "Helvetica", .size = 16 });
    defer font.deinit();
    tr.beginFrame(128, 64, 1);
    try tr.drawTextWithOptions("A", 8, 24, font, text_renderer_mod.Color.WHITE, 16, false, null, false, true, 0);
    try std.testing.expectEqual(@as(usize, 1), tr.instances_nearest.items.len);
    const seed = tr.instances_nearest.items[0];
    const base: usize = @intCast(tr.instance_buffers[0].size / @sizeOf(@TypeOf(seed)));
    const first_count = base + 4096;
    const total_count = @max(@as(usize, 40001), first_count + 4097);
    std.debug.print("TEXT_INSTANCE_BASE_BYTES per_slot={d} slots={d} total={d} glyph_bytes={d}\n", .{ tr.instance_buffers[0].size, tr.instance_buffers.len, tr.instance_buffers[0].size * tr.instance_buffers.len, @sizeOf(@TypeOf(seed)) });
    const Glyph = @TypeOf(seed);
    var markers: [3]Glyph = @splat(seed);
    for (&markers, 0..) |*g, i| {
        g.position[0] += @as(f32, @floatFromInt(i)) * 32;
        g.color = .{ 0, 0, 0, 1 };
        g.color[i] = 1;
    }
    var filler = seed;
    filler.position = .{ -1000, -1000 };
    var target = try dq.device.createTexture(a, .{ .size = .{ .width = 128, .height = 64 }, .format = .bgra8_unorm, .memory = .host_upload, .usage = .{ .render_attachment = true, .copy_src = true } });
    defer target.destroy();
    const expected = try a.alloc(u8, 128 * 64 * 4);
    defer a.free(expected);
    const actual = try a.alloc(u8, expected.len);
    defer a.free(actual);
    for (0..2) |stress| {
        tr.beginFrame(128, 64, 1);
        var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
        errdefer encoder.deinit();
        var view = target.binding().createView();
        defer view.destroy();
        var pass = try encoder.beginRenderPass(.{ .color_attachments = &.{.{ .view = view, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } }} });
        if (stress == 0) {
            try tr.instances_nearest.appendSlice(a, &markers);
        } else {
            try tr.instances_nearest.appendNTimes(a, filler, first_count);
            tr.instances_nearest.items[0] = markers[0];
            tr.instances_nearest.items[first_count - 1] = markers[1];
            try tr.flush(&pass);
            try std.testing.expect(tr.overflow_buffers[tr.current_buffer] != null);
            const before = tr.overflow_capacities[tr.current_buffer];
            try tr.instances_nearest.appendNTimes(a, filler, total_count - first_count);
            tr.instances_nearest.items[total_count - first_count - 1] = markers[2];
            try tr.flush(&pass);
            try std.testing.expect(tr.overflow_capacities[tr.current_buffer] > before);
        }
        try tr.endFrame(&pass);
        pass.end();
        var cmd = try encoder.finish();
        defer cmd.deinit();
        cmd.submit();
        cmd.waitUntilCompleted();
        try target.readBgra8(128, 64, if (stress == 0) expected else actual, 128 * 4);
    }
    // Check the oracle has visible ink for each marker, not an empty frame.
    for (0..3) |marker| {
        var ink: usize = 0;
        for (0..64) |y| for (0..32) |x| {
            const pixel = (y * 128 + x + marker * 32) * 4;
            if (expected[pixel] + @as(u16, expected[pixel + 1]) + expected[pixel + 2] > 0) ink += 1;
        };
        try std.testing.expect(ink > 0);
    }
    try std.testing.expectEqualSlices(u8, expected, actual);
}

test "Metal text linear coverage matches the BGRA8Unorm blend on light and dark backgrounds" {
    const a = std.testing.allocator;
    var instance = try gpu.Backend.Instance.init(a, .{});
    defer instance.deinit();
    const adapters = try instance.enumerateAdapters();
    defer a.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(a, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    var renderer = try text_renderer_mod.TextRenderer.init(a, &dq.device);
    defer renderer.deinit();
    var fonts = try text.FontSystem.init(a, std.testing.io);
    defer fonts.deinit();
    const font = try fonts.findFont(.{ .family = "Helvetica", .size = 16 });
    defer font.deinit();

    const width = 16;
    const height = 16;
    var target = try dq.device.createTexture(a, .{
        .size = .{ .width = width, .height = height },
        .format = .bgra8_unorm,
        .memory = .host_upload,
        .usage = .{ .render_attachment = true, .copy_src = true },
    });
    defer target.destroy();
    var pixels: [width * height * 4]u8 = undefined;
    const Fixture = struct {
        foreground: text_renderer_mod.Color,
        foreground_luma: f32,
        background_luma: u8,
        correct: bool = true,
        display_p3: bool = false,
    };
    const fixtures = [_]Fixture{
        .{ .foreground = .BLACK, .foreground_luma = 0, .background_luma = 252, .correct = false },
        .{ .foreground = .BLACK, .foreground_luma = 0, .background_luma = 252 },
        .{ .foreground = .WHITE, .foreground_luma = 1, .background_luma = 15 },
        .{ .foreground = .{ .r = 1, .g = 0, .b = 0, .a = 1 }, .foreground_luma = 0.2290, .background_luma = 180, .display_p3 = true },
    };
    const coverage_bytes = [_]u8{ 0, 128, 255 };
    const toLinear = @import("color_conversion.zig").srgbToLinear;
    for (fixtures) |fixture| {
        renderer.beginFrame(width, height, 1);
        renderer.setLinearCorrection(if (fixture.correct) fixture.background_luma else null, fixture.display_p3);
        try renderer.drawTextWithOptions("A", 0, 12, font, fixture.foreground, 16, false, null, false, true, 0);
        try std.testing.expectEqual(@as(usize, 1), renderer.instances_nearest.items.len);
        const glyph = &renderer.instances_nearest.items[0];
        const page = &renderer.atlas.pages[glyph.metadata.pageIndex()].?;
        try page.texture.writeRegion(0, 4088, 4088, coverage_bytes.len, 1, &coverage_bytes, coverage_bytes.len);
        glyph.position = .{ 2, 2 };
        glyph.size = .{ coverage_bytes.len, 1 };
        glyph.uv_rect = @FieldType(@TypeOf(glyph.*), "uv_rect").init(.{
            4088.0 / 4096.0,
            4088.0 / 4096.0,
            4091.0 / 4096.0,
            4089.0 / 4096.0,
        });

        const background = @as(f32, @floatFromInt(fixture.background_luma)) / 255;
        var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
        errdefer encoder.deinit();
        var view = target.binding().createView();
        defer view.destroy();
        var pass = try encoder.beginRenderPass(.{ .color_attachments = &.{.{
            .view = view,
            .load_op = .clear,
            .store_op = .store,
            .clear_value = .{ .r = background, .g = background, .b = background, .a = 1 },
        }} });
        try renderer.endFrame(&pass);
        pass.end();
        var cmd = try encoder.finish();
        defer cmd.deinit();
        cmd.submit();
        cmd.waitUntilCompleted();
        try target.readBgra8(width, height, &pixels, width * 4);

        for (coverage_bytes, 0..) |byte, i| {
            const coverage = @as(f32, @floatFromInt(byte)) / 255;
            var effective = coverage;
            if (fixture.correct and byte == 128) {
                const target_linear = (1 - coverage) * toLinear(background) + coverage * toLinear(fixture.foreground_luma);
                const target_encoded = 1.055 * std.math.pow(f32, target_linear, 1.0 / 2.4) - 0.055;
                const corrected = (target_encoded - background) / (fixture.foreground_luma - background);
                effective = 0.2 * coverage + 0.8 * corrected;
            }
            const start = (2 * width + 2 + i) * 4;
            for ([_]f32{ fixture.foreground.b, fixture.foreground.g, fixture.foreground.r }, pixels[start..][0..3]) |fg, actual| {
                const expected = (background + effective * (fg - background)) * 255;
                try std.testing.expectApproxEqAbs(expected, @as(f32, @floatFromInt(actual)), 1.0);
            }
        }
    }
}

test "metal text overflow allocation failure preserves owned buffers and retries" {
    const a = std.testing.allocator;
    var inst = try gpu.Backend.Instance.init(a, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer a.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(a, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    var tr = try text_renderer_mod.TextRenderer.init(a, &dq.device);
    defer tr.deinit();
    try checkOverflowAllocationFailure(&tr, &dq.device, &dq.queue);
}

fn checkOverflowAllocationFailure(tr: anytype, device: *gpu.Backend.Device, queue: *gpu.Backend.Queue) !void {
    const a = std.testing.allocator;
    const list = if (comptime @hasField(@TypeOf(tr.*), "instances_nearest")) &tr.instances_nearest else &tr.instances;
    const Glyph = std.meta.Elem(@TypeOf(list.items));
    const glyph = std.mem.zeroes(Glyph);
    var target = try device.createTexture(a, .{ .size = .{ .width = 8, .height = 8 }, .format = .bgra8_unorm, .usage = .{ .render_attachment = true } });
    defer target.destroy();
    var source = try device.createTexture(a, .{ .size = .{ .width = 1, .height = 1 }, .format = .bgra8_unorm, .memory = .host_upload, .usage = .{ .texture_binding = true } });
    defer source.destroy();
    try source.writeRegion(0, 0, 0, 1, 1, &.{ 255, 255, 255, 255 }, 4);
    if (comptime @hasField(@TypeOf(tr.*), "instance_texture_ids")) tr.textures[0] = .{ .texture = source, .width = 1, .height = 1, .bytes = 4 };
    defer if (comptime @hasField(@TypeOf(tr.*), "instance_texture_ids")) {
        tr.textures[0] = null;
    };
    for (0..2) |kind| {
        if (comptime @hasField(@TypeOf(tr.*), "grad_stops")) tr.beginFrame(8, 8, 1, 0) else tr.beginFrame(8, 8, 1);
        const slot = tr.current_buffer;
        const old = try device.createBuffer(a, .{ .size = 16, .usage = .{ .vertex = true, .map_write = true } });
        var owned = old;
        @memset(try owned.getMappedRange(0, 16), 0xab);
        if (kind == 0) {
            tr.overflow_buffers[slot] = old;
            tr.overflow_capacities[slot] = 16;
            tr.buffer_write_offset = @intCast(tr.instance_buffers[slot].size / @sizeOf(Glyph));
        } else {
            tr.uniform_overflow_buffers[slot] = old;
            tr.uniform_overflow_capacities[slot] = 16;
            tr.uniform_write_offset = if (comptime @hasField(@TypeOf(tr.*), "instances_nearest")) 512 else 256;
        }
        try list.*.appendNTimes(a, glyph, 2);
        if (comptime @hasField(@TypeOf(tr.*), "instance_texture_ids")) try tr.instance_texture_ids.appendNTimes(a, 0, 2);
        if (comptime @hasField(@TypeOf(tr.*), "instance_textures")) {
            for (0..2) |_| try tr.instance_textures.append(a, .{ .binding = source.binding(), .view = source.binding().createView() });
        }
        var encoder = try gpu.Backend.CommandEncoder.init(queue);
        errdefer encoder.deinit();
        var view = target.binding().createView();
        defer view.destroy();
        var pass = try encoder.beginRenderPass(.{ .color_attachments = &.{.{ .view = view, .load_op = .clear, .store_op = .store }} });
        const destroyed = gpu.Backend.Buffer.destroyCountForTesting();
        device.failNextBufferForTesting();
        try std.testing.expectError(error.OutOfMemory, tr.flush(&pass));
        // Counting release calls catches the ownership bug without dereferencing
        // a freed native object on the failing implementation.
        try std.testing.expectEqual(destroyed, gpu.Backend.Buffer.destroyCountForTesting());
        try std.testing.expectEqual(@as(usize, 2), list.*.items.len);
        if (kind == 0) {
            try std.testing.expectEqual(old.raw, tr.overflow_buffers[slot].?.raw);
            try std.testing.expectEqual(@as(usize, 16), tr.overflow_capacities[slot]);
            try std.testing.expectEqual(@as(usize, 0), tr.overflow_write_offset);
        } else {
            try std.testing.expectEqual(old.raw, tr.uniform_overflow_buffers[slot].?.raw);
            try std.testing.expectEqual(@as(usize, 16), tr.uniform_overflow_capacities[slot]);
            try std.testing.expectEqual(@as(usize, 0), tr.uniform_overflow_used);
        }
        try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xab)), try owned.getMappedRange(0, 16));
        try tr.flush(&pass);
        try std.testing.expectEqual(destroyed + 1, gpu.Backend.Buffer.destroyCountForTesting());
        try std.testing.expectEqual(@as(usize, 0), list.*.items.len);
        pass.end();
        var cmd = try encoder.finish();
        defer cmd.deinit();
        cmd.submit();
        cmd.waitUntilCompleted();
    }
}

test "metal SDF icon and image overflow failures preserve owned buffers" {
    const a = std.testing.allocator;
    var inst = try gpu.Backend.Instance.init(a, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer a.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(a, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    var sdf = try @import("sdf_renderer.zig").SdfRenderer.init(a, &dq.device);
    defer sdf.deinit();
    try checkOverflowAllocationFailure(&sdf, &dq.device, &dq.queue);
    var icon: @import("icon_renderer.zig").IconRenderer = undefined;
    try icon.init(a, &dq.device);
    defer icon.deinit();
    try checkOverflowAllocationFailure(&icon, &dq.device, &dq.queue);
    var image: @import("image_renderer.zig").ImageRenderer = undefined;
    try image.init(a, &dq.device);
    defer image.deinit();
    try checkOverflowAllocationFailure(&image, &dq.device, &dq.queue);
}

test "Metal uploads convert sRGB once on a Display P3 BGRA8Unorm target" {
    const a = std.testing.allocator;
    var instance = try gpu.Backend.Instance.init(a, .{});
    defer instance.deinit();
    const adapters = try instance.enumerateAdapters();
    defer a.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(a, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    var renderer: @import("image_renderer.zig").ImageRenderer = undefined;
    try renderer.init(a, &dq.device);
    defer renderer.deinit();
    const red = try renderer.loadTexture(1, 1, &.{ 255, 0, 0, 255 });
    const width = 16;
    const height = 16;
    var target = try dq.device.createTexture(a, .{
        .size = .{ .width = width, .height = height },
        .format = .bgra8_unorm,
        .memory = .host_upload,
        .usage = .{ .render_attachment = true, .copy_src = true },
    });
    defer target.destroy();

    for ([_]bool{ false, true }) |display_p3| {
        renderer.beginFrame(width, height, 1);
        renderer.output_display_p3 = display_p3;
        try renderer.addImageUV(red, 0, 0, 8, 16, .{ 0, 0, 1, 1 }, .{ 1, 1, 1, 1 }, 0, 1, 0);
        try renderer.addImageUVPremultiplied(red, 8, 0, 8, 16, .{ 0, 0, 1, 1 }, .{ 1, 1, 1, 1 }, 0, 1, 0);
        var encoder = try gpu.Backend.CommandEncoder.init(&dq.queue);
        errdefer encoder.deinit();
        var view = target.binding().createView();
        defer view.destroy();
        var pass = try encoder.beginRenderPass(.{ .color_attachments = &.{.{
            .view = view,
            .load_op = .clear,
            .store_op = .store,
        }} });
        try renderer.render(&pass);
        pass.end();
        var cmd = try encoder.finish();
        defer cmd.deinit();
        cmd.submit();
        cmd.waitUntilCompleted();

        var pixels: [width * height * 4]u8 = undefined;
        try target.readBgra8(width, height, &pixels, width * 4);
        const converted = (8 * width + 4) * 4;
        const unchanged = (8 * width + 12) * 4;
        const expected: [4]u8 = if (display_p3) .{ 35, 51, 234, 255 } else .{ 0, 0, 255, 255 };
        try std.testing.expectEqualSlices(u8, &expected, pixels[converted..][0..4]);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, pixels[unchanged..][0..4]);
    }
}

test "Metal native glass banks and sharp capture stay registered in offset and cropped targets" {
    const a = std.testing.allocator;
    const t = std.testing;
    var inst = try gpu.Backend.Instance.init(a, .{});
    defer inst.deinit();
    const adapters = try inst.enumerateAdapters();
    defer a.free(adapters);
    if (adapters.len == 0) return error.MetalAdapterUnavailable;
    var adapter = adapters[0];
    defer adapter.deinit();
    var dq = try adapter.requestDevice(a, .{});
    defer dq.device.deinit();
    defer dq.queue.deinit();
    var sdf = try @import("sdf_renderer.zig").SdfRenderer.init(a, &dq.device);
    defer sdf.deinit();
    var tr = try text_renderer_mod.TextRenderer.init(a, &dq.device);
    defer tr.deinit();
    var ir: @import("image_renderer.zig").ImageRenderer = undefined;
    try ir.init(a, &dq.device);
    defer ir.deinit();
    var pool = @import("offscreen_texture.zig").OffscreenTexturePool{};
    defer pool.deinit();
    const ce = @import("command_encoder.zig");
    var persistent = ce.PersistentGpuCache{};
    defer persistent.deinit();
    const side = 192;
    const desc: gpu.TextureDescriptor = .{
        .size = .{ .width = side, .height = side },
        .format = .bgra8_unorm,
        .usage = .{ .texture_binding = true, .render_attachment = true, .copy_src = true, .copy_dst = true },
        .memory = .host_upload,
    };
    var source = try dq.device.createTexture(a, desc);
    defer source.destroy();
    var main = try dq.device.createTexture(a, desc);
    defer main.destroy();
    var readback = try dq.device.createTexture(a, desc);
    defer readback.destroy();
    const bytes = try a.alloc(u8, side * side * 4);
    defer a.free(bytes);
    for (0..side) |y| for (0..side) |x| {
        // Independent X/Y ramps detect wrong UVs; a checker proves that
        // native blur actually rendered rather than copying the input.
        const idx = (y * side + x) * 4;
        bytes[idx..][0..4].* = .{ @intCast(16 + x), @intCast(24 + y), if ((x + y) % 2 == 0) 30 else 220, 255 };
    };
    try source.writeRegion(0, 0, 0, side, side, bytes, side * 4);
    const reference = try a.alloc(u8, side * side * 4);
    defer a.free(reference);
    for ([_]bool{ false, true }) |alternate| {
        for ([_]enum { zero, layer, crop }{ .zero, .layer, .crop }) |which| {
            var enc = ce.RenderCommandEncoder.init(&sdf, &tr, &pool, &persistent);
            defer enc.deinit();
            enc.image_renderer = &ir;
            enc.beginFrame(side, side, 1);
            var ge = try gpu.Backend.CommandEncoder.init(&dq.queue);
            errdefer ge.deinit();
            enc.gpu_command_encoder = &ge;
            enc.main_render_target = main.binding();
            var mv = main.binding().createView();
            defer mv.destroy();
            var pass = try ge.beginRenderPass(.{ .color_attachments = &.{.{ .view = mv, .load_op = .clear, .store_op = .store, .clear_value = .{ .r = 0, .g = 1, .b = 0, .a = 1 } }} });
            enc.render_pass = &pass;
            const dx: f32 = if (which == .zero) 0 else 64;
            const dy: f32 = if (which == .zero) 0 else 40;
            if (which == .crop) {
                enc.root_crop_origin = .{ dx, dy };
            } else {
                try t.expect(try @import("opacity_layer.zig").beginOpacityLayer(&enc, dx, dy, side, side, 1, 0, dx, dy, side, side, false, .{ 1, 0, 0, 1, 0, 0 }, ce.BlendMode.normal));
            }
            try t.expectEqual([2]f32{ -dx, -dy }, enc.offscreenOffset());
            const target = if (which == .crop) main.binding() else pool.binding(enc.offscreen_stack[0].texture).?;
            enc.render_pass.?.end();
            enc.render_pass = null;
            var fill = try ge.beginBlitPass();
            try fill.copyTextureRegion(source.binding(), 0, 0, side, side, target, 0, 0);
            fill.end();
            var tv = target.createView();
            defer tv.destroy();
            var active = try ge.beginRenderPass(.{ .color_attachments = &.{.{ .view = tv, .load_op = .load, .store_op = .store, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 } }} });
            enc.render_pass = &active;
            enc.applyOffscreenTargetViewport();
            const x = dx + 40;
            const y = dy + 36;
            try @import("backdrop_blur.zig").applyBackdropBlur(&enc, .{
                .x = 0,
                .y = 0,
                .w = 64,
                .h = 48,
                .draw_x = x,
                .draw_y = y,
                .draw_w = 64,
                .draw_h = 48,
                .use_draw_transform = true,
                .draw_transform = .{ 1, 0, 0, 1, x, y },
                .rotate = 0,
                .blur_radius = 10,
                .corner_radius = 8,
                .glass_tint = .{ 0, 0, 0, 0 },
                .glass_intensity = 1,
                .specular_opacity = 0,
                .specular_saturation = 1,
                .refraction_level = 1,
                .blur_level = 1,
                .warp_gain = 1,
                .center_thickness = 2,
                .surface_kind = 0,
                .bezel_width = 2,
                .bottom_surface_kind = 0,
                .bottom_bezel_width = 2,
                .specular_angle = 0,
                .magnification = 1,
                .scale_ratio = 1,
                .edge_field_strength = 0,
                .center_zoom_radius = 0,
                .center_zoom_falloff = 0,
                .backdrop_distance = 1,
                .native_params = .{ 5, 1, 1, 1 },
                .native_blur = .{ 2, 16, 0.1, 0.2 },
                .native_rim = .{ 0, 0.1, 1, 0 },
                .native_chroma = .{ 0, 0, 0, if (alternate) 0.7 else 0 },
                .capture_current_target = true,
            });
            try t.expect(persistent.gaussian_pipeline != null and persistent.glass_pipeline != null);
            try enc.flushAllPending();
            enc.render_pass.?.end();
            enc.render_pass = null;
            var blit = try ge.beginBlitPass();
            try blit.copyTextureRegion(target, 0, 0, side, side, readback.binding(), 0, 0);
            blit.end();
            var command = try ge.finish();
            defer command.deinit();
            command.submit();
            command.waitUntilCompleted();
            try readback.readBgra8(side, side, bytes, side * 4);
            if (which != .crop) ir.unregisterTextureBinding(enc.offscreen_stack[0].texture_id);
            const probe = (60 * side + 72) * 4;
            if (which == .zero) {
                @memcpy(reference, bytes);
                try t.expect(bytes[probe + 2] > 65 and bytes[probe + 2] < 185);
            } else {
                // Compare both the untouched surrounding plane and the
                // antialiased boundary, not just a lucky center pixel.
                if (!std.mem.eql(u8, reference, bytes)) std.debug.print("bank registration {s}, alternate={}: center BGRA zero={any} actual={any}\n", .{ @tagName(which), alternate, reference[probe..][0..4], bytes[probe..][0..4] });
                try t.expect(std.mem.eql(u8, reference, bytes));
            }
        }
    }
}
