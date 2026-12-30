//! One window-space material below every foreground control. Terminals reveal
//! this same layer, so their image scale, alignment and tile phase cannot drift.
const std = @import("std");
const ui = @import("ui");
const material = @import("../config/background_asset.zig");
const geometry = @import("../config/background_geometry.zig");
const repeat = @import("background_repeat.zig");
pub const Image = struct { id: u32, width: u32, height: u32, repeating: ?repeat.Texture = null };
const theme = @import("app_theme.zig");
const layer_materials = @import("layer_materials.zig");
const motion = @import("layout_motion.zig");

/// Compatibility for foreground rebuilders: global material has no surface nodes.
pub fn isSurface(_: *const ui.Node) bool {
    return false;
}

pub const View = struct {
    cx: *ui.Cx,
    root: *ui.Node,
    outgoing_images: *ui.Node,
    images: *ui.Node,
    blur: *ui.Node,
    veil: *ui.Node,
    outgoing_tiles: std.ArrayList(*ui.Node) = .empty,
    tiles: std.ArrayList(*ui.Node) = .empty,
    fingerprint: ?u64 = null,
    active_texture_id: ?u32 = null,
    active_tile_count: usize = 0,
    has_painted: bool = false,
    crossfade: motion.Reveal = .{ .enter_ms = 650, .exit_ms = 650, .easing = .sine_in_out },
    crossfading: bool = false,
    group_paints: std.ArrayList(*ui.Node) = .empty,
    shell_sources: [6]?*ui.Node = @splat(null),
    shell_paints: [6]?*ui.Node = @splat(null),
    terminal_p3_backing: ?ui.Color = null,
    window_vibrancy: bool = false,

    pub fn mount(cx: *ui.Cx, scope: *ui.Scope) !*View {
        const self = try cx.allocator.create(View);
        errdefer cx.allocator.destroy(self);
        const root = try ui.box(cx, layer(), .{});
        root.meta.ownership.meta.test_id = "appearance.background";
        root.setStyleInline(cx.allocator, .{ .overflow = .hidden, .background = theme.baseColors().app });
        const image_layer = layer();
        const outgoing_images = try ui.box(cx, image_layer, .{});
        const images = try ui.box(cx, image_layer, .{});
        const blur = try ui.box(cx, layer(), .{});
        const veil = try ui.box(cx, layer(), .{});
        try root.appendChild(cx.allocator, outgoing_images);
        try root.appendChild(cx.allocator, images);
        try root.appendChild(cx.allocator, blur);
        try root.appendChild(cx.allocator, veil);
        outgoing_images.setDisplay(.none);
        images.setDisplay(.none);
        blur.setDisplay(.none);
        veil.setDisplay(.none);
        self.* = .{ .cx = cx, .root = root, .outgoing_images = outgoing_images, .images = images, .blur = blur, .veil = veil };
        try scope.onCleanup(View, self, cleanup);
        try cx.addAfterLayoutHook(self, syncShell);
        return self;
    }

    pub fn isCrossfading(self: *const View) bool {
        return self.crossfading;
    }

    /// Move only the four shell background fills into the canvas tint group.
    /// Foreground nodes keep their geometry, shadows, input and full opacity.
    pub fn bindShell(self: *View, sources: [4]*ui.Node) !void {
        for (sources, 0..) |source, i| try self.bindShellSource(i, source);
    }
    /// Local sessions replace the main status bar with their retained bar.
    pub fn bindLocalStatus(self: *View, source: *ui.Node) !void {
        try self.bindShellSource(4, source);
    }
    /// Docked AI assistant card shares the content card's canvas tint and blur
    /// while attached to the dock slot, without affecting its floating mode.
    pub fn bindAiDock(self: *View, slot: *ui.Node) !void {
        self.shell_sources[5] = slot;
        slot.addBeforeRenderScoped(clearDockedCardFill, .self);
        const fill = try ui.box(self.cx, .{ .position = .absolute, .hit_behavior = .pass_through }, .{});
        fill.meta.ownership.meta.test_id = "appearance.canvas.card";
        try self.veil.appendChild(self.cx.allocator, fill);
        self.shell_paints[5] = fill;
    }
    fn bindShellSource(self: *View, index: usize, source: *ui.Node) !void {
        self.shell_sources[index] = source;
        source.addBeforeRenderScoped(clearShellFill, .self);
        const fill = try ui.box(self.cx, .{ .position = .absolute, .hit_behavior = .pass_through }, .{});
        fill.meta.ownership.meta.test_id = "appearance.canvas.card";
        try self.veil.appendChild(self.cx.allocator, fill);
        self.shell_paints[index] = fill;
    }
    fn findGroup(node: *ui.Node) ?*ui.Node {
        if (node.style.display == .none) return null;
        if (node.isDisplayedInTree() and std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", "groups.workspace")) return node;
        for (node.children.items) |child| if (findGroup(child)) |found| return found;
        return null;
    }
    fn findNotesCards(node: *ui.Node) ?*ui.Node {
        if (node.style.display == .none) return null;
        if (node.isDisplayedInTree() and std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", "notes.cards.backdrop")) return node;
        for (node.children.items) |child| if (findNotesCards(child)) |found| return found;
        return null;
    }
    fn collectGroupPanes(allocator: std.mem.Allocator, node: *ui.Node, result: *std.ArrayList(*ui.Node)) !void {
        if (node.style.display == .none) return;
        if (std.mem.startsWith(u8, node.meta.ownership.meta.test_id orelse "", "groups.pane.") and !std.mem.eql(u8, node.meta.ownership.meta.test_id orelse "", "groups.pane.header")) {
            // A floating pane already receives its fill from the material policy.
            if (!layer_materials.isFloatingTerminal(node)) try result.append(allocator, node);
            return;
        }
        for (node.children.items) |child| try collectGroupPanes(allocator, child, result);
    }
    /// Reuse the existing canvas fill beneath the workspace's focal glass rim.
    pub fn setTerminalP3Backing(self: *View, color: ?ui.Color) void {
        if (std.meta.eql(self.terminal_p3_backing, color)) return;
        self.terminal_p3_backing = color;
        self.cx.requestRedraw();
    }

    pub fn setWindowVibrancy(self: *View, enabled: bool) void {
        if (self.window_vibrancy == enabled) return;
        self.window_vibrancy = enabled;
        self.fingerprint = null;
    }

    fn clearShellFill(node: *ui.Node) void {
        // Retained theme and status hooks may repaint between layout and render.
        if (node.getBackground().a != 0) node.setBackground(ui.Color.TRANSPARENT);
    }
    fn clearDockedCardFill(slot: *ui.Node) void {
        for (slot.children.items) |child| {
            if (child.getBackground().a != 0) child.setBackground(ui.Color.TRANSPARENT);
        }
    }
    fn syncShell(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        const origin = self.veil.globalRect();
        var needs_layout = false;
        const workspace = if (self.shell_sources[2]) |pane| findGroup(pane) else null;
        const group = if (workspace) |node| if (node.isDisplayedInTree()) node else null else null;
        const notes_cards = if (group == null) (if (self.shell_sources[2]) |pane| findNotesCards(pane) else null) else null;
        var panes: std.ArrayList(*ui.Node) = .empty;
        defer panes.deinit(self.cx.allocator);
        if (group) |node| collectGroupPanes(self.cx.allocator, node, &panes) catch {} else if (notes_cards) |node| {
            for (node.children.items) |child| {
                if (child.style.display != .none) panes.append(self.cx.allocator, child) catch {};
            }
        }
        while (self.group_paints.items.len < panes.items.len) {
            const fill = ui.box(self.cx, .{ .position = .absolute, .hit_behavior = .pass_through }, .{}) catch break;
            self.veil.appendChild(self.cx.allocator, fill) catch break;
            self.group_paints.append(self.cx.allocator, fill) catch break;
        }
        for (self.group_paints.items, 0..) |fill, i| {
            const visible = i < panes.items.len;
            if ((fill.style.display != .none) != visible) {
                fill.setDisplay(if (visible) .flex else .none);
                needs_layout = true;
            }
            if (!visible) continue;
            const rect = panes.items[i].globalRect();
            const old = fill.globalRect();
            if (@abs(old.x - rect.x) > 0.01 or @abs(old.y - rect.y) > 0.01 or @abs(old.w - rect.w) > 0.01 or @abs(old.h - rect.h) > 0.01) {
                fill.setStyleInline(self.cx.allocator, .{ .width = .{ .px = rect.w }, .height = .{ .px = rect.h }, .inset = .{ .left = .{ .px = rect.x - origin.x }, .top = .{ .px = rect.y - origin.y } } });
                needs_layout = true;
            }
            const radius = panes.items[i].style.effectiveRadius();
            if (fill.style.effectiveRadius() != radius) fill.setStyle(self.cx.allocator, .corner_radius, .{ .all = radius });
            const card_shape = @import("shell_styles.zig").workspaceCardShape();
            if (fill.style.shape() != card_shape) fill.setStyleInline(self.cx.allocator, .{ .shape = card_shape });
            if (notes_cards != null) {
                fill.setPaintDisplayP3(false);
                const id = panes.items[i].meta.ownership.meta.test_id orelse "";
                const color = if (std.mem.eql(u8, id, "notes.card.sidebar")) theme.baseColors().surface_1.withAlpha(255) else theme.baseColors().terminal.withAlpha(255);
                if (!ui.Color.eql(fill.getBackground(), color)) fill.setBackground(color);
                clearShellFill(panes.items[i]);
            } else {
                fill.setPaintDisplayP3(self.terminal_p3_backing != null);
                // Pane selection survives focus moving to a menu or a popover.
                const children = panes.items[i].children.items;
                const selected = if (children.len != 0 and children[0].behavior.interaction.a11y != null)
                    children[0].behavior.interaction.a11y.?.selected
                else
                    true;
                const canvas = if (!selected and theme.isDefaultDark()) @import("group_workspace_styles.zig").dark_idle_canvas else theme.baseColors().terminal.withAlpha(255);
                fill.setBackground(self.terminal_p3_backing orelse canvas);
            }
        }
        for (self.shell_sources, self.shell_paints, 0..) |maybe, paint_maybe, index| {
            const source = maybe orelse continue;
            const fill = paint_maybe.?;
            const rect = source.globalRect();
            const wide = if (index == 2) self.terminal_p3_backing else null;
            // Leave the gaps and rounded corners open to the window background.
            var visible = rect.w > 0 and rect.h > 0 and index != 0 and !(index == 2 and (group != null or notes_cards != null)) and !(index == 5 and source.children.items.len == 0);
            var ancestor: ?*ui.Node = source;
            while (ancestor) |node| : (ancestor = node.parent) {
                if (node.style.display == .none) visible = false;
            }
            if ((fill.style.display != .none) != visible) {
                fill.setDisplay(if (visible) .flex else .none);
                needs_layout = true;
            }
            // Hidden replacements (e.g. the main status bar while a local
            // terminal is active) keep their last source rect, but their
            // hidden fill is not laid out. Comparing those forever would
            // request a new layout and frame even in a completely idle window.
            if (index == 0 or index == 2) clearShellFill(source);
            if (!visible) continue;
            const old = fill.globalRect();
            if (@abs(old.x - rect.x) > 0.01 or @abs(old.y - rect.y) > 0.01 or @abs(old.w - rect.w) > 0.01 or @abs(old.h - rect.h) > 0.01) {
                needs_layout = true;
                fill.setStyleInline(self.cx.allocator, .{ .width = .{ .px = rect.w }, .height = .{ .px = rect.h }, .inset = .{ .left = .{ .px = rect.x - origin.x }, .top = .{ .px = rect.y - origin.y } } });
            }
            // The terminal content area is the only fill that owns the card's
            // base color; its P3 backing replaces the palette terminal color.
            const color = wide orelse (if (index == 2 or index == 5) theme.baseColors().terminal else theme.baseColors().surface_1).withAlpha(255);
            fill.setPaintDisplayP3(wide != null);
            if (!ui.Color.eql(fill.getBackground(), color)) fill.setBackground(color);
            const radius = if (index == 5 and source.children.items.len != 0) source.children.items[0].style.effectiveRadius() else source.style.effectiveRadius();
            if (fill.style.effectiveRadius() != radius) fill.setStyle(self.cx.allocator, .corner_radius, .{ .all = radius });
            const card_shape = @import("shell_styles.zig").workspaceCardShape();
            if (fill.style.shape() != card_shape) fill.setStyleInline(self.cx.allocator, .{ .shape = card_shape });
            if (index == 5) clearDockedCardFill(source) else if (source.getBackground().a != 0) source.setBackground(ui.Color.TRANSPARENT);
        }
        if (self.crossfading) {
            const frame = self.crossfade.step(self.cx, true);
            self.setLayerComposite(self.images, frame.moving);
            self.images.setOpacityRaw(frame.eased);
            self.images.markCompositeAnimFrameDirty();
            if (!frame.moving) {
                self.crossfading = false;
                self.setLayerComposite(self.outgoing_images, false);
                self.outgoing_images.setDisplay(.none);
            }
        }
        return if (needs_layout) .needs_layout else .done;
    }

    /// Called at the host's safe point. Only decoded/uploaded resources enter;
    /// it never reads a file, changes settings or creates a second image fit.
    pub fn update(self: *View, texture: ?Image, materials: material.Materials, width: f32, height: f32) !void {
        try self.paint(texture, materials, width, height);
    }

    /// Float chrome filters only the backdrop already painted behind it.
    /// Its own text and controls render afterward; no image/floor nodes,
    /// layout hooks or target borrows are retained by the global material.
    pub fn isolate(self: *View, scope: *ui.Scope, target: *ui.Node) !void {
        const layers = @import("layer_materials.zig");
        layers.overlay(target);
        @import("floating_input.zig").protect(self.cx, target);
        const kind = if (target.style.glass_params()) |glass|
            layers.GlassKind.current(glass) orelse return
        else if (std.mem.eql(u8, target.meta.ownership.meta.component_name orelse "", "MaterialSurface.overlay"))
            layers.GlassKind.popover
        else
            return;
        try scope.createEffect(.{ .cx = self.cx, .target = target, .kind = kind, .publication = try self.cx.themeSignal(scope) }, struct {
            fn paint(ctx: anytype) void {
                _ = ctx.publication.get();
                ctx.target.setStyleInline(ctx.cx.allocator, .{ .glass = ctx.kind.params(), .border_width = theme.glassRimWidth(), .border_color = theme.glassRim() });
            }
        }.paint);
    }

    fn paint(self: *View, texture: ?Image, materials: material.Materials, width: f32, height: f32) !void {
        try materials.validate();
        const background = materials.background;
        var hash = std.hash.Wyhash.init(0);
        // Shell fills repaint from surface_1/terminal, and glass recipes follow
        // the surface style; a palette or style change must repaint the canvas.
        const base = theme.baseColors();
        std.hash.autoHash(&hash, .{ if (texture) |image| image.id else @as(u32, 0), if (texture) |image| image.width else @as(u32, 0), if (texture) |image| image.height else @as(u32, 0), if (texture) |image| image.repeating else null, background.enabled, @as(u32, @bitCast(width)), @as(u32, @bitCast(height)), background.fit, background.alignment_x, background.alignment_y, @as(u32, @bitCast(background.transparency)), materials.blur_px, materials.surface_style, self.window_vibrancy, base.app, base.surface_1, base.terminal });
        const fingerprint = hash.final();
        if (self.fingerprint == fingerprint) return;
        const next_texture_id: ?u32 = if (background.enabled and texture != null) texture.?.id else null;
        const texture_changed = self.has_painted and self.active_texture_id != null and next_texture_id != null and self.active_texture_id.? != next_texture_id.?;
        const light = theme.contrast(base.app, ui.Color.BLACK) > theme.contrast(base.app, ui.Color.WHITE);
        const vibrant = self.window_vibrancy and (!background.enabled or texture == null);
        const gutter_alpha: u8 = if (!vibrant) 255 else if (materials.surface_style == .modern) (if (light) 186 else 174) else 214;
        // Apply the one canvas alpha only when effective material changes.
        const veil_opacity: f32 = if (!background.enabled or texture == null) 1.0 else 1.0 - background.alpha();
        self.veil.setStyleInline(self.cx.allocator, .{ .composited_group = true, .opacity = veil_opacity, .background = base.app.withAlpha(gutter_alpha) });
        if (!background.enabled or texture == null) {
            self.crossfading = false;
            self.setLayerComposite(self.images, false);
            self.setLayerComposite(self.outgoing_images, false);
            self.images.setOpacityRaw(1);
            self.outgoing_images.setDisplay(.none);
            self.active_texture_id = null;
            self.active_tile_count = 0;
            self.has_painted = true;
            self.root.setBackground(if (vibrant) ui.Color.TRANSPARENT else base.app);
            self.root.setDisplay(.flex);
            self.images.setDisplay(.none);
            self.blur.setDisplay(.none);
            self.veil.setDisplay(.flex);
            self.fingerprint = fingerprint;
            self.repaintShell();
            return;
        }
        if (texture_changed and !motion.reduced(self.cx)) {
            if (self.active_tile_count > 0) {
                try self.snapshotOutgoingTiles();
                self.outgoing_images.setDisplay(.flex);
                self.setLayerComposite(self.outgoing_images, true);
                self.outgoing_images.setOpacityRaw(1);
            } else {
                self.setLayerComposite(self.outgoing_images, false);
                self.outgoing_images.setDisplay(.none);
            }
            self.crossfade.snap(self.cx, false);
            self.crossfading = true;
            self.setLayerComposite(self.images, true);
            self.images.setOpacityRaw(0);
            self.images.markCompositeAnimFrameDirty();
            self.cx.scheduleRedrawAfterNs(8 * std.time.ns_per_ms);
        } else if (!self.crossfading) {
            self.setLayerComposite(self.images, false);
            self.setLayerComposite(self.outgoing_images, false);
            self.images.setOpacityRaw(1);
            self.outgoing_images.setDisplay(.none);
        }
        const image = texture.?;
        const transform = try geometry.resolve(.{ .source = .{ .pixel_width = image.width, .pixel_height = image.height }, .window = .{ .width = width, .height = height }, .fit = background.fit, .horizontal = background.alignment_x, .vertical = background.alignment_y });
        var rect = transform.image;
        var texture_id = image.id;
        if (transform.repeats) if (image.repeating) |repeating| {
            if (repeating.width < image.width or repeating.height < image.height or repeating.width % image.width != 0 or repeating.height % image.height != 0) return error.InvalidRepeatingTexture;
            // Preserve the original alignment phase; only the integer period
            // gets larger. Other fit modes continue drawing the source image.
            rect.width *= @as(f64, @floatFromInt(repeating.width / image.width));
            rect.height *= @as(f64, @floatFromInt(repeating.height / image.height));
            texture_id = repeating.id;
        };
        const tiled = if (transform.repeats) try repeat.grid(width, height, rect.x, rect.y, rect.width, rect.height) else null;
        const first_x = if (tiled) |value| value.first_x else rect.x;
        const first_y = if (tiled) |value| value.first_y else rect.y;
        const cols = if (tiled) |value| value.cols else 1;
        const count = if (tiled) |value| value.count else 1;
        try self.tiles.ensureTotalCapacity(self.cx.allocator, count);
        while (self.tiles.items.len < count) {
            const node = try ui.image(self.cx, texture_id, .{ .position = .absolute, .flex_shrink = 0 });
            errdefer self.cx.destroyDetached(node);
            try self.images.appendChild(self.cx.allocator, node);
            self.tiles.appendAssumeCapacity(node);
        }
        for (self.tiles.items, 0..) |node, index| {
            node.setDisplay(if (index < count) .flex else .none);
            if (index >= count) continue;
            const col = index % cols;
            const row = index / cols;
            node.setImage(.{ .texture_id = texture_id });
            node.setStyleInline(self.cx.allocator, .{ .position = .absolute, .width = .{ .px = @floatCast(rect.width) }, .height = .{ .px = @floatCast(rect.height) }, .inset = .{ .left = .{ .px = @floatCast(first_x + @as(f64, @floatFromInt(col)) * rect.width) }, .top = .{ .px = @floatCast(first_y + @as(f64, @floatFromInt(row)) * rect.height) } } });
        }
        self.active_texture_id = image.id;
        self.active_tile_count = count;
        self.has_painted = true;
        self.root.setBackground(theme.baseColors().app);
        self.images.setDisplay(.flex);
        self.veil.setDisplay(.flex);
        // Preview surfaces are composited offscreen. Sample their own image,
        // not the settings/terminal pixels behind the preview's surface.
        self.blur.setStyleInline(self.cx.allocator, .{ .glass = .{ .backdrop_blur = @floatFromInt(materials.blur_px), .glass_intensity = 0, .specular_opacity = 0, .refraction_level = 0, .warp_gain = 0, .capture_current_target = true, .capture_clamp = true, .a11y_exempt = true }, .background = ui.Color.TRANSPARENT });
        self.blur.setDisplay(if (materials.blur_px == 0) .none else .flex);
        // Only this background group is translucent; image blur is shared once.
        self.root.setDisplay(.flex);
        self.fingerprint = fingerprint;
        self.repaintShell();
        self.cx.requestRedraw();
    }
    /// The canvas fill owns the shell colors as well, so a material or palette
    /// publication repaints them without waiting for the next layout pass.
    fn repaintShell(self: *View) void {
        if (syncShell(self, 0, false) == .needs_layout) self.cx.requestRedraw();
    }
    fn layer() ui.BoxStyle {
        return .{ .hit_behavior = .pass_through, .hit_roles = .{ .pointer = false, .scroll = false, .inspect = false }, .position = .absolute, .inset = .{ .left = .{ .px = 0 }, .right = .{ .px = 0 }, .top = .{ .px = 0 }, .bottom = .{ .px = 0 } }, .width = .fill(), .height = .fill() };
    }
    fn setLayerComposite(self: *View, node: *ui.Node, active: bool) void {
        motion.setManualCompositeFlags(node, active, false);
        node.style.ensureExtPanic(self.cx.allocator).composited_group = active;
        node.markCompositeDirty();
    }
    fn snapshotOutgoingTiles(self: *View) !void {
        const count = @min(self.active_tile_count, self.tiles.items.len);
        try self.outgoing_tiles.ensureTotalCapacity(self.cx.allocator, count);
        while (self.outgoing_tiles.items.len < count) {
            const node = try ui.image(self.cx, 0, .{ .position = .absolute, .flex_shrink = 0 });
            errdefer self.cx.destroyDetached(node);
            try self.outgoing_images.appendChild(self.cx.allocator, node);
            self.outgoing_tiles.appendAssumeCapacity(node);
        }
        for (self.outgoing_tiles.items, 0..) |node, index| {
            if (index >= count) {
                node.setDisplay(.none);
                continue;
            }
            const src = self.tiles.items[index];
            node.setDisplay(.flex);
            if (src.getImage()) |img| node.setImage(img);
            node.setStyleInline(self.cx.allocator, .{
                .position = .absolute,
                .width = src.style.width,
                .height = src.style.height,
                .inset = src.style.inset(),
            });
        }
    }
    fn cleanup(self: *View) void {
        self.cx.removeAfterLayoutHook(self);
        self.group_paints.deinit(self.cx.allocator);
        self.outgoing_tiles.deinit(self.cx.allocator);
        self.tiles.deinit(self.cx.allocator);
        self.cx.allocator.destroy(self);
    }
};

test "material hidden shell replacement settles without repeated layout requests" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(800, 600);
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    try view.update(null, .{}, 800, 600);
    const source = try ui.box(cx, .{ .position = .absolute, .inset = .{ .left = .{ .px = 5 }, .top = .{ .px = 550 } }, .width = .{ .px = 790 }, .height = .{ .px = 26 } }, .{});
    try cx.root.?.appendChild(cx.allocator, source);
    try view.bindLocalStatus(source);
    _ = cx.render();
    source.setDisplay(.none);
    for (0..2) |_| {
        cx.frame_count += 1;
        cx.frame_time_ms += 16;
        _ = cx.render();
    }
    for (0..3) |_| try std.testing.expectEqual(ui.AfterLayoutResult.done, View.syncShell(view, 0, false));
    source.setDisplay(.flex);
    for (0..2) |_| {
        cx.frame_count += 1;
        cx.frame_time_ms += 16;
        _ = cx.render();
    }
    try std.testing.expectEqual(.flex, view.shell_paints[4].?.style.display);
    try std.testing.expectEqual(source.globalRect().w, view.shell_paints[4].?.globalRect().w);
}

test "background repeat layer uses the atlas only for Tile and keeps original fit coordinates" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    cx.setViewport(1440, 900);
    const image: Image = .{ .id = 7, .width = 3, .height = 5, .repeating = .{ .id = 8, .width = 66, .height = 65 } };
    var materials: material.Materials = .{ .background = .{ .enabled = true, .path = "/fixture", .fit = .tile } };
    try view.update(image, materials, 1440, 900);
    cx.layout();
    try std.testing.expect(view.tiles.items.len <= 24 * 16);
    const first = view.tiles.items[0];
    try std.testing.expectEqual(@as(u32, 8), first.getImage().?.texture_id);
    try std.testing.expectEqual(@as(f32, 66), first.globalRect().w);
    try std.testing.expectEqual(@as(f32, 65), first.globalRect().h);
    try std.testing.expectEqual(@as(f32, -7.5), first.globalRect().x);
    try std.testing.expectEqual(@as(f32, -7.5), first.globalRect().y);

    const Case = struct { fit: material.Fit, x: f32, y: f32, width: f32, height: f32 };
    for ([_]Case{
        .{ .fit = .fill, .x = 0, .y = -750, .width = 1440, .height = 2400 },
        .{ .fit = .fit, .x = 450, .y = 0, .width = 540, .height = 900 },
        .{ .fit = .center, .x = 718.5, .y = 447.5, .width = 3, .height = 5 },
    }) |case| {
        materials.background.fit = case.fit;
        try view.update(image, materials, 1440, 900);
        cx.layout();
        try std.testing.expectEqual(@as(u32, 7), first.getImage().?.texture_id);
        const rect = first.globalRect();
        try std.testing.expectEqual(case.x, rect.x);
        try std.testing.expectEqual(case.y, rect.y);
        try std.testing.expectEqual(case.width, rect.w);
        try std.testing.expectEqual(case.height, rect.h);
        for (view.tiles.items[1..]) |node| try std.testing.expectEqual(.none, node.style.display);
    }
}

test "global material composites opaque shell fills before applying canvas transparency once" {
    const parameters = theme.materialParameters();
    defer _ = theme.setMaterialParameters(parameters.transparency, parameters.blur);
    const previous = theme.currentName();
    const was_visible = theme.materialVisible();
    defer {
        theme.select(previous);
        _ = theme.setMaterialVisible(was_visible);
    }
    _ = theme.setMaterialVisible(true);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    cx.setViewport(1440, 900);
    var sources: [4]*ui.Node = undefined;
    for (&sources, 0..) |*source, i| {
        source.* = try ui.box(cx, .{ .position = .absolute, .width = .{ .px = 200 }, .height = .{ .px = 50 }, .inset = .{ .left = .{ .px = 5 }, .top = .{ .px = @floatFromInt(5 + i * 60) } }, .background = theme.baseColors().surface_1.withAlpha(255), .border = .{ .radius = 11 } }, .{});
        try view.root.appendChild(cx.allocator, source.*);
    }
    try view.bindShell(sources);
    const entry = try ui.box(cx, @import("ai_strip_styles.zig").lip(theme.widgetTheme(theme.currentName())), .{});
    const entry_alpha = entry.getBackground().a;
    try view.root.appendChild(cx.allocator, entry);
    var materials: material.Materials = .{ .background = .{ .enabled = true, .path = "/fixture", .fit = .fit } };
    for (std.enums.values(theme.Name)) |name| {
        theme.select(name);
        for ([_]f32{ 0, 50, 100 }) |percent| {
            materials.background.transparency = percent;
            materials.blur_px = @intFromFloat(percent * 0.96);
            _ = theme.setMaterialParameters(percent, @floatFromInt(materials.blur_px));
            try view.update(.{ .id = 7, .width = 320, .height = 180 }, materials, 1440, 900);
            cx.layout();
            _ = View.syncShell(view, 0, false);
            cx.layout();
            try std.testing.expectEqual(1 - percent / 100, view.veil.getOpacity());
            try std.testing.expect(view.veil.style.composited_group());
            try std.testing.expectEqual(entry_alpha, entry.getBackground().a);
            try std.testing.expect(!entry.style.glass_params().?.capture_current_target);
            try std.testing.expect(entry.style.backdrop_blur() > 0);
            for (sources, view.shell_paints[0..4], 0..) |source, paint, index| {
                try std.testing.expectEqual(@as(u8, 0), source.getBackground().a);
                // The title bar keeps the canvas; every other card, including the
                // terminal content area, owns one opaque fill inside the group.
                if (index == 0) {
                    try std.testing.expectEqual(.none, paint.?.style.display);
                    continue;
                }
                try std.testing.expectEqual(.flex, paint.?.style.display);
                try std.testing.expectEqual(@as(u8, 255), paint.?.getBackground().a);
                try std.testing.expectEqual((if (index == 2) theme.baseColors().terminal else theme.baseColors().surface_1).withAlpha(255), paint.?.getBackground());
            }
            try std.testing.expectEqual(@as(f32, @floatFromInt(materials.blur_px)), view.blur.style.backdrop_blur());
            try std.testing.expect((view.blur.style.display == .none) == (materials.blur_px == 0));
            cx.layout();
            try std.testing.expectEqual(@as(u8, 0), theme.current().app.a);
            try std.testing.expectEqual(theme.baseColors().app, view.root.getBackground());
            try std.testing.expectEqual(theme.baseColors().app.withAlpha(255), view.veil.getBackground());
            const rect = view.tiles.items[0].globalRect();
            try std.testing.expectApproxEqAbs(@as(f32, 0), rect.x, 0.01);
            try std.testing.expectApproxEqAbs(@as(f32, 45), rect.y, 0.01);
            try std.testing.expectApproxEqAbs(@as(f32, 1440), rect.w, 0.01);
            try std.testing.expectApproxEqAbs(@as(f32, 810), rect.h, 0.01);
        }
    }
}

test "global material publication updates retained popup blur including zero without rebuilding" {
    const saved = theme.materialParameters();
    defer _ = theme.setMaterialParameters(saved.transparency, saved.blur);
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    const popup = try ui.box(cx, .{}, .{});
    try view.root.appendChild(cx.allocator, popup);
    try view.isolate(scope, popup);
    var publication: @import("shell_styles.zig").ThemePublication = .{};
    for ([_]f32{ 24, 0, 96 }) |blur| {
        _ = theme.setMaterialParameters(75, blur);
        publication.publish(cx, theme.widgetTheme(theme.currentName()));
        _ = cx.render();
        try std.testing.expectEqual(theme.popoverGlass().backdrop_blur, popup.style.backdrop_blur());
    }
}

test "group canvas paints only tiled cards and exposes the window in gutters" {
    const previous = theme.currentName();
    defer theme.select(previous);
    theme.select(.dark);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    cx.setViewport(800, 600);
    try view.update(null, .{}, 800, 600);
    var sources: [4]*ui.Node = undefined;
    for (&sources) |*source| {
        source.* = try ui.box(cx, .{ .width = .{ .px = 600 }, .height = .{ .px = 400 } }, .{});
        try view.root.appendChild(a, source.*);
    }
    try view.bindShell(sources);
    const group = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = 4 }, .{});
    group.meta.ownership.meta.test_id = "groups.workspace";
    try sources[2].appendChild(a, group);
    for (0..2) |i| {
        const pane = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1, .border = .{ .radius = 11 } }, .{});
        pane.meta.ownership.meta.test_id = if (i == 0) "groups.pane.1" else "groups.pane.2";
        const header = try ui.box(cx, .{}, .{});
        header.behavior.interaction.a11y = .{ .role = .group, .selected = i == 0 };
        try pane.appendChild(a, header);
        try group.appendChild(a, pane);
    }
    for (0..3) |_| {
        cx.layout();
        _ = View.syncShell(view, 0, false);
    }
    cx.layout();
    try std.testing.expectEqual(@as(usize, 2), view.group_paints.items.len);
    const idle = @import("group_workspace_styles.zig").dark_idle_canvas;
    try std.testing.expectEqual(theme.baseColors().terminal, view.group_paints.items[0].getBackground());
    try std.testing.expectEqual(idle, view.group_paints.items[1].getBackground());
    for (group.children.items, 0..) |pane, i| pane.children.items[0].behavior.interaction.a11y.?.selected = i == 1;
    _ = View.syncShell(view, 0, false);
    try std.testing.expectEqual(idle, view.group_paints.items[0].getBackground());
    try std.testing.expectEqual(theme.baseColors().terminal, view.group_paints.items[1].getBackground());
    try std.testing.expectEqual(.none, view.shell_paints[2].?.style.display);
    const first = view.group_paints.items[0].globalRect();
    const second = view.group_paints.items[1].globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 4), second.x - first.x - first.w, 0.01);
    for (view.group_paints.items) |paint| {
        try std.testing.expect(paint.parent == view.veil);
        try std.testing.expectEqual(@as(u8, 255), paint.getBackground().a);
        try std.testing.expectEqual(@as(f32, 11), paint.style.effectiveRadius());
    }
    // Floating the first pane must move the remaining canvas fill to the second pane.
    const moved_pane = group.children.items[0];
    layer_materials.card(moved_pane, .floating_terminal);
    _ = View.syncShell(view, 0, false);
    cx.layout();
    try std.testing.expectEqual(.none, view.shell_paints[2].?.style.display);
    try std.testing.expectEqual(.none, view.group_paints.items[1].style.display);
    try std.testing.expectEqual(second, view.group_paints.items[0].globalRect());
    try std.testing.expectEqual(theme.baseColors().terminal, view.group_paints.items[0].getBackground());

    moved_pane.meta.ownership.meta.component_name = null;
    @import("shell_styles.zig").markGlass(moved_pane);
    _ = View.syncShell(view, 0, false);
    cx.layout();
    try std.testing.expectEqual(.flex, view.group_paints.items[1].style.display);
    try std.testing.expectEqual(first, view.group_paints.items[0].globalRect());
    try std.testing.expectEqual(second, view.group_paints.items[1].globalRect());
    try std.testing.expectEqual(idle, view.group_paints.items[0].getBackground());

    const wide = ui.Color.rgb(9, 15, 26);
    sources[2].setStyleInline(a, .{ .corner_radius = 14 });
    view.setTerminalP3Backing(wide);
    _ = View.syncShell(view, 0, false);
    cx.layout();
    try std.testing.expectEqual(.none, view.shell_paints[2].?.style.display);
    for (view.group_paints.items) |paint| {
        try std.testing.expectEqual(wide, paint.getBackground());
        try std.testing.expect(paint.frame_state.state_bits.flags.paint_display_p3);
    }

    view.setTerminalP3Backing(null);
    group.setDisplay(.none);
    for (0..2) |_| {
        cx.layout();
        _ = View.syncShell(view, 0, false);
    }
    try std.testing.expectEqual(.flex, view.shell_paints[2].?.style.display);
    try std.testing.expectEqual(theme.baseColors().terminal.withAlpha(255), view.shell_paints[2].?.getBackground());
    try std.testing.expect(!view.shell_paints[2].?.frame_state.state_bits.flags.paint_display_p3);
    for (view.group_paints.items) |paint| try std.testing.expectEqual(.none, paint.style.display);
}

test "background rotation crossfades outgoing and incoming image layers cleanly" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(800, 600);
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    const materials: material.Materials = .{ .background = .{ .enabled = true, .path = "/fixture", .fit = .fill } };

    cx.frame_time_ms = 100;
    try view.update(.{ .id = 11, .width = 800, .height = 600 }, materials, 800, 600);
    try std.testing.expect(!view.isCrossfading());
    try std.testing.expectEqual(@as(f32, 1), view.images.getOpacity());
    try std.testing.expectEqual(.none, view.outgoing_images.style.display);

    try view.update(.{ .id = 12, .width = 800, .height = 600 }, materials, 800, 600);
    try std.testing.expect(view.isCrossfading());
    try std.testing.expectEqual(.flex, view.outgoing_images.style.display);
    try std.testing.expectEqual(@as(u32, 11), view.outgoing_tiles.items[0].getImage().?.texture_id);
    try std.testing.expectEqual(@as(u32, 12), view.tiles.items[0].getImage().?.texture_id);
    try std.testing.expectApproxEqAbs(@as(f32, 0), view.images.getOpacity(), 0.001);

    cx.frame_time_ms = 425;
    _ = View.syncShell(view, 0, false);
    try std.testing.expect(view.isCrossfading());
    try std.testing.expect(view.images.getOpacity() > 0.3 and view.images.getOpacity() < 0.7);

    cx.frame_time_ms = 800;
    _ = View.syncShell(view, 0, false);
    try std.testing.expect(!view.isCrossfading());
    try std.testing.expectEqual(@as(f32, 1), view.images.getOpacity());
    try std.testing.expectEqual(.none, view.outgoing_images.style.display);
}

test "docked AI card shares content canvas fill and releases it when detached to float" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    cx.setViewport(1200, 800);
    const root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    cx.root = root;
    const view = try View.mount(cx, scope);
    try root.appendChild(cx.allocator, view.root);
    const dock_slot = try ui.box(cx, .{ .width = .{ .px = 420 }, .height = .{ .px = 700 } }, .{});
    try root.appendChild(cx.allocator, dock_slot);
    const ai_styles = @import("ai_assistant_styles.zig");
    const ai_card = try ui.box(cx, ai_styles.panel(cx.tokens), .{});
    try dock_slot.appendChild(cx.allocator, ai_card);
    ai_styles.dockMaterial(cx, ai_card);
    try view.bindAiDock(dock_slot);
    try std.testing.expectEqual(theme.contentCardGlass(), ai_card.style.glass_params().?);

    for (0..2) |_| {
        cx.layout();
        _ = View.syncShell(view, 0, false);
    }
    try std.testing.expectEqual(.flex, view.shell_paints[5].?.style.display);
    try std.testing.expectEqual(theme.baseColors().terminal.withAlpha(255), view.shell_paints[5].?.getBackground());
    try std.testing.expectEqual(theme.radius.card(), view.shell_paints[5].?.style.effectiveRadius());
    try std.testing.expectEqual(@as(u8, 0), ai_card.getBackground().a);

    // Detaching the card back to floating mode stops clearing its fill and hides the canvas paint.
    dock_slot.removeChild(ai_card);
    try root.appendChild(cx.allocator, ai_card);
    ai_styles.panelMaterial(cx, ai_card, false);
    for (0..2) |_| {
        cx.layout();
        _ = View.syncShell(view, 0, false);
    }
    try std.testing.expectEqual(.none, view.shell_paints[5].?.style.display);
    try std.testing.expectEqual(theme.current().overlay, ai_card.getBackground());
}

test "window vibrancy opens transparent gutters and keeps shell cards opaque continuous rects" {
    const saved_style = theme.surfaceStyle();
    const saved_density = theme.density();
    const saved_active = theme.windowActive();
    defer theme.setSurfacePreferences(saved_style, saved_density, saved_active);
    theme.setSurfacePreferences(.modern, .comfortable, true);

    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    cx.setViewport(1200, 800);
    var sources: [4]*ui.Node = undefined;
    for (&sources, 0..) |*source, i| {
        source.* = try ui.box(cx, .{ .position = .absolute, .width = .{ .px = 200 }, .height = .{ .px = 50 }, .inset = .{ .left = .{ .px = 5 }, .top = .{ .px = @floatFromInt(5 + i * 60) } }, .background = theme.baseColors().surface_1.withAlpha(255), .border = .{ .radius = 12 } }, .{});
        try view.root.appendChild(cx.allocator, source.*);
    }
    try view.bindShell(sources);

    const plain: material.Materials = .{ .surface_style = .modern };
    view.setWindowVibrancy(true);
    try view.update(null, plain, 1200, 800);
    cx.layout();
    _ = View.syncShell(view, 0, false);
    try std.testing.expectEqual(@as(u8, 0), view.root.getBackground().a);
    try std.testing.expect(view.veil.getBackground().a < 255);
    for (view.shell_paints[1..4]) |paint| {
        try std.testing.expectEqual(@as(u8, 255), paint.?.getBackground().a);
        try std.testing.expectEqual(ui.ShapeSpec.continuous_rect, paint.?.style.shape());
    }

    // Enabling a wallpaper disables the behind-window vibrancy gutter path.
    const with_wallpaper: material.Materials = .{ .surface_style = .modern, .background = .{ .enabled = true, .path = "/fixture", .fit = .fit } };
    try view.update(.{ .id = 9, .width = 320, .height = 180 }, with_wallpaper, 1200, 800);
    try std.testing.expectEqual(theme.baseColors().app, view.root.getBackground());
    try std.testing.expectEqual(@as(u8, 255), view.veil.getBackground().a);

    // Disabling vibrancy restores an opaque plain canvas.
    view.setWindowVibrancy(false);
    try view.update(null, plain, 1200, 800);
    try std.testing.expectEqual(theme.baseColors().app, view.root.getBackground());
    try std.testing.expectEqual(@as(u8, 255), view.veil.getBackground().a);
}

test "notes split-card backdrop hides pane paint and fills sidebar and content independently" {
    const previous = theme.currentName();
    defer theme.select(previous);
    theme.select(.light);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    cx.setViewport(1440, 900);
    try view.update(null, .{}, 1440, 900);
    var sources: [4]*ui.Node = undefined;
    for (&sources) |*source| {
        source.* = try ui.box(cx, .{ .width = .{ .px = 1182 }, .height = .{ .px = 854 } }, .{});
        try view.root.appendChild(a, source.*);
    }
    try view.bindShell(sources);
    const backdrop = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .direction = .row, .gap = 8 }, .{});
    backdrop.meta.ownership.meta.test_id = "notes.cards.backdrop";
    try sources[2].appendChild(a, backdrop);
    const side = try ui.box(cx, .{ .width = .{ .px = 238 }, .height = .fill(), .background = theme.baseColors().surface_1, .border = .{ .radius = 12 } }, .{});
    side.meta.ownership.meta.test_id = "notes.card.sidebar";
    const content = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .flex = 1, .background = theme.baseColors().terminal, .border = .{ .radius = 12 } }, .{});
    content.meta.ownership.meta.test_id = "notes.card.content";
    try backdrop.appendChild(a, side);
    try backdrop.appendChild(a, content);
    for (0..3) |_| {
        cx.layout();
        _ = View.syncShell(view, 0, false);
    }
    cx.layout();
    try std.testing.expectEqual(.none, view.shell_paints[2].?.style.display);
    try std.testing.expectEqual(@as(usize, 2), view.group_paints.items.len);
    try std.testing.expectEqual(theme.baseColors().surface_1.withAlpha(255), view.group_paints.items[0].getBackground());
    try std.testing.expectEqual(theme.baseColors().terminal.withAlpha(255), view.group_paints.items[1].getBackground());
    try std.testing.expectEqual(@as(u8, 0), side.getBackground().a);
    try std.testing.expectEqual(@as(u8, 0), content.getBackground().a);
    const sr = view.group_paints.items[0].globalRect();
    const cr = view.group_paints.items[1].globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 8), cr.x - (sr.x + sr.w), 0.01);
}

test "window vibrancy keeps veil opacity opaque when wallpaper is disabled" {
    const previous = theme.currentName();
    defer theme.select(previous);
    theme.select(.light);
    const a = std.testing.allocator;
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    const view = try View.mount(cx, scope);
    cx.root = view.root;
    view.setWindowVibrancy(true);
    try view.update(null, .{ .background = .{ .enabled = false, .transparency = 45 } }, 1200, 800);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), view.veil.getOpacity(), 0.001);
}
