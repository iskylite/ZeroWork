//! Figma 358:1490644 / 358:1493475 / 358:1495172: four 184×44
//! editable image chips, 28×28 preview, explicit processing/error lifecycle.
const std = @import("std");
const ui = @import("ui");
const App = @import("zenit_app").App;
const images = @import("../ai/image_attachments.zig");
const S = @import("ai_attachments_styles.zig");
const I = @import("ai_image_attachments_styles.zig");
pub const Callbacks = struct {
    context: *anyopaque,
    overlay_owner: ?*ui.Node = null,
    preview_sent: ?*const fn (*anyopaque, images.ContentRef) anyerror!void = null,
    remove: ?*const fn (*anyopaque, images.Ticket) anyerror!void = null,
    retry: ?*const fn (*anyopaque, images.Ticket) anyerror!void = null,
    visibility: ?*const fn (*anyopaque, bool) void = null,
    on_error: ?*const fn (*anyopaque, anyerror) void = null,
};
const Card = struct {
    view: *View,
    ticket: ?images.Ticket = null,
    root: *ui.Node = undefined,
    filename: *ui.Node = undefined,
    metadata: *ui.Node = undefined,
    preview: *ui.Node = undefined,
    retry_button: *ui.Node = undefined,
    remove_button: *ui.Node = undefined,
    reference: images.ContentRef = .{},
    problem: ?anyerror = null,
    texture: ?u32 = null,
    fn open(self: *Card) void {
        self.view.open(self) catch |err| self.view.fail(err);
    }
    fn remove(self: *Card) void {
        if (self.ticket) |ticket| if (self.view.callbacks.remove) |callback| callback(self.view.callbacks.context, ticket) catch |err| self.view.fail(err);
    }
    fn retry(self: *Card) void {
        if (self.ticket) |ticket| if (self.view.callbacks.retry) |callback| callback(self.view.callbacks.context, ticket) catch |err| self.view.fail(err);
    }
    fn release(self: *Card) void {
        self.reference.release();
        if (self.texture) |texture| if (self.view.app) |app| app.renderer.image_renderer.unloadTexture(texture);
        self.texture = null;
    }
};
pub const View = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    callbacks: Callbacks,
    app: ?*App = null,
    root: *ui.Node = undefined,
    rail: ui.widgets.scroll_area.ScrollAreaResult = undefined,
    detached_wrapper: ?*ui.Node = null,
    keep_button: *ui.Node = undefined,
    preview_remove: *ui.Node = undefined,
    raster: *ui.Node = undefined,
    cards: [4]*Card = undefined,
    count: usize = 0,
    panel: *ui.Node = undefined,
    identity: *ui.Node = undefined,
    metadata: *ui.Node = undefined,
    preview_image: *ui.Node = undefined,
    preview_texture: ?u32 = null,
    preview_reference: images.ContentRef = .{},
    preview_ticket: ?images.Ticket = null,
    readonly: bool = false,
    preview_content: ?*ui.Node = null,
    modal: ui.widgets.ModalResult = undefined,
    modal_open: *ui.Signal(bool) = undefined,
    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, callbacks: Callbacks, preview_parent: *ui.Node) !*View {
        const self = try scope.createState(View, .{ .cx = cx, .scope = scope, .callbacks = callbacks });
        try scope.onCleanup(View, self, release);
        self.root = try ui.boxStyled(cx, S.wrapper, .{});
        self.rail = try ui.widgets.ScrollArea(.{ .direction = .horizontal, .height = S.rail_height }).mount(scope, cx);
        self.rail.container.setStyleInline(cx.allocator, S.viewport());
        self.rail.content.setStyleInline(cx.allocator, S.rail());
        try self.root.appendChild(cx.allocator, self.rail.container);
        self.root.meta.ownership.meta.test_id = "ai.images";
        self.root.setDisplay(.none);
        for (&self.cards) |*slot| {
            const card = try scope.createState(Card, .{ .view = self });
            slot.* = card;
            card.root = try ui.boxStyled(cx, S.card, .{});
            @import("layer_materials.zig").card(card.root, .control);
            card.root.meta.ownership.meta.test_id = "ai.image";
            card.root.setDisplay(.none);
            try self.rail.content.appendChild(cx.allocator, card.root);
            card.preview = try self.button(card.root, "ai.image.preview", "查看图片", ui.icons.image, cx.on(Card, card, Card.open));
            card.preview.setStyleInline(cx.allocator, S.previewSlot());
            _ = try self.hint(card.preview, "查看图片");
            card.filename = try ui.textStyled(cx, S.filename, "");
            card.filename.setStyleInline(cx.allocator, S.filenameSlot());
            _ = ui.clickable(card.filename, cx.on(Card, card, Card.open));
            card.filename.behavior.interaction.a11y = .{ .role = .button, .label = "查看图片" };
            card.filename.meta.ownership.meta.test_id = "ai.image.filename";
            try card.root.appendChild(cx.allocator, card.filename);
            card.metadata = try ui.textStyled(cx, S.metadata, "");
            card.metadata.setStyleInline(cx.allocator, S.metadataSlot());
            card.metadata.meta.ownership.meta.test_id = "ai.image.state";
            try card.root.appendChild(cx.allocator, card.metadata);
            const remove = try self.button(card.root, "ai.image.remove", "移除图片", ui.icons.x, cx.on(Card, card, Card.remove));
            card.remove_button = remove;
            remove.setStyleInline(cx.allocator, S.removeSlot());
            _ = try self.hint(remove, "移除图片");
            card.retry_button = try self.button(card.root, "ai.image.retry", "重试附件", ui.icons.get("rotate-cw").?, cx.on(Card, card, Card.retry));
            card.retry_button.setStyleInline(cx.allocator, I.retrySlot());
            // The slot owns the retry button's visibility, so show/hide keeps
            // the empty slot from reserving space while hidden.
            card.retry_button = try self.hint(card.retry_button, "重试附件");
        }
        _ = preview_parent;
        self.modal_open = try scope.createSignal(bool, false);
        self.modal = try ui.widgets.Modal(.{ .managed_focus = self.callbacks.overlay_owner == null, .open = self.modal_open, .background = S.theme.current().overlay, .width = 800, .max_height = cx.viewport.height, .enter_transition = .scale_fade, .exit_transition = .scale_fade, .on_open_change = cx.on(View, self, openChanged) }).mount(scope, cx);
        if (self.callbacks.overlay_owner) |owner| {
            _ = try @import("scoped_modal.zig").bind(cx, scope, self.modal, .{ .owner = .{ .node = owner } });
        } else if (!self.modal.portaled) if (cx.root) |root| try root.appendChild(cx.allocator, self.modal.overlay);
        self.panel = self.modal.dialog;
        self.modal.body.setStyleInline(cx.allocator, .{ .width = .fill(), .height = .fill(), .padding = ui.Padding.all(18), .gap = 12, .direction = .column, .min_height = 0 });
        try cx.addAfterLayoutHook(self, afterLayout);
        self.panel.meta.ownership.meta.test_id = "ai.image.preview.panel";

        const heading = try ui.boxStyled(cx, S.heading, .{});
        try self.modal.body.appendChild(cx.allocator, heading);
        const title_icon = try S.theme.icon(cx, ui.icons.image, "accent_ink", .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
        title_icon.meta.ownership.meta.test_id = "ai.image.preview.title.icon";
        try heading.appendChild(cx.allocator, title_icon);
        const title = try ui.textStyled(cx, S.headingText, "图片预览");
        title.setStyleInline(cx.allocator, S.fillLabel());
        try heading.appendChild(cx.allocator, title);
        _ = try self.hint(try self.button(heading, "ai.image.preview.close", "关闭预览", ui.icons.x, cx.on(View, self, dismiss)), "关闭预览");
        const identity_row = try ui.boxStyled(cx, S.identity, .{});
        try self.modal.body.appendChild(cx.allocator, identity_row);
        self.identity = try ui.textStyled(cx, S.identityText, "");
        self.identity.setStyleInline(cx.allocator, S.fillLabel());
        try identity_row.appendChild(cx.allocator, self.identity);
        self.keep_button = try self.button(identity_row, "ai.image.preview.keep", "保留图片", ui.icons.check, cx.on(View, self, dismiss));
        _ = try self.hint(self.keep_button, "保留图片");
        self.preview_remove = try self.button(identity_row, "ai.image.preview.remove", "移除图片", ui.icons.x, cx.on(View, self, removePreview));
        _ = try self.hint(self.preview_remove, "移除图片");
        const source_row = try ui.boxStyled(cx, S.source, .{});
        try self.modal.body.appendChild(cx.allocator, source_row);
        self.metadata = try ui.textStyled(cx, S.sourceText, "");
        self.metadata.setStyleInline(cx.allocator, S.fillLabel());
        try source_row.appendChild(cx.allocator, self.metadata);
        self.preview_image = try ui.box(cx, .{ .width = .fill(), .height = .fill(), .min_width = 0, .min_height = 0, .align_items = .center, .justify = .center, .overflow = .hidden }, .{});
        self.preview_image.meta.ownership.meta.test_id = "ai.image.preview.raster";
        try self.modal.body.appendChild(cx.allocator, self.preview_image);
        self.raster = try ui.box(cx, .{}, .{});
        try self.preview_image.appendChild(cx.allocator, self.raster);
        return self;
    }
    /// Place the existing image card group in the shared captured-text rail.
    /// The parent owns scrolling; image refs and callbacks keep their own scope.
    pub fn shareRail(self: *View, parent: *ui.Node) !void {
        self.rail.container.removeChild(self.rail.content);
        self.detached_wrapper = self.root;
        self.root = self.rail.content;
        self.root.meta.ownership.meta.test_id = "ai.images";
        try parent.appendChild(self.cx.allocator, self.root);
    }
    pub fn update(self: *View, draft: ?*const images.Draft) !void {
        const count = if (draft) |value| value.items.items.len else 0;
        self.count = count;
        for (self.cards, 0..) |card, index| {
            if (index >= count) {
                card.root.setDisplay(.none);
                card.ticket = null;
                card.release();
                continue;
            }
            const item = draft.?.items.items[index];
            card.problem = item.problem;
            try self.updateCard(card, item.ticket, item.path, item.state, item.reference);
        }
        self.root.setDisplay(if (count > 0) .flex else .none);
        if (self.preview_ticket) |ticket| {
            var found = false;
            if (draft) |value| for (value.items.items) |item| {
                if (item.ticket.eql(ticket)) found = true;
            };
            if (!found) self.dismiss();
        }
    }
    pub fn updateSent(self: *View, bundle: *const images.Bundle) !void {
        self.readonly = true;
        self.count = bundle.items.len;
        for (self.cards, 0..) |card, index| {
            if (index >= bundle.items.len) {
                card.root.setDisplay(.none);
                card.ticket = null;
                card.release();
                continue;
            }
            const item = bundle.items[index];
            card.problem = null;
            const content = item.reference.content() orelse return error.EmptyAttachmentResult;
            try self.updateCard(card, .{ .owner = bundle.owner, .conversation_id = bundle.conversation_id, .draft_epoch = bundle.draft_epoch, .id = item.id }, content.path, .ready, item.reference);
        }
        self.root.setDisplay(if (self.count > 0) .flex else .none);
    }
    fn updateCard(self: *View, card: *Card, ticket: images.Ticket, path: []const u8, state: images.State, reference: images.ContentRef) !void {
        card.ticket = ticket;
        card.root.setDisplay(.flex);
        try card.filename.setTextContent(self.cx.allocator, std.fs.path.basename(path));
        var buffer: [160]u8 = undefined;
        const text = if (reference.content()) |content| try std.fmt.bufPrint(&buffer, "{s} {d}×{d} · {d} B", .{ @tagName(content.mime), content.width, content.height, content.bytes.len }) else if (state == .processing) "图片处理中" else "读取失败 · 可重试";
        try card.metadata.setTextContent(self.cx.allocator, text);
        card.metadata.setDisplay(if (state == .ready) .none else .flex);
        card.remove_button.setDisplay(if (self.readonly) .none else .flex);
        card.retry_button.setDisplay(if (!self.readonly and state == .failed) .flex else .none);
        // Keep resource ownership independent of mutable draft/remove callbacks.
        if (card.reference.snapshot != reference.snapshot) {
            card.release();
            card.preview.setImage(null);
            for (card.preview.children.items) |child| child.setDisplay(if (reference.content() == null) .flex else .none);
            card.reference = reference.retain();
            if (reference.content()) |content| if (self.app) |app| {
                card.texture = try app.renderer.image_renderer.loadTexture(content.width, content.height, content.pixels);
                // The button's existing icon is replaced by the actual raster.
                card.preview.setImage(.{ .texture_id = card.texture.? });
            };
        }
    }
    fn open(self: *View, card: *Card) !void {
        if (card.reference.content() == null) return card.problem orelse error.ImageNotReady;
        if (self.readonly) if (self.callbacks.preview_sent) |callback| return callback(self.callbacks.context, card.reference);
        try self.openPreview(card.reference, if (self.readonly) null else card.ticket);
    }
    pub fn openSentPreview(self: *View, reference: images.ContentRef) !void {
        try self.openPreview(reference, null);
    }
    fn openPreview(self: *View, reference: images.ContentRef, ticket: ?images.Ticket) !void {
        const content = reference.content() orelse return;
        self.preview_reference.release();
        self.preview_reference = reference.retain();
        self.preview_ticket = ticket;
        self.preview_remove.setDisplay(if (ticket == null) .none else .flex);
        self.keep_button.setDisplay(if (ticket == null) .none else .flex);
        try self.identity.setTextContent(self.cx.allocator, content.path);
        var buffer: [160]u8 = undefined;
        try self.metadata.setTextContent(self.cx.allocator, try std.fmt.bufPrint(&buffer, "本地 · {s} · {d}×{d} · {d} B", .{ content.mime.name(), content.width, content.height, content.bytes.len }));
        if (self.preview_texture) |texture| if (self.app) |app| app.renderer.image_renderer.unloadTexture(texture);
        self.preview_texture = null;
        if (self.app) |app| {
            self.preview_texture = try app.renderer.image_renderer.loadTexture(content.width, content.height, content.pixels);
            self.raster.setImage(.{ .texture_id = self.preview_texture.? });
        }
        self.modal_open.set(true);
        self.layoutPreview();
        if (self.callbacks.visibility) |callback| callback(self.callbacks.context, true);
        self.cx.requestRedraw();
    }
    fn removePreview(self: *View) void {
        const ticket = self.preview_ticket orelse return;
        if (self.callbacks.remove) |callback| callback(self.callbacks.context, ticket) catch |err| {
            self.fail(err);
            return;
        };
        self.dismiss();
    }
    pub fn height(self: *const View) f32 {
        return if (self.count > 0) S.rail_height + S.input_gap else 0;
    }
    pub fn isPreviewOpen(self: *const View) bool {
        return self.modal_open.peek();
    }
    pub fn dismiss(self: *View) void {
        if (!self.isPreviewOpen() and self.preview_reference.content() == null) return;
        self.modal_open.set(false);
        self.preview_ticket = null;
        self.preview_reference.release();
        self.raster.setImage(null);
        if (self.preview_texture) |texture| if (self.app) |app| app.renderer.image_renderer.unloadTexture(texture);
        self.preview_texture = null;
        if (self.callbacks.visibility) |callback| callback(self.callbacks.context, false);
    }
    pub fn escapePreview(self: *View) bool {
        if (!self.isPreviewOpen()) return false;
        self.dismiss();
        return true;
    }
    fn openChanged(self: *View, visible: bool) void {
        if (!visible) self.dismiss();
    }
    fn layoutPreview(self: *View) void {
        const geometry = @import("ai_preview_geometry.zig");
        const owner = self.callbacks.overlay_owner;
        const rect = geometry.bounds(self.cx, owner orelse self.preview_content);
        self.panel.setStyleInline(self.cx.allocator, geometry.panel(rect, owner != null));
        const content = self.preview_reference.content() orelse return;
        const viewport = self.preview_image.globalRect();
        const w = @max(1, if (viewport.w > 0) @min(viewport.w, rect.w - 36) else rect.w - 36);
        const h = @max(1, if (viewport.h > 0) @min(viewport.h, rect.h - 150) else rect.h - 150);
        const scale = @min(w / @as(f32, @floatFromInt(content.width)), h / @as(f32, @floatFromInt(content.height)));
        self.raster.setStyleInline(self.cx.allocator, .{ .width = .{ .px = @as(f32, @floatFromInt(content.width)) * scale }, .height = .{ .px = @as(f32, @floatFromInt(content.height)) * scale }, .flex_shrink = 0 });
    }
    fn afterLayout(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *View = @ptrCast(@alignCast(raw));
        if (!self.isPreviewOpen()) return .done;
        self.layoutPreview();
        return .done;
    }
    fn fail(self: *View, err: anyerror) void {
        if (self.callbacks.on_error) |callback| callback(self.callbacks.context, err);
    }
    fn button(self: *View, parent: *ui.Node, id: []const u8, label: []const u8, asset: ui.SvgAsset, on_click: ui.Handler(void)) !*ui.Node {
        const button_node = try ui.widgets.Button(.{ .variant = .ghost, .icon_only = true, .a11y_label = label, .base_style = try S.theme.paintSignal(S.ButtonStyle, self.cx, self.scope, S.iconButton, .{}), .on_click = on_click }).mount(self.scope, self.cx);
        button_node.meta.ownership.meta.test_id = id;
        try button_node.appendChild(self.cx.allocator, try S.theme.icon(self.cx, asset, "fg_2", .{ .width = .{ .px = S.icon_size }, .height = .{ .px = S.icon_size } }));
        try parent.appendChild(self.cx.allocator, button_node);
        return button_node;
    }
    /// Callers place the button after this factory returns, so the hint shell is
    /// attached once the final slot is known.
    fn hint(self: *View, node: *ui.Node, label: []const u8) !*ui.Node {
        return @import("control_hint.zig").attach(self.cx, self.scope, node, label, .{});
    }
    fn release(self: *View) void {
        if (self.detached_wrapper) |node| self.cx.destroyDetached(node);
        self.cx.removeAfterLayoutHook(self);
        for (self.cards) |card| card.release();
        self.preview_reference.release();
        if (self.preview_texture) |texture| if (self.app) |app| app.renderer.image_renderer.unloadTexture(texture);
    }
};
