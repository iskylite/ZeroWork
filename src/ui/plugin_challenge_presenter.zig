//! Shared host challenge UI. Uses the existing authentication theme/styles and
//! public Modal/Input/Button/ScrollArea; no plugin draws authentication UI.
const std = @import("std");
const ui = @import("ui");
const challenge = @import("../host/challenge_host.zig");
const identity = @import("../host/identity.zig");
const S = @import("auth_challenge_styles.zig");
const Certificate = @import("certificate_trust_view.zig");
const scoped_modal = @import("scoped_modal.zig");
pub const OwnerResolver = struct {
    context: *anyopaque,
    get: *const fn (*anyopaque, challenge.Owner) ?*ui.Node,
};
pub const PrefillGuard = struct {
    context: *anyopaque,
    valid: *const fn (*anyopaque, u64, ?i128) bool,
};
const Current = struct { owner: challenge.Owner, request_id: u64, generation: u64, kind: challenge.Kind, field_count: usize, choice_count: usize };
const Choice = struct {
    presenter: *Presenter,
    index: usize,
    root: *ui.Node,
    label: *ui.Node,
    value: *ui.Signal([]const u8),
    id: [48]u8 = undefined,
    fn choose(self: *Choice) void {
        self.presenter.choose(self.index);
    }
};
const FieldControl = struct {
    presenter: *Presenter,
    root: *ui.Node,
    label: *ui.Node,
    input: ui.widgets.input.InputResult,
    id: [48]u8 = undefined,
    fn changed(self: *FieldControl, _: []const u8) void {
        self.presenter.prefill_edited = true;
        self.presenter.refreshSubmit();
    }
    fn submitted(self: *FieldControl, _: []const u8) void {
        self.presenter.submit();
    }
};
pub const Presenter = struct {
    cx: *ui.Cx,
    host: *challenge.Host,
    open: *ui.Signal(bool),
    modal: ui.widgets.ModalResult = undefined,
    title: *ui.Node = undefined,
    title_icon: *ui.Node = undefined,
    detail: *ui.Node = undefined,
    source: *ui.Node = undefined,
    algorithm: *ui.Node = undefined,
    key: *ui.Node = undefined,
    material: *ui.Node = undefined,
    material_scroll: *ui.Node = undefined,
    problem: *ui.Node = undefined,
    input: ui.widgets.input.InputResult = undefined,
    fields: [16]FieldControl = undefined,
    fields_scroll: *ui.Node = undefined,
    save_password: *ui.Signal(bool) = undefined,
    remember: *ui.Node = undefined,
    prefill_window: ?u64 = null,
    prefill_expires_ns: ?i128 = null,
    prefill_guard: ?PrefillGuard = null,
    prefill_edited: bool = false,
    footer: *ui.Node = undefined,
    cancel_button: *ui.Node = undefined,
    submit_button: *ui.Node = undefined,
    submit_disabled: *ui.Signal(bool) = undefined,
    submit_label: *ui.Signal([]const u8) = undefined,
    choices: [32]Choice = undefined,
    choice_scroll: *ui.Node = undefined,
    trust_actions: [2]*ui.Node = undefined,
    trust_labels: [2]*ui.Signal([]const u8) = undefined,
    single_action: *ui.Node = undefined,
    single_action_label: *ui.Signal([]const u8) = undefined,
    certificate: *Certificate.View = undefined,
    certificate_mode: bool = false,
    current: ?Current = null,
    owner_resolver: ?OwnerResolver = null,
    projection_revision: u64 = 0,
    pub fn isVisible(self: *const Presenter) bool {
        const current = self.current orelse return false;
        return self.open.peek() and self.ownerVisible(current.owner);
    }
    pub fn mount(cx: *ui.Cx, scope: *ui.Scope, host: *challenge.Host) !*Presenter {
        return mountWithOwner(cx, scope, host, null);
    }
    pub fn mountWithOwner(cx: *ui.Cx, scope: *ui.Scope, host: *challenge.Host, owner: ?OwnerResolver) !*Presenter {
        const open = try scope.createSignal(bool, false);
        const self = try cx.bindState(Presenter, .{ .cx = cx, .host = host, .open = open, .owner_resolver = owner });
        self.modal = try ui.widgets.Modal(.{ .open = ui.split(open, cx.on(Presenter, self, openChanged)), .width = S.width(.password), .max_height = @max(160, cx.viewport.height - 16), .background = S.theme.current().overlay, .close_on_overlay = false, .managed_focus = owner == null }).mount(scope, cx);
        if (owner != null) _ = try scoped_modal.bind(cx, scope, self.modal, .{ .owner = .{ .resolve = .{ .context = self, .get = resolveCurrentOwner } } });
        self.modal.dialog.meta.ownership.meta.test_id = "plugin.challenge.modal";
        self.modal.body.setStyleInline(cx.allocator, .{ .direction = .column, .width = .fill(), .height = .{ .fit = .{} }, .padding = ui.Padding.all(S.padding), .gap = S.gap });
        if (!self.modal.portaled and self.modal.overlay.parent == null) if (cx.root) |root| try root.appendChild(cx.allocator, self.modal.overlay);
        const heading = try ui.box(cx, .{ .width = .fill(), .height = .{ .fit = .{} }, .direction = .row, .align_items = .center, .gap = 8 }, .{});
        self.title_icon = try ui.iconTint(cx, ui.icons.shield_question, S.theme.current().warn_ink, .{ .width = .{ .px = 18 }, .height = .{ .px = 18 }, .flex_shrink = 0 });
        self.title_icon.meta.ownership.meta.test_id = "plugin.challenge.title_icon";
        try heading.appendChild(cx.allocator, self.title_icon);
        self.title = try label(cx, heading, "", S.text(15, 700, false));
        try self.modal.body.appendChild(cx.allocator, heading);
        self.title.meta.ownership.meta.test_id = "plugin.challenge.title";
        const material_scroll = try ui.widgets.ScrollArea(.{ .direction = .vertical, .rubber_band_y = false }).mount(scope, cx);
        self.material_scroll = material_scroll.container;
        material_scroll.content.setStyleInline(cx.allocator, S.stack());
        try self.modal.body.appendChild(cx.allocator, material_scroll.container);
        self.source = try label(cx, material_scroll.content, "", S.text(12, 500, false));
        self.source.meta.ownership.meta.test_id = "plugin.challenge.source";
        self.key = try ui.box(cx, .{ .width = .fill(), .direction = .column, .flex_shrink = 0 }, .{});
        self.algorithm = try label(cx, self.key, "", S.text(11, 400, true));
        self.algorithm.meta.ownership.meta.test_id = "plugin.challenge.algorithm";
        self.material = try label(cx, self.key, "", S.text(12, 500, true));
        self.material.meta.ownership.meta.test_id = "plugin.challenge.material";
        try material_scroll.content.appendChild(cx.allocator, self.key);
        self.detail = try label(cx, material_scroll.content, "", S.text(12, 400, false));
        self.detail.meta.ownership.meta.test_id = "plugin.challenge.detail";
        self.input = try ui.widgets.Input(.{ .input_type = .password, .on_change = cx.on(Presenter, self, primaryChanged), .on_submit = cx.on(Presenter, self, submitted) }).mountResult(scope, cx);
        @import("app_theme.zig").styleInput(self.input);
        self.input.node.setStyleInline(cx.allocator, S.inputWrapper(S.field_height));
        self.input.input_container.setStyleInline(cx.allocator, S.input(S.field_height, false));
        self.input.input_container.meta.ownership.meta.test_id = "plugin.challenge.secret";
        self.input.input_container.behavior.interaction.a11y = .{ .role = .textbox, .label = "本次连接认证输入" };
        S.tuneInput(&self.input);
        if (self.input.node.meta.ownership.scope.scope) |input_scope| try input_scope.onCleanup(ui.widgets.input.InputResult, &self.input, secureOnDispose);
        try self.modal.body.appendChild(cx.allocator, self.input.node);
        const form_scroll = try ui.widgets.ScrollArea(.{ .height = 180 }).mount(scope, cx);
        self.fields_scroll = form_scroll.container;
        form_scroll.content.setStyleInline(cx.allocator, S.stack());
        try self.modal.body.appendChild(cx.allocator, form_scroll.container);
        for (&self.fields, 0..) |*field, i| {
            const root = try ui.box(cx, S.field(), .{});
            const text = try label(cx, root, "", S.text(11, 500, false));
            const input = try ui.widgets.Input(.{ .input_type = .password, .on_change = cx.on(FieldControl, field, FieldControl.changed), .on_submit = cx.on(FieldControl, field, FieldControl.submitted) }).mountResult(scope, cx);
            @import("app_theme.zig").styleInput(input);
            input.node.setStyleInline(cx.allocator, S.inputWrapper(S.field_height));
            input.input_container.setStyleInline(cx.allocator, S.input(S.field_height, false));
            var mutable_input = input;
            S.tuneInput(&mutable_input);
            field.* = .{ .presenter = self, .root = root, .label = text, .input = mutable_input };
            if (input.node.meta.ownership.scope.scope) |input_scope| try input_scope.onCleanup(ui.widgets.input.InputResult, &field.input, secureOnDispose);
            input.input_container.meta.ownership.meta.test_id = try std.fmt.bufPrint(&field.id, "plugin.challenge.answer.{d}", .{i});
            try root.appendChild(cx.allocator, input.node);
            try form_scroll.content.appendChild(cx.allocator, root);
            root.setDisplay(.none);
        }
        self.save_password = try scope.createSignal(bool, false);
        self.remember = try ui.widgets.Checkbox(.{ .checked = self.save_password, .label = "保存密码，下次连接自动使用", .box_size = @as(f32, 14), .label_font_size = @as(f32, 11) }).mount(scope, cx);
        self.remember.meta.ownership.meta.test_id = "plugin.challenge.remember";
        try self.modal.body.appendChild(cx.allocator, self.remember);
        const scroll = try ui.widgets.ScrollArea(.{ .height = 180 }).mount(scope, cx);
        self.choice_scroll = scroll.container;
        scroll.content.setStyleInline(cx.allocator, S.stack());
        try self.modal.body.appendChild(cx.allocator, scroll.container);
        for (&self.choices, 0..) |*choice, i| {
            // Challenge payloads may retire before the retained button/a11y projection.
            const value = try scope.createText(" ", .{});
            const button = try ui.widgets.Button(.{ .label = value, .variant = .secondary, .on_click = cx.on(Choice, choice, Choice.choose) }).mount(scope, cx);
            choice.* = .{ .presenter = self, .index = i, .root = button, .label = textNode(button).?, .value = value };
            button.meta.ownership.meta.test_id = try std.fmt.bufPrint(&choice.id, "plugin.challenge.choice.{d}", .{i});
            try scroll.content.appendChild(cx.allocator, button);
            button.setDisplay(.none);
        }
        self.problem = try label(cx, self.modal.body, "", S.text(11, 400, false));
        self.problem.meta.ownership.meta.test_id = "plugin.challenge.error";
        self.problem.setDisplay(.none);
        const footer = try ui.box(cx, S.footer(), .{});
        self.footer = footer;
        try self.modal.body.appendChild(cx.allocator, footer);
        // Action buttons are footer flex items themselves: no wrapper slot, so
        // display switching marks the button (and its text) dirty directly and
        // the footer never has to size a fit-width wrapper around a hidden
        // button. Reactive base_style keeps theme switches and hover/pressed
        // states working while the node still paints its own fill.
        const cancel_button = try ui.widgets.Button(.{
            .label = "取消",
            .variant = .secondary,
            .base_style = try @import("app_theme.zig").paintSignal(ui.BoxStyle, cx, scope, compactButton, .{ @as(f32, 48), false }),
            .on_click = cx.on(Presenter, self, cancel),
        }).mount(scope, cx);
        cancel_button.setStyle(cx.allocator, .flex_shrink, 0);
        cancel_button.meta.ownership.meta.test_id = "plugin.challenge.cancel";
        self.cancel_button = cancel_button;
        try footer.appendChild(cx.allocator, cancel_button);
        for (&self.trust_actions, 0..) |*action, i| {
            const label_signal = try scope.createText(" ", .{});
            self.trust_labels[i] = label_signal;
            const variant: ui.widgets.button.ButtonVariant = if (i == 1) .primary else .secondary;
            const button = try ui.widgets.Button(.{
                .label = label_signal,
                .variant = variant,
                .base_style = try @import("app_theme.zig").paintSignal(ui.BoxStyle, cx, scope, compactButton, .{ @as(f32, 84), i == 1 }),
                .on_click = cx.on(Choice, &self.choices[i], Choice.choose),
            }).mount(scope, cx);
            button.setStyle(cx.allocator, .flex_shrink, 0);
            if (i == 1) try @import("app_theme.zig").stylePrimary(cx, scope, button, null);
            action.* = button;
            try footer.appendChild(cx.allocator, button);
            button.setDisplay(.none);
        }
        self.single_action_label = try scope.createText(" ", .{});
        self.single_action = try ui.widgets.Button(.{
            .label = self.single_action_label,
            .variant = .primary,
            .base_style = try @import("app_theme.zig").paintSignal(ui.BoxStyle, cx, scope, compactButton, .{ @as(f32, 68), true }),
            .on_click = cx.on(Choice, &self.choices[0], Choice.choose),
        }).mount(scope, cx);
        self.single_action.setStyle(cx.allocator, .flex_shrink, 0);
        try @import("app_theme.zig").stylePrimary(cx, scope, self.single_action, null);
        try footer.appendChild(cx.allocator, self.single_action);
        self.single_action.setDisplay(.none);
        self.submit_disabled = try scope.createSignal(bool, true);
        self.submit_label = try scope.createText("确认", .{});
        self.submit_button = try ui.widgets.Button(.{ .label = self.submit_label, .disabled = self.submit_disabled, .variant = .primary, .on_click = cx.on(Presenter, self, submit) }).mount(scope, cx);
        try @import("app_theme.zig").stylePrimary(cx, scope, self.submit_button, self.submit_disabled);
        self.submit_button.meta.ownership.meta.test_id = "plugin.challenge.submit";
        try footer.appendChild(cx.allocator, self.submit_button);
        self.certificate = try Certificate.View.mount(cx, scope, .{ .context = self, .choose = certificateChoice, .cancel = certificateCancel });
        try self.modal.body.appendChild(cx.allocator, self.certificate.root);
        try cx.addAfterLayoutHook(self, fitCertificate);
        try scope.onCleanup(Presenter, self, cleanup);
        return self;
    }
    pub fn update(self: *Presenter, active_owner: ?identity.SessionHandle) !void {
        if (self.current) |current| {
            const state = self.host.stateFor(current.owner, current.request_id, current.generation);
            if (state == .pending and self.ownerVisible(current.owner)) return;
            if (state != .pending) self.hide();
        }
        var chosen: ?challenge.View = null;
        var index: usize = 0;
        while (self.host.snapshot(index, active_owner)) |view| : (index += 1) {
            if (view.state != .pending or !self.ownerVisible(view.owner)) continue;
            if (chosen == null or !view.background) chosen = view;
            if (!view.background) break;
        }
        const view = chosen orelse return;
        if (self.current != null) self.hide();
        self.clearInput();
        self.save_password.set(false);
        self.current = .{ .owner = view.owner, .request_id = view.request_id, .generation = view.generation, .kind = view.kind, .field_count = view.payload.fields.len, .choice_count = view.payload.choices.len };
        if (certificateChoices(view.payload)) {
            for (self.modal.body.children.items) |node| node.setDisplay(.none);
            self.certificate_mode = true;
            try self.certificate.show(view.payload);
            self.certificate.root.setDisplay(.flex);
            self.modal.body.setStyleInline(self.cx.allocator, Certificate.S.root());
            self.modal.dialog.setStyleInline(self.cx.allocator, S.panel(@min(Certificate.S.width, @max(160, self.cx.viewport.width - 16)), @min(Certificate.S.height, @max(160, self.cx.viewport.height - 16))));
            self.modal.dialog.behavior.interaction.a11y = .{ .role = .dialog, .label = self.certificate.title.getText().?.content };
            self.showProjection();
            return;
        }
        if (self.certificate_mode) {
            for (self.modal.body.children.items) |node| node.setDisplay(.flex);
            self.problem.setDisplay(.none);
            self.certificate.root.setDisplay(.none);
            self.certificate_mode = false;
            self.modal.dialog.setStyleInline(self.cx.allocator, .{ .width = .{ .px = S.width(.password) }, .height = .{ .fit = .{ .max = @max(160, self.cx.viewport.height - 16) } }, .border = .{ .radius = S.theme.radius.dialog }, .overflow_hidden = false });
            (try self.modal.dialog.style.ensureExtFallible(self.cx.allocator)).glass = null;
            self.modal.dialog.markRenderDirty();
            self.modal.dialog.behavior.interaction.a11y = .{ .role = .dialog };
            self.modal.body.setStyleInline(self.cx.allocator, .{ .direction = .column, .width = .fill(), .height = .{ .fit = .{} }, .padding = ui.Padding.all(S.padding), .gap = S.gap });
        }
        self.remember.setDisplay(if (view.payload.allow_save_password) .flex else .none);
        try self.title.setTextContent(self.cx.allocator, view.payload.title);
        self.title.clearTextLayout();
        self.title.markSizingDirty();
        const secret_fields = for (view.payload.fields) |field| {
            if (field.secret) break true;
        } else false;
        self.title_icon.setDisplay(if (view.kind == .trust_material or (view.kind == .secret_input and (view.payload.fields.len == 0 or secret_fields))) .flex else .none);
        const changed_key = std.mem.eql(u8, view.payload.title, "主机密钥已变更");
        const icon = if (changed_key) ui.icons.shield_alert else if (view.kind == .trust_material) ui.icons.shield_question else if (std.mem.eql(u8, view.payload.title, "解锁 SSH 私钥")) ui.icons.key_round else ui.icons.lock_keyhole;
        const tint = if (changed_key) S.theme.current().danger_ink else if (view.kind == .trust_material) S.theme.current().warn_ink else S.theme.current().accent;
        if (icon.icon_id) |id| if (icon.pickRep(18)) |rep| self.title_icon.setIcon(.{ .icon_id = id, .rep = rep, .tint = tint });
        try self.detail.setTextContent(self.cx.allocator, view.payload.detail);
        self.detail.clearTextLayout();
        self.detail.markSizingDirty();
        self.detail.setDisplay(if (view.payload.detail.len == 0) .none else .flex);
        try self.source.setTextContent(self.cx.allocator, if (view.background and view.payload.source_name.len == 0) "来自后台会话的请求" else view.payload.source_name);
        self.source.clearTextLayout();
        self.source.markSizingDirty();
        self.source.setDisplay(if (view.background or view.payload.source_name.len > 0) .flex else .none);
        const trust_actions = view.payload.choices.len == 2 and std.mem.eql(u8, view.payload.choices[0].value, "trust_once") and std.mem.eql(u8, view.payload.choices[1].value, "trust_save");
        const dismiss_action = view.payload.choices.len == 1 and std.mem.eql(u8, view.payload.choices[0].value, "dismiss");
        const confirm_action = view.payload.choices.len == 1 and std.mem.eql(u8, view.payload.choices[0].value, "accept");
        const single_footer_action = dismiss_action or confirm_action;
        const footer_choices = trust_actions or single_footer_action;
        const split = if (trust_actions) std.mem.indexOfScalar(u8, view.payload.material, '\n') else null;
        self.algorithm.setDisplay(if (split != null) .flex else .none);
        try self.algorithm.setTextContent(self.cx.allocator, if (split) |i| view.payload.material[0..i] else "");
        try self.material.setTextContent(self.cx.allocator, if (split) |i| view.payload.material[i + 1 ..] else view.payload.material);
        self.material.clearTextLayout();
        self.material.markSizingDirty();
        self.key.setDisplay(if (view.payload.material.len != 0) .flex else .none);
        self.material_scroll.setDisplay(if (view.background or view.payload.source_name.len != 0 or view.payload.material.len != 0 or view.payload.detail.len != 0) .flex else .none);
        self.material_scroll.setStyleInline(self.cx.allocator, .{ .width = .fill(), .height = .{ .fit = .{} }, .max_height = @max(80, self.cx.viewport.height - @as(f32, if (trust_actions) 120 else 320)), .padding = .{ .left = if (trust_actions) 26 else 0 } });
        self.cancel_button.setDisplay(if (dismiss_action) .none else .flex);
        self.footer.setStyleInline(self.cx.allocator, .{ .height = .{ .px = if (footer_choices) 28 else S.footer_height }, .margin = .{ .top = if (footer_choices) 2 else 0 } });
        self.input.node.setDisplay(if (view.kind == .secret_input and view.payload.fields.len == 0) .flex else .none);
        self.fields_scroll.setDisplay(if (view.payload.fields.len != 0) .flex else .none);
        self.fields_scroll.setStyle(self.cx.allocator, .height, .{ .fit = .{} });
        self.fields_scroll.setStyle(self.cx.allocator, .max_height, @max(120, self.cx.viewport.height - 320));
        for (&self.fields, 0..) |*field, i| {
            if (i >= view.payload.fields.len) {
                field.root.setDisplay(.none);
                continue;
            }
            const specification = view.payload.fields[i];
            try field.label.setTextContent(self.cx.allocator, specification.label);
            field.input.state.input_type = if (specification.secret) .password else .text;
            field.input.state.growable = !specification.secret;
            try field.input.state.applyExternalText(specification.initial_value);
            field.input.state.dirty = true;
            field.root.setDisplay(.flex);
        }
        self.choice_scroll.setDisplay(if (view.payload.choices.len != 0 and !footer_choices) .flex else .none);
        self.choice_scroll.setStyle(self.cx.allocator, .height, .{ .px = @min(@as(f32, @floatFromInt(view.payload.choices.len)) * 40, @max(80, self.cx.viewport.height - 360)) });
        self.submit_button.setDisplay(if (view.payload.choices.len != 0) .none else .flex);
        self.submit_label.set(view.payload.submit_label);
        for (&self.choices, 0..) |*choice, i| {
            if (i >= view.payload.choices.len) {
                choice.root.setDisplay(.none);
                continue;
            }
            choice.value.set(view.payload.choices[i].label);
            choice.root.setDisplay(if (footer_choices) .none else .flex);
            choice.root.meta.ownership.meta.test_id = if (footer_choices) null else std.fmt.bufPrint(&choice.id, "plugin.challenge.choice.{d}", .{i}) catch unreachable;
        }
        for (self.trust_actions, 0..) |button, i| {
            if (trust_actions) self.trust_labels[i].set(view.payload.choices[i].label);
            button.setDisplay(if (trust_actions) .flex else .none);
            button.meta.ownership.meta.test_id = if (trust_actions) (if (i == 0) "plugin.challenge.choice.0" else "plugin.challenge.choice.1") else null;
        }
        if (single_footer_action) self.single_action_label.set(view.payload.choices[0].label);
        self.single_action.setDisplay(if (single_footer_action) .flex else .none);
        self.single_action.meta.ownership.meta.test_id = if (single_footer_action) "plugin.challenge.choice.0" else null;
        self.refreshSubmit();
        self.showProjection();
    }

    fn showProjection(self: *Presenter) void {
        self.projection_revision +%= 1;
        // The presenter reuses one fit-sized dialog for choice, credential
        // and trust forms. Hidden slots have no measured layout until shown.
        self.modal.body.markSizingDirty();
        self.modal.dialog.markSizingDirty();
        self.open.set(true);
        self.cx.requestRedraw();
    }

    fn ownerVisible(self: *const Presenter, owner: challenge.Owner) bool {
        const resolver = self.owner_resolver orelse return true;
        return resolver.get(resolver.context, owner) != null;
    }

    fn resolveCurrentOwner(raw: *anyopaque) ?*ui.Node {
        const self: *Presenter = @ptrCast(@alignCast(raw));
        const current = self.current orelse return null;
        const resolver = self.owner_resolver orelse return null;
        return resolver.get(resolver.context, current.owner);
    }
    fn primaryChanged(self: *Presenter, _: []const u8) void {
        self.refreshSubmit();
    }
    fn certificateChoice(raw: *anyopaque, index: usize) void {
        const self: *Presenter = @ptrCast(@alignCast(raw));
        self.choose(index);
    }
    fn certificateCancel(raw: *anyopaque) void {
        const self: *Presenter = @ptrCast(@alignCast(raw));
        self.cancel();
    }
    fn cleanup(self: *Presenter) void {
        self.cx.removeAfterLayoutHook(self);
    }
    fn fitCertificate(raw: *anyopaque, _: u8, _: bool) ui.AfterLayoutResult {
        const self: *Presenter = @ptrCast(@alignCast(raw));
        if (!self.certificate_mode or !self.open.peek()) return .done;
        const w = @min(Certificate.S.width, @max(160, self.cx.viewport.width - 16));
        const h = @min(Certificate.S.height, @max(160, self.cx.viewport.height - 16));
        const style = self.modal.dialog.style;
        if (style.width == .px and @abs(style.width.px - w) < 0.1 and style.height == .px and @abs(style.height.px - h) < 0.1) return .done;
        self.modal.dialog.setStyleInline(self.cx.allocator, .{ .width = .{ .px = w }, .height = .{ .px = h } });
        return .needs_layout;
    }
    fn refreshSubmit(self: *Presenter) void {
        const current = self.current orelse {
            self.submit_disabled.set(true);
            return;
        };
        var allowed = true;
        if (current.field_count != 0) {
            var index: usize = 0;
            while (self.host.snapshot(index, null)) |view| : (index += 1) if (view.owner.eql(current.owner) and view.request_id == current.request_id and view.generation == current.generation) {
                for (view.payload.fields, self.fields[0..view.payload.fields.len]) |specification, field| {
                    const value = field.input.state.getText();
                    if ((!specification.allow_empty and value.len == 0) or value.len > specification.max_bytes or std.mem.indexOfScalar(u8, value, 0) != null) allowed = false;
                    if (specification.confirmation) |confirmation| if (!std.mem.eql(u8, value, confirmation)) {
                        allowed = false;
                    };
                }
                break;
            };
        } else if (current.kind == .secret_input) allowed = self.input.state.getText().len != 0;
        self.submit_disabled.set(!allowed);
    }
    fn submitted(self: *Presenter, _: []const u8) void {
        self.submit();
    }
    fn submit(self: *Presenter) void {
        const current = self.current orelse return;
        if (current.choice_count != 0) return;
        var answers: [16][]const u8 = undefined;
        if (current.field_count != 0) {
            for (self.fields[0..current.field_count], 0..) |field, i| {
                if (field.input.state.imeIsComposing()) return;
                answers[i] = field.input.state.getText();
            }
            if (!self.prefill_edited) if (self.prefill_window) |window| {
                if (self.prefill_guard) |guard| if (!guard.valid(guard.context, window, self.prefill_expires_ns)) {
                    self.clearInput();
                    self.fail("自动填入内容已过期，请重新填写");
                    return;
                };
            };
            self.send(current, .{ .fields = answers[0..current.field_count] });
            return;
        }
        const reply: challenge.Reply = switch (current.kind) {
            .secret_input => blk: {
                const secret = self.input.state.getText();
                if (secret.len == 0) {
                    self.fail("请输入本次认证信息");
                    return;
                }
                break :blk .{ .secret_input = secret };
            },
            .trust_material => .{ .trust_material = true },
            .choice => return,
        };
        self.send(current, reply);
    }
    fn choose(self: *Presenter, index: usize) void {
        const current = self.current orelse return;
        var i: usize = 0;
        while (self.host.snapshot(i, null)) |view| : (i += 1) if (view.owner.eql(current.owner) and view.request_id == current.request_id and view.generation == current.generation) {
            if (index >= view.payload.choices.len) return;
            self.send(current, .{ .choice = view.payload.choices[index].value });
            return;
        };
    }
    fn send(self: *Presenter, current: Current, reply: challenge.Reply) void {
        if (!self.ownerVisible(current.owner)) return;
        const ns = @import("../platform/realtime.zig").monotonicNs();
        self.host.submitPasswordAnswer(current.owner, current.request_id, current.generation, reply, @intCast(@max(0, ns) / std.time.ns_per_ms), self.remember.style.display != .none and self.save_password.peek()) catch |err| {
            self.clearInput();
            self.fail(@errorName(err));
            return;
        };
        self.hide();
    }
    fn cancel(self: *Presenter) void {
        const current = self.current orelse return;
        if (!self.ownerVisible(current.owner)) return;
        _ = self.host.withdraw(current.owner, current.request_id, current.generation) catch {};
        self.hide();
    }
    fn openChanged(self: *Presenter, value: bool) void {
        if (!value) {
            // Let composing text consume Escape before challenge cancellation.
            if (self.input.state.imeIsComposing()) return;
            for (self.fields) |field| if (field.input.state.imeIsComposing()) return;
            self.cancel();
        }
    }
    fn hide(self: *Presenter) void {
        self.projection_revision +%= 1;
        self.clearInput();
        self.current = null;
        self.submit_disabled.set(true);
        self.open.set(false);
        self.cx.requestRedraw();
    }
    pub fn prefill(self: *Presenter, owner: challenge.Owner, request_id: u64, generation: u64, code: []const u8, window: u64, expires_ns: ?i128, guard: PrefillGuard) !bool {
        const current = self.current orelse return false;
        if (!current.owner.eql(owner) or current.request_id != request_id or current.generation != generation or current.field_count != 1 or self.prefill_edited) return false;
        const field = &self.fields[0];
        if (field.input.state.imeIsComposing()) return false;
        if (self.prefill_window) |old| {
            if (old == window) return false;
        } else if (field.input.state.getText().len != 0) return false;
        try field.input.state.applyExternalText(code);
        self.prefill_window = window;
        self.prefill_expires_ns = expires_ns;
        self.prefill_guard = guard;
        self.refreshSubmit();
        self.cx.requestRedraw();
        return true;
    }
    fn clearInput(self: *Presenter) void {
        self.prefill_window = null;
        self.prefill_expires_ns = null;
        self.prefill_guard = null;
        self.prefill_edited = false;
        for (&self.fields) |*field| wipe(&field.input);
        wipe(&self.input);
        self.problem.setTextContent(self.cx.allocator, "") catch {};
        self.problem.setDisplay(.none);
    }
    fn wipe(input: *ui.widgets.input.InputResult) void {
        secureOnDispose(input);
        if (input.value) |value| value.set("");
        input.state.applyExternalText("") catch {};
        input.state.dirty = true;
    }
    fn secureOnDispose(input: *ui.widgets.input.InputResult) void {
        // This runs in the Input's own scope, before its state and owned model
        // are disposed. Never depend on parent scope/state destruction order.
        if (input.value) |value| if (value.slice_store) |store| {
            for (store.bufs) |buffer| std.crypto.secureZero(u8, buffer);
        };
        // Prevent undo or retained widget buffers restoring an earlier secret.
        for (&input.state.undo_stack) |*snapshot| if (snapshot.text) |bytes| std.crypto.secureZero(u8, @constCast(bytes));
        for (&input.state.redo_stack) |*snapshot| if (snapshot.text) |bytes| std.crypto.secureZero(u8, @constCast(bytes));
        if (input.state.input_overflow) |bytes| std.crypto.secureZero(u8, bytes);
        std.crypto.secureZero(u8, &input.state.buffer);
    }
    fn fail(self: *Presenter, message: []const u8) void {
        if (self.certificate_mode) {
            self.certificate.fail(message);
            self.cx.requestRedraw();
            return;
        }
        self.problem.setTextContent(self.cx.allocator, message) catch {};
        self.problem.setDisplay(if (message.len == 0) .none else .flex);
        self.cx.requestRedraw();
    }
};
fn certificateChoices(payload: challenge.Payload) bool {
    return payload.certificate_trust != null and payload.choices.len == 3 and
        std.mem.eql(u8, payload.choices[0].value, "reject") and
        std.mem.eql(u8, payload.choices[1].value, "once") and
        std.mem.eql(u8, payload.choices[2].value, "persistent");
}
fn compactButton(width: f32, primary: bool) ui.BoxStyle {
    var style = S.button(width, primary, false);
    style.height = .{ .px = 28 };
    style.font_size = 12;
    style.corner_radius = 6;
    style.border = .{ .radius = 6 };
    return style;
}
fn label(cx: *ui.Cx, parent: *ui.Node, text: []const u8, style: ui.TextStyle) !*ui.Node {
    const node = try ui.text(cx, text, style);
    node.setStyle(cx.allocator, .width, .fill());
    try parent.appendChild(cx.allocator, node);
    return node;
}
fn textNode(node: *ui.Node) ?*ui.Node {
    if (node.getText() != null) return node;
    for (node.children.items) |child| if (textNode(child)) |found| return found;
    return null;
}

test "scoped challenge replaces a choice with a measurable input form" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 600);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(allocator, null, cx.owner);
    defer scope.dispose();
    const services = try @import("challenge_window_host.zig").Services.mount(cx, scope);
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(92) };
    services.active_owner = owner;
    try services.host.offer(owner, 1, 1, .choice, .{ .title = "Confirm", .detail = "First form", .choices = &.{.{ .label = "Continue", .value = "continue" }} }, std.math.maxInt(u64));
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    const view = services.view;
    try std.testing.expect(view.choices[0].root.globalRect().h > 0);
    view.cancel();
    try services.host.offer(owner, 2, 1, .secret_input, .{ .title = "Prompt", .detail = "Second form", .fields = &.{.{ .label = "Value", .secret = false, .initial_value = "default" }} }, std.math.maxInt(u64));
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expect(view.fields[0].input.input_container.globalRect().h > 0);
    try std.testing.expect(view.submit_button.globalRect().w > 0);
    try std.testing.expectEqualStrings("default", view.fields[0].input.state.getText());
}

test "challenge presenter public defaults preserve edits and cancel or reopen cannot restore old text" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 600);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(allocator, null, cx.owner);
    defer scope.dispose();
    var host = challenge.Host.init(allocator);
    defer host.deinit();
    const presenter = try Presenter.mount(cx, scope, &host);
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(96) };
    // The public default must survive the native Input's usual 2 KB capacity.
    const initial_value: [3072]u8 = @splat('d');
    try host.offer(owner, 1, 1, .secret_input, .{ .title = "Prompt", .fields = &.{.{ .label = "Value", .secret = false, .initial_value = &initial_value, .allow_empty = true }} }, std.math.maxInt(u64));
    try presenter.update(owner);
    for (0..3) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    const input = &presenter.fields[0].input;
    try std.testing.expectEqualStrings(&initial_value, input.state.getText());
    try std.testing.expectEqual(.text, input.state.input_type);
    try std.testing.expectEqual(.none, presenter.title_icon.style.display);
    try std.testing.expect(!presenter.submit_disabled.peek());
    cx.setFocus(input.input_container);
    cx.handleKeyDown(.a, .{ .super = true });
    cx.handleTextInput("edited");
    try presenter.update(owner);
    cx.layout();
    _ = cx.render();
    try std.testing.expectEqualStrings("edited", input.state.getText());
    try std.testing.expect(presenter.prefill_edited);
    presenter.cancel();
    try std.testing.expectEqual(challenge.State.withdrawn, host.stateFor(owner, 1, 1).?);
    try std.testing.expect(host.takeAnswer(owner, 1, 1) == null);
    try std.testing.expectEqualStrings("", input.state.getText());
    try std.testing.expectEqual(@as(u8, 0), input.state.undo_count);
    try std.testing.expectEqual(@as(u8, 0), input.state.redo_count);
    for (input.state.input_overflow.?) |byte| try std.testing.expectEqual(@as(u8, 0), byte);

    try host.offer(owner, 2, 1, .secret_input, .{ .title = "Prompt", .fields = &.{.{ .label = "Value", .secret = false, .initial_value = "next", .allow_empty = true }} }, std.math.maxInt(u64));
    try presenter.update(owner);
    cx.layout();
    cx.setFocus(input.input_container);
    cx.handleKeyDown(.z, .{ .super = true });
    try std.testing.expectEqualStrings("next", input.state.getText());
    cx.handleKeyDown(.a, .{ .super = true });
    cx.handleKeyDown(.delete, .{});
    try std.testing.expectEqualStrings("", input.state.getText());
    try std.testing.expect(!presenter.submit_disabled.peek());
    cx.handleKeyDown(.@"return", .{});
    var answer = host.takeAnswer(owner, 2, 1).?;
    defer answer.deinit();
    try std.testing.expectEqualStrings("", answer.value.fields[0]);
    try std.testing.expect(host.takeAnswer(owner, 2, 1) == null);
    try std.testing.expect(!presenter.isVisible());
}

test "challenge presenter field validation preserves authentication defaults and explicit empty credentials" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 600);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(allocator, null, cx.owner);
    defer scope.dispose();
    var host = challenge.Host.init(allocator);
    defer host.deinit();
    const presenter = try Presenter.mount(cx, scope, &host);
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(97) };
    try host.offer(owner, 1, 1, .secret_input, .{ .title = "Authentication", .fields = &.{.{ .label = "Response", .max_bytes = 3, .confirmation = "yes" }} }, std.math.maxInt(u64));
    try presenter.update(owner);
    try std.testing.expectEqual(.flex, presenter.title_icon.style.display);
    try std.testing.expectEqual(.password, presenter.fields[0].input.state.input_type);
    for ([_][]const u8{ "", "long", "a\x00b", "no" }) |invalid| {
        try presenter.fields[0].input.state.applyExternalText(invalid);
        presenter.refreshSubmit();
        try std.testing.expect(presenter.submit_disabled.peek());
    }
    try presenter.fields[0].input.state.applyExternalText("yes");
    presenter.refreshSubmit();
    try std.testing.expect(!presenter.submit_disabled.peek());
    presenter.submit();
    var answer = host.takeAnswer(owner, 1, 1).?;
    defer answer.deinit();
    try std.testing.expectEqualStrings("yes", answer.value.fields[0]);
    try std.testing.expectEqualStrings("", presenter.fields[0].input.state.getText());

    try host.offer(owner, 2, 1, .secret_input, .{ .title = "Password" }, std.math.maxInt(u64));
    try presenter.update(owner);
    try std.testing.expectEqual(.flex, presenter.title_icon.style.display);
    try std.testing.expect(presenter.submit_disabled.peek());
    presenter.cancel();
    try host.offer(owner, 3, 1, .secret_input, .{ .title = "HTTP authentication", .fields = &.{
        .{ .label = "Username", .secret = false, .allow_empty = true },
        .{ .label = "Password", .allow_empty = true },
    } }, std.math.maxInt(u64));
    try presenter.update(owner);
    try std.testing.expectEqual(.flex, presenter.title_icon.style.display);
    try std.testing.expectEqual(.text, presenter.fields[0].input.state.input_type);
    try std.testing.expectEqual(.password, presenter.fields[1].input.state.input_type);
    try std.testing.expect(!presenter.submit_disabled.peek());
    presenter.submit();
    var credentials = host.takeAnswer(owner, 3, 1).?;
    defer credentials.deinit();
    try std.testing.expectEqualStrings("", credentials.value.fields[0]);
    try std.testing.expectEqualStrings("", credentials.value.fields[1]);
}

test "certificate trust presenter keeps complete material scrollable and all three exact decisions accessible" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 480);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(allocator, null, cx.owner);
    defer scope.dispose();
    var host = challenge.Host.init(allocator);
    defer host.deinit();
    const presenter = try Presenter.mount(cx, scope, &host);
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(93), .generation = 1 };
    const subject = "CN=certificate-with-a-long-name.internal.example, OU=Management, O=Example Hardware, L=Shanghai, ST=Shanghai, C=CN";
    for ([_][]const u8{ "reject", "once", "persistent" }, 0..) |expected, i| {
        const request_id = i + 1;
        try host.offer(owner, request_id, 1, .choice, .{
            .title = "信任 BMC 证书",
            .source_name = "BMC · iKVM",
            .detail = "通过可信渠道核对原始 BMC 目标和指纹后，再选择信任范围。\n拒绝会停止连接，且不会发送 BMC 凭据。",
            .certificate_trust = .{ .authority = "bmc.example.test:443", .leaf_fingerprint = @splat(1), .chain_fingerprint = @splat(2), .subject = subject, .issuer = subject, .valid_from = "2025-01-01 00:00:00 UTC", .valid_until = "2035-01-01 00:00:00 UTC", .failures = "- 证书颁发者不受信任\n- 证书主机名与目标不匹配\n- 证书总有效期超过系统允许上限", .scope_changed = i == 2 },
            .choices = &.{ .{ .value = "reject", .label = "拒绝连接" }, .{ .value = "once", .label = "仅本次信任" }, .{ .value = "persistent", .label = "保存并继续" } },
        }, std.math.maxInt(u64));
        try presenter.update(owner);
        for (0..16) |_| {
            var unused: [1]std.c.pollfd = undefined;
            _ = std.c.poll(&unused, 0, 16);
            cx.advanceFrameClock();
            cx.layout();
            _ = cx.render();
        }
        const view = presenter.certificate;
        try std.testing.expect(presenter.certificate_mode);
        try std.testing.expectEqualStrings(subject, view.subject.getText().?.content);
        try std.testing.expectEqualStrings(subject, view.issuer.getText().?.content);
        try std.testing.expectEqual(@as(usize, 64), view.leaf.getText().?.content.len);
        try std.testing.expectEqual(@as(usize, 64), view.chain.getText().?.content.len);
        try std.testing.expectEqual(@as(f32, 560), presenter.modal.dialog.globalRect().w);
        try std.testing.expectEqual(@as(f32, 464), presenter.modal.dialog.globalRect().h);
        const scroll = view.scroll.container.globalRect();
        try std.testing.expect(view.scroll.content.globalRect().h > scroll.h);
        for (view.action_nodes) |button| {
            const rect = button.globalRect();
            try std.testing.expect(rect.y >= scroll.y + scroll.h);
            try std.testing.expect(rect.y + rect.h <= 480);
            const text = textNode(button).?.globalRect();
            try std.testing.expectApproxEqAbs(rect.x + rect.w / 2, text.x + text.w / 2, 0.5);
        }
        const action = view.action_nodes[i];
        const rect = action.globalRect();
        cx.handleClick(rect.x + rect.w / 2, rect.y + rect.h / 2);
        var answer = host.takeAnswer(owner, request_id, 1).?;
        defer answer.deinit();
        try std.testing.expectEqualStrings(expected, answer.value.choice);
        try std.testing.expect(!presenter.isVisible());
    }
    // Reusing the retained presenter for a password must restore its original
    // generic form, without hidden TLS actions or a forced certificate height.
    try host.offer(owner, 4, 1, .secret_input, .{ .title = "Password" }, std.math.maxInt(u64));
    try presenter.update(owner);
    cx.layout();
    try std.testing.expect(!presenter.certificate_mode);
    try std.testing.expect(presenter.certificate.root.style.display == .none);
    try std.testing.expect(presenter.input.node.style.display == .flex);
    try std.testing.expect(presenter.remember.style.display == .none);
}

test "trust material host key layout check" {
    const previous_theme = S.theme.currentName();
    defer S.theme.select(previous_theme);
    S.theme.select(.dark);
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 600);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(allocator, null, cx.owner);
    defer scope.dispose();
    const services = try @import("challenge_window_host.zig").Services.mount(cx, scope);
    const presenter = services.view;
    cx.setTheme(S.theme.widgetTheme(.dark));
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(94), .generation = 1 };
    services.active_owner = owner;
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try services.host.offer(owner, 1, 1, .trust_material, .{
        .title = "核对主机密钥",
        .source_name = "R97N1 · root@192.168.27.129:22 · 第 1 跳",
        .detail = "请通过可信渠道核对指纹。仅本次信任不会保存密钥。",
        .material = "ecdsa-sha2-nistp256\nSHA256:GQN8tvXmiXYctrGCZxVaeSwneDWP/tkJE4VnMha92L0",
        .choices = &.{ .{ .value = "trust_once", .label = "仅本次信任" }, .{ .value = "trust_save", .label = "保存并继续" } },
    }, std.math.maxInt(u64));
    try presenter.update(owner);
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    const title_rect = presenter.title.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 82), presenter.material_scroll.globalRect().h, 0.5);
    try std.testing.expectEqual(title_rect.x, presenter.source.globalRect().x);
    try std.testing.expectEqual(title_rect.x, presenter.material.globalRect().x);
    try std.testing.expectEqualStrings("ecdsa-sha2-nistp256", presenter.algorithm.getText().?.content);
    try std.testing.expect(presenter.material.globalRect().y < presenter.detail.globalRect().y);
    const icon_rect = presenter.title_icon.globalRect();
    try std.testing.expect(title_rect.w > 0 and title_rect.h > 0);
    try std.testing.expect(title_rect.x >= icon_rect.x + icon_rect.w);
    const footer = presenter.submit_button.parent.?;
    const cancel_btn = footer.children.items[0];
    const cancel_rect = cancel_btn.globalRect();
    const trust0_rect = presenter.trust_actions[0].globalRect();
    const trust1_rect = presenter.trust_actions[1].globalRect();
    try std.testing.expectEqual(@as(f32, 84), trust0_rect.w);
    try std.testing.expectEqual(@as(f32, 84), trust1_rect.w);
    try std.testing.expectEqual(@as(f32, 28), trust0_rect.h);
    try std.testing.expectEqual(@as(f32, 28), trust1_rect.h);
    try std.testing.expect(cancel_rect.x + cancel_rect.w < trust0_rect.x);
    try std.testing.expect(trust0_rect.x + trust0_rect.w < trust1_rect.x);
    try std.testing.expectApproxEqAbs(cancel_rect.y, trust0_rect.y, 0.5);
    try std.testing.expectApproxEqAbs(cancel_rect.y, trust1_rect.y, 0.5);
    // Trust actions are direct footer children and carry their own display,
    // so no fit-width wrapper can be left behind at zero width.
    try std.testing.expectEqual(ui.types.Display.flex, presenter.trust_actions[0].style.display);
    try std.testing.expectEqual(ui.types.Display.flex, presenter.trust_actions[1].style.display);
    try std.testing.expectEqual(ui.types.Display.none, presenter.submit_button.style.display);
    try std.testing.expect(presenter.trust_actions[1].parent == footer);
    // The surface is painted by the action node itself, not only by the
    // primary gradient effect: a frame that shows the button before that
    // effect runs still has to draw a fill.
    try std.testing.expect(presenter.trust_actions[0].getBackground().a > 0);
    try std.testing.expect(presenter.trust_actions[1].getBackground().a > 0);
    const center_x = trust1_rect.x + trust1_rect.w / 2;
    const center_y = trust1_rect.y + trust1_rect.h / 2;
    var painted = false;
    for (cx.render()) |item| switch (item) {
        .fill_rect => |rect| {
            if (rect.color.a > 0 and center_x >= rect.x and center_x <= rect.x + rect.w and center_y >= rect.y and center_y <= rect.y + rect.h) painted = true;
        },
        .gradient_rect => |rect| {
            if (center_x >= rect.x and center_x <= rect.x + rect.w and center_y >= rect.y and center_y <= rect.y + rect.h) painted = true;
        },
        else => {},
    };
    try std.testing.expect(painted);

    S.theme.select(.light);
    cx.setTheme(S.theme.widgetTheme(.light));
    try cx.setTestFrameStep(100);
    for (0..4) |_| {
        cx.advanceFrameClock();
        cx.layout();
        _ = cx.render();
    }
    try std.testing.expectEqual(compactButton(48, false).background.?, cancel_btn.getBackground());
    try std.testing.expectEqual(compactButton(84, false).background.?, presenter.trust_actions[0].getBackground());
    try std.testing.expectEqual(compactButton(84, true).background.?, presenter.trust_actions[1].getBackground());
    try std.testing.expectEqual(@as(f32, 48), cancel_btn.globalRect().w);
    try std.testing.expectEqual(@as(f32, 84), presenter.trust_actions[0].globalRect().w);
    try std.testing.expectEqual(@as(f32, 84), presenter.trust_actions[1].globalRect().w);
    try std.testing.expectEqual(@as(f32, 28), presenter.trust_actions[1].globalRect().h);
}

test "single-choice dismiss and accept actions render cleanly in the footer" {
    const allocator = std.testing.allocator;
    const cx = try ui.Cx.init(allocator, std.testing.io);
    defer cx.deinit();
    cx.setViewport(860, 600);
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const scope = try ui.Scope.init(allocator, null, cx.owner);
    defer scope.dispose();
    var host = challenge.Host.init(allocator);
    defer host.deinit();
    const presenter = try Presenter.mount(cx, scope, &host);
    const owner: identity.SessionHandle = .{ .session_id = @fromBackingInt(99) };

    try host.offer(owner, 1, 1, .choice, .{
        .title = "暂不支持此操作",
        .source_name = "http://10.2.68.104",
        .detail = "暂不支持下载文件。",
        .choices = &.{.{ .value = "dismiss", .label = "确定" }},
    }, std.math.maxInt(u64));
    try presenter.update(owner);
    cx.layout();
    try std.testing.expectEqual(ui.types.Display.none, presenter.choice_scroll.style.display);
    try std.testing.expectEqual(ui.types.Display.none, presenter.cancel_button.style.display);
    try std.testing.expectEqual(ui.types.Display.flex, presenter.single_action.style.display);
    try std.testing.expectEqualStrings("plugin.challenge.choice.0", presenter.single_action.meta.ownership.meta.test_id.?);
    presenter.choose(0);
    var dismiss_answer = host.takeAnswer(owner, 1, 1).?;
    defer dismiss_answer.deinit();
    try std.testing.expectEqualStrings("dismiss", dismiss_answer.value.choice);

    try host.offer(owner, 2, 1, .choice, .{
        .title = "网页确认",
        .source_name = "http://10.2.68.104",
        .detail = "确认继续？",
        .choices = &.{.{ .value = "accept", .label = "确定" }},
    }, std.math.maxInt(u64));
    try presenter.update(owner);
    cx.layout();
    try std.testing.expectEqual(ui.types.Display.none, presenter.choice_scroll.style.display);
    try std.testing.expectEqual(ui.types.Display.flex, presenter.cancel_button.style.display);
    try std.testing.expectEqual(ui.types.Display.flex, presenter.single_action.style.display);
    try std.testing.expectEqualStrings("plugin.challenge.choice.0", presenter.single_action.meta.ownership.meta.test_id.?);
    presenter.choose(0);
    var accept_answer = host.takeAnswer(owner, 2, 1).?;
    defer accept_answer.deinit();
    try std.testing.expectEqualStrings("accept", accept_answer.value.choice);
}
