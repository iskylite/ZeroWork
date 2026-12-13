const std = @import("std");
const ui = @import("ui");
const view = @import("config/settings_content_view.zig");
const settings_styles = @import("config/settings_styles.zig");
comptime {
    _ = @import("application_data_cleanup_ui_tests.zig");
}
test "settings card and interaction colors remain distinct across builtin themes" {
    const theme = settings_styles.theme;
    const color_contract = @import("ui/theme_states.zig");
    const previous = theme.currentName();
    const material = theme.materialParameters();
    defer {
        _ = theme.setMaterialParameters(material.transparency, material.blur);
        theme.select(previous);
    }
    for (@import("config/theme_presets.zig").ids) |id| {
        errdefer std.debug.print("settings contrast: {s}\n", .{id});
        theme.selectTokens(@import("config/theme_registry.zig").builtinTokens(id));
        for ([_]f32{ 0, 7, 50, 100 }) |transparency| {
            _ = theme.setMaterialParameters(transparency, 0);
            const colors = theme.current();
            const parent = colors.overlay.withAlpha(255);
            const card = theme.patchPaint(theme.settingsCard().withAlpha(theme.layerAlpha(2)), parent);
            const hovered = theme.patchPaint(settings_styles.cardHover(), card);
            const selected = theme.patchPaint(settings_styles.selectionBackground(false), parent);
            const selected_hover = theme.patchPaint(settings_styles.selectionBackground(true), parent);
            // Light cards retain their quiet tint as material alpha falls;
            // dark cards compensate the tint to retain their stronger separation.
            try std.testing.expect(color_contract.contrast(card, parent) >= (if (theme.currentName() == .dark) @as(f64, 1.18) else 1.01));
            try std.testing.expect(color_contract.contrast(hovered, card) >= 1.05);
            try std.testing.expect(color_contract.contrast(selected, parent) >= 1.12);
            try std.testing.expect(color_contract.contrast(selected_hover, selected) >= 1.03);
            try std.testing.expect(color_contract.contrast(hovered, colors.fg_2) >= 4.5);
            try std.testing.expect(color_contract.contrast(selected_hover, colors.fg_1) >= 4.5);
        }
    }
}
test "settings content mount is analyzed for all page branches" {
    const Fn = *const fn (*ui.Cx, *ui.Scope, *@import("config/settings_controller.zig").Controller, view.Hooks) anyerror!*ui.Node;
    const mount: Fn = view.mountContent;
    std.mem.doNotOptimizeAway(mount);
}

test "settings header interaction is released with its accordion before page theme publication" {
    const a = std.testing.allocator;
    const controls = @import("config/settings_parts/settings_controls.zig");
    const cx = try ui.Cx.init(a, std.testing.io);
    defer cx.deinit();
    cx.setViewport(600, 480);
    const scope = try ui.Scope.init(a, null, cx.owner);
    defer scope.dispose();
    cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
    const item = try ui.widgets.AccordionItem(.{ .title = "设置", .expanded = true }).mount(scope, cx);
    _ = try controls.sectionHeader(cx, scope, item, ui.icons.settings, true, "设置摘要", "settings.lifecycle");
    try cx.root.?.appendChild(a, item.item);
    cx.layout();
    _ = cx.render();
    item.header.behavior.events.on_hover.?.invoke();
    try std.testing.expectEqual(settings_styles.cardHover(), item.header.getBackground());
    cx.detachChild(cx.root.?, item.item);
    cx.destroyDetached(item.item);
    // The parent page remains alive, as during a settings rebuild. Publishing
    // a theme must not call a style observer against the destroyed header.
    cx.setTheme(&ui.theme.light);
    cx.setTheme(&ui.theme.dark);
    cx.layout();
    _ = cx.render();
}
fn changed(_: *anyopaque) void {}
fn request(_: *anyopaque, _: view.Key, _: *ui.Node) void {}
fn action(_: *anyopaque, _: view.Action) void {}
fn providers(_: *anyopaque, cx: *ui.Cx, _: *ui.Scope) anyerror!*ui.Node {
    return ui.box(cx, .{}, .{});
}

fn tallProviders(_: *anyopaque, cx: *ui.Cx, _: *ui.Scope) anyerror!*ui.Node {
    // A deterministic long Provider fixture exercises the real page ScrollArea
    // without pretending that a network response or sample provider is live.
    return ui.box(cx, .{ .width = .fill(), .height = .{ .px = 1200 }, .flex_shrink = 0 }, .{});
}
test "eight live settings contents mount with an owned draft" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const root = try ui.box(cx, .{}, .{});
    cx.root = root;
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    var controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{});
    defer controller.deinit();
    var context: u8 = 0;
    for (0..13) |page| {
        controller.model.selectPage(page);
        const content = try view.mountContent(cx, scope, &controller, .{ .context = &context, .changed = changed, .request_edit = request, .action = action, .mount_providers = providers });
        try root.appendChild(cx.allocator, content);
    }
}
fn textNode(node: *ui.Node, needle: []const u8) ?*ui.Node {
    if (node.getText()) |text| if (std.mem.eql(u8, text.content, needle)) return node;
    for (node.children.items) |child| if (textNode(child, needle)) |found| return found;
    return null;
}
fn appearanceRequest(_: *anyopaque, _: @import("config/appearance_ui_context.zig").Command) void {}
test "appearance reads actual draft and theme click updates controller" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const root = try ui.box(cx, .{}, .{});
    cx.root = root;
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    var controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{});
    defer controller.deinit();
    try controller.editKey("ui", "font_size", .{ .unsigned = 21 });
    controller.theme_library.open = true;
    controller.folded_sections = 0;
    var registry = try @import("config/theme_registry.zig").Registry.init(std.testing.allocator);
    defer registry.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var runtime = try @import("config/runtime_config.zig").RuntimeConfig.loadOrDefault(std.testing.io, tmp.dir, std.testing.allocator, "config.toml");
    defer runtime.deinit();
    var context: u8 = 0;
    var appearance: @import("config/appearance_ui_context.zig").Context = .{ .registry = &registry, .runtime = &runtime, .context = &context, .request = appearanceRequest };
    const content = try view.mountContent(cx, scope, &controller, .{ .context = &context, .changed = changed, .request_edit = request, .action = action, .appearance = &appearance });
    try root.appendChild(cx.allocator, content);
    controller.model.selectPage(1);
    const terminal = try view.mountPage(cx, scope, &controller, .{ .context = &context, .changed = changed, .request_edit = request, .action = action, .appearance = &appearance });
    try root.appendChild(cx.allocator, terminal.root);
    const size = byId(terminal.root, "settings.field.font_size").?;
    try std.testing.expect(textNode(size, "21") != null);
    const card = byId(content, "settings.theme.dracula").?;
    const click = card.behavior.events.on_click.?;
    click.callback(click.context);
    try std.testing.expectEqualStrings("dracula", controller.model.value.ui.theme);
}

fn byId(node: *ui.Node, id: []const u8) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |value| if (std.mem.eql(u8, value, id)) return node;
    for (node.children.items) |child| if (byId(child, id)) |found| return found;
    return null;
}
test "auto shell integration global toggle edits settings without affecting live sessions" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    const mounted = try f.mount();
    const toggle = byId(mounted.root, "settings.field.auto_shell_integration").?;
    try std.testing.expect(f.controller.model.value.ssh.auto_shell_integration);
    f.cx.setFocus(toggle);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(!f.controller.model.value.ssh.auto_shell_integration);
    try std.testing.expect(f.controller.model.dirty and f.controller.canSave());
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(f.controller.model.value.ssh.auto_shell_integration);
    try std.testing.expect(!f.controller.model.dirty);
}

test "AI settings filtered fields retain body and footer without a missing Provider action" {
    const ProviderHooks = struct {
        mounted: bool = false,
        action_count: usize = 0,

        fn mount(raw: *anyopaque, cx: *ui.Cx, _: *ui.Scope) anyerror!*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.mounted = true;
            const node = try ui.box(cx, .{}, .{});
            node.meta.ownership.meta.test_id = "test.providers";
            return node;
        }
        fn mountAction(raw: *anyopaque, cx: *ui.Cx, _: *ui.Scope) anyerror!*ui.Node {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.action_count += 1;
            // Match the real host: the action needs the already mounted list.
            if (!self.mounted) return error.ProviderViewUnavailable;
            const node = try ui.box(cx, .{}, .{});
            node.meta.ownership.meta.test_id = "test.providers.add";
            return node;
        }
    };
    const cases = [_]struct { query: []const u8, section: []const u8, providers: bool, page: usize }{
        .{ .query = "permission_mode", .section = "settings.ai.permissions", .providers = false, .page = 6 },
        .{ .query = "redact_ip", .section = "settings.ai.context", .providers = false, .page = 8 },
        .{ .query = "error_hint", .section = "settings.ai.behavior", .providers = false, .page = 6 },
        .{ .query = "Provider", .section = "test.providers", .providers = true, .page = 5 },
        .{ .query = "", .section = "settings.ai.permissions", .providers = false, .page = 6 },
    };
    for (cases) |case| {
        const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
        defer cx.deinit();
        cx.root = try ui.box(cx, .{}, .{});
        const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
        defer scope.dispose();
        var controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{});
        defer controller.deinit();
        controller.model.selectPage(case.page);
        controller.folded_sections = 0;
        try controller.setSearch(case.query);
        var context: ProviderHooks = .{};
        const mounted = try view.mountPage(cx, scope, &controller, .{
            .context = &context,
            .changed = changed,
            .request_edit = request,
            .action = action,
            .mount_providers = ProviderHooks.mount,
            .mount_provider_action = ProviderHooks.mountAction,
        });
        try cx.root.?.appendChild(cx.allocator, mounted.root);
        try std.testing.expect(byId(mounted.scroll_content, case.section) != null);
        for ([_][]const u8{ "permission_mode", "redact_ip", "error_hint" }) |key| {
            if (!std.mem.eql(u8, case.query, key)) continue;
            var buffer: [80]u8 = undefined;
            const id = try std.fmt.bufPrint(&buffer, "settings.field.{s}", .{key});
            try std.testing.expect(byId(mounted.scroll_content, id) != null);
        }
        try std.testing.expect(byId(mounted.root, "settings.footer") != null);
        try std.testing.expect(byId(mounted.root, "settings.save") == mounted.save_button);
        try std.testing.expect(byId(mounted.root, "settings.reset") == mounted.reset_button);
        try std.testing.expectEqualStrings("", mounted.status_label.getText().?.content);
        try std.testing.expectEqual(case.providers, context.mounted);
        try std.testing.expectEqual(@as(usize, 0), context.action_count);
        try std.testing.expect(byId(mounted.root, "test.providers.add") == null);
    }
}

const AppearanceFixture = struct {
    cx: *ui.Cx,
    scope: *ui.Scope,
    controller: @import("config/settings_controller.zig").Controller,
    registry: @import("config/theme_registry.zig").Registry,
    runtime: @import("config/runtime_config.zig").RuntimeConfig,
    tmp: std.testing.TmpDir,
    context: @import("config/appearance_ui_context.zig").Context,
    busy: bool = false,
    font_problem: ?[]const u8 = null,
    font_cell_width: f32 = 0,
    last_command: ?@import("config/appearance_ui_context.zig").Command = null,
    rebuilds: usize = 0,
    fn init(self: *AppearanceFixture) !void {
        const a = std.testing.allocator;
        self.* = .{ .cx = try ui.Cx.init(a, std.testing.io), .scope = undefined, .controller = try @import("config/settings_controller.zig").Controller.init(a, .{}), .registry = try @import("config/theme_registry.zig").Registry.init(a), .runtime = undefined, .tmp = std.testing.tmpDir(.{}), .context = undefined };
        self.scope = try ui.Scope.init(a, null, self.cx.owner);
        self.runtime = try @import("config/runtime_config.zig").RuntimeConfig.loadOrDefault(std.testing.io, self.tmp.dir, a, "config.toml");
        self.context = .{ .registry = &self.registry, .runtime = &self.runtime, .context = self, .request = command, .busy = isBusy, .font_status = fontStatus };
        self.cx.setViewport(636, 628);
        self.cx.root = try ui.box(self.cx, .{ .width = .{ .px = 636 }, .height = .{ .px = 628 } }, .{});
    }
    fn deinit(self: *AppearanceFixture) void {
        self.scope.dispose();
        self.cx.deinit();
        self.controller.deinit();
        self.registry.deinit();
        self.runtime.deinit();
        self.tmp.cleanup();
    }
    fn command(raw: *anyopaque, value: @import("config/appearance_ui_context.zig").Command) void {
        const self: *AppearanceFixture = @ptrCast(@alignCast(raw));
        self.last_command = value;
    }
    fn isBusy(raw: *anyopaque) bool {
        const self: *AppearanceFixture = @ptrCast(@alignCast(raw));
        return self.busy;
    }
    fn fontStatus(raw: *anyopaque) @import("config/appearance_ui_context.zig").FontStatus {
        const self: *AppearanceFixture = @ptrCast(@alignCast(raw));
        return .{ .problem = self.font_problem, .cell_width = self.font_cell_width };
    }
    fn rebuild(raw: *anyopaque) void {
        const self: *AppearanceFixture = @ptrCast(@alignCast(raw));
        self.rebuilds += 1;
    }
    fn mount(self: *AppearanceFixture) !view.Mounted {
        const mounted = try view.mountPage(self.cx, self.scope, &self.controller, .{ .context = self, .changed = rebuild, .request_edit = request, .action = action, .appearance = &self.context });
        try self.cx.root.?.appendChild(self.cx.allocator, mounted.root);
        self.cx.layout();
        return mounted;
    }
};
fn clickButton(node: *ui.Node) void {
    node.behavior.events.on_click.?.invoke();
}

test "appearance font weight reconciles selected and custom family edits" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    try f.controller.editKey("ui", "font_family", .{ .text = "Menlo" });
    try f.controller.editKey("ui", "font_weight", .{ .text = "bold" });
    try std.testing.expectEqualStrings("bold", f.controller.model.value.ui.font_weight);

    // Switching to a single-face font also clears the previous raw weight edit.
    try f.controller.editKey("ui", "font_family", .{ .text = "Monaco" });
    try std.testing.expectEqualStrings("regular", f.controller.model.value.ui.font_weight);
    try std.testing.expect(f.controller.raw_fields[@import("config/settings_schema.zig").find("ui", "font_weight").?].input == null);
    f.controller.model.selectPage(1);
    const monaco = try f.mount();
    try std.testing.expect(textNode(byId(monaco.root, "settings.field.font_weight").?, "Regular") != null);

    // Custom typed family changes use the same reconciliation as the selector.
    try f.controller.editRaw("ui", "font_family", "Menlo");
    try f.controller.editKey("ui", "font_weight", .{ .text = "bold" });
    try f.controller.editRaw("ui", "font_family", "ZeroWorkMissingFontWeightTest");
    try std.testing.expectEqualStrings("bold", f.controller.model.value.ui.font_weight);
    try f.controller.editRaw("ui", "font_family", "Monaco");
    try std.testing.expectEqualStrings("regular", f.controller.model.value.ui.font_weight);
}

test "appearance variable font weight input slider and preview stay synchronized" {
    if (!@import("config/appearance_font.zig").isInstalled("Skia")) return error.SkipZigTest;
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    try f.controller.editKey("ui", "font_family", .{ .text = "Skia" });
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const input = inputFor(mounted, "settings.field.font_weight");
    try std.testing.expectEqualStrings("400", input.getText());
    const slider = byId(mounted.root, "settings.slider.font_weight").?;
    f.cx.setFocus(slider);
    f.cx.handleKeyDown(.right, .{});
    try std.testing.expectEqualStrings("401", input.getText());
    try std.testing.expectEqualStrings("401", f.controller.model.value.ui.font_weight);
    try std.testing.expectEqual(@as(u16, 401), byId(mounted.root, "settings.font.preview.command").?.getText().?.font_weight);
    f.cx.setFocus(input.input_container_node);
    inputEvent(input, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
    inputEvent(input, .{ .text_input = .{ .text = "901" } });
    try std.testing.expectEqualStrings("401", f.controller.model.value.ui.font_weight);
    try std.testing.expectEqualStrings("901", input.getText());
    try std.testing.expect(textNode(mounted.root, "请输入 100–900 的整数。") != null);
    try std.testing.expect(!mounted.save_button.behavior.interaction.a11y.?.disabled);
    inputEvent(input, .{ .key_down = .{ .key = .escape } });
    try std.testing.expectEqualStrings("401", input.getText());
    try std.testing.expect(!mounted.save_button.behavior.interaction.a11y.?.disabled);
}
fn inputEvent(state: *ui.widgets.input.TextInputState, event: ui.events.Event) void {
    const node = state.input_container_node.?;
    if (node.behavior.events.on_event_capture) |capture| if (capture(event, node.behavior.events.capture_context) == .stop) return;
    if (node.behavior.events.on_event) |handler| _ = handler(event, node.behavior.events.event_context);
}
fn inputFor(mounted: view.Mounted, id: []const u8) *ui.widgets.input.TextInputState {
    const node = byId(mounted.root, id).?;
    for (mounted.binding.ime_clients.items) |state| if (state.input_container_node == node) return state;
    unreachable;
}

test "appearance font chooser retains its family while another input replaces the draft" {
    for ([_][]const u8{ "Fira Code", "ZeroWork Draft Custom Mono" }) |family| {
        var f: AppearanceFixture = undefined;
        try f.init();
        defer f.deinit();
        f.controller.folded_sections = 0;
        try f.controller.editKey("ui", "font_family", .{ .text = family });
        f.controller.model.selectPage(1);
        const mounted = try f.mount();
        const trigger = byId(mounted.root, "settings.field.font_family").?;
        const select: *ui.widgets.select.SelectState = @ptrCast(@alignCast(trigger.behavior.events.event_context.?));
        const label = family;

        // Real input edits replace the complete owned draft without remounting
        // this Select. Its initial selection and custom row must outlive that draft.
        const size = inputFor(mounted, "settings.field.font_size");
        inputEvent(size, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
        inputEvent(size, .{ .text_input = .{ .text = "19" } });
        try std.testing.expectEqual(@as(u16, 19), f.controller.model.value.ui.font_size);
        try std.testing.expectEqualStrings(family, select.value.?.peek().?);

        _ = trigger.behavior.events.on_event.?(.{ .click = .{ .x = 0, .y = 0 } }, trigger.behavior.events.event_context);
        const search = select.input_state.?;
        inputEvent(search, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
        inputEvent(search, .{ .text_input = .{ .text = "unselected search" } });
        try std.testing.expect(mounted.consumeEscape());
        try std.testing.expectEqualStrings(label, search.getText());
        try std.testing.expectEqualStrings(family, f.controller.model.value.ui.font_family);

        // Commit a different row, then the retained original row. This exercises
        // both its label and its value after multiple snapshot replacements.
        for ([_][]const u8{ "Menlo", family }) |next| {
            var chosen = false;
            for (select.options, 0..) |option, index| {
                if (!std.mem.eql(u8, option.value, next)) continue;
                if (std.mem.eql(u8, next, family)) try std.testing.expectEqualStrings(label, option.label);
                // Use the real keyboard path; font rows now live in a scroll viewport.
                _ = select.focus_target.behavior.events.on_key_down.?(.home, .{}, select.focus_target.behavior.events.key_context);
                for (0..index) |_| _ = select.focus_target.behavior.events.on_key_down.?(.down, .{}, select.focus_target.behavior.events.key_context);
                _ = select.focus_target.behavior.events.on_key_down.?(.@"return", .{}, select.focus_target.behavior.events.key_context);
                chosen = true;
                break;
            }
            try std.testing.expect(chosen);
            try std.testing.expectEqualStrings(next, f.controller.model.value.ui.font_family);
        }
        try std.testing.expectEqualStrings(label, search.getText());
    }
}

test "appearance font chooser lists available families and retains only the saved missing family" {
    const fonts = @import("config/appearance_font.zig");
    var installed = try fonts.installedMonospaceFamilies(std.testing.allocator);
    defer installed.deinit();
    const missing = "ZeroWorkMissingCatalogFont";
    for ([_][]const u8{ "Menlo", missing }) |selected| {
        var f: AppearanceFixture = undefined;
        try f.init();
        defer f.deinit();
        f.controller.folded_sections = 0;
        try f.controller.editKey("ui", "font_family", .{ .text = selected });
        f.controller.model.selectPage(1);
        const mounted = try f.mount();
        const trigger = byId(mounted.root, "settings.field.font_family").?;
        const select: *ui.widgets.select.SelectState = @ptrCast(@alignCast(trigger.behavior.events.event_context.?));
        try std.testing.expect(select.virtual != null);
        try std.testing.expectEqual(select.options.len, select.virtual.?.item_count);
        var found_selected = false;
        for (select.options, 0..) |option, i| {
            if (std.mem.eql(u8, option.value, "custom")) continue;
            try std.testing.expect(option.icon != null);
            try std.testing.expectEqualStrings(option.value, option.label);
            try std.testing.expect(fonts.isBundled(option.value) or fonts.isInstalled(option.value) or std.mem.eql(u8, option.value, selected));
            found_selected = found_selected or std.mem.eql(u8, option.value, selected);
            for (select.options[0..i]) |previous| try std.testing.expect(!std.mem.eql(u8, previous.value, option.value));
        }
        try std.testing.expect(found_selected);
        for (installed.names) |name| {
            var found = false;
            for (select.options) |option| found = found or std.mem.eql(u8, option.value, name);
            try std.testing.expect(found);
        }
    }
}

test "appearance font chooser keeps the overlay surface through theme and material publication" {
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    const was_visible = theme.materialVisible();
    const parameters = theme.materialParameters();
    defer {
        theme.select(previous);
        _ = theme.setMaterialVisible(was_visible);
        _ = theme.setMaterialParameters(parameters.transparency, parameters.blur);
    }
    theme.select(.dark);
    _ = theme.setMaterialVisible(false);
    _ = theme.setMaterialParameters(0, 0);
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    const publication = try f.cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
    publication.publish(f.cx, theme.widgetTheme(.dark));
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const trigger = byId(mounted.root, "settings.field.font_family").?;
    const select: *ui.widgets.select.SelectState = @ptrCast(@alignCast(trigger.behavior.events.event_context.?));
    const retained_panel = select.panel.id;
    _ = f.cx.render();
    try std.testing.expectEqual(theme.current().overlay, select.panel.getBackground());

    theme.select(.light);
    publication.publish(f.cx, theme.widgetTheme(.light));
    _ = f.cx.render();
    try std.testing.expectEqual(retained_panel, select.panel.id);
    try std.testing.expectEqual(theme.current().overlay, select.panel.getBackground());
    _ = theme.setMaterialVisible(true);
    _ = theme.setMaterialParameters(75, 0);
    publication.publish(f.cx, theme.widgetTheme(.light));
    _ = f.cx.render();
    try std.testing.expectEqual(retained_panel, select.panel.id);
    try std.testing.expectEqual(theme.current().overlay, select.panel.getBackground());
}

test "settings material remount restores the same input focus cursor and reversed selection after IME commit" {
    const theme = @import("ui/app_theme.zig");
    theme.select(.dark);
    _ = theme.setMaterialVisible(false);
    defer _ = theme.setMaterialVisible(false);
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    const publication = try f.cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
    publication.publish(f.cx, theme.widgetTheme(.dark));
    const old_scope = try f.scope.childScope();
    const hooks: view.Hooks = .{ .context = &f, .changed = AppearanceFixture.rebuild, .request_edit = request, .action = action, .appearance = &f.context };
    f.controller.model.selectPage(1);
    const old = try view.mountPage(f.cx, old_scope, &f.controller, hooks);
    try f.cx.root.?.appendChild(f.cx.allocator, old.root);
    f.cx.layout();
    const input = inputFor(old, "settings.field.font_size");
    const old_id = input.input_container_node.?.id;
    f.cx.setFocus(input.input_container_node);
    inputEvent(input, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
    inputEvent(input, .{ .ime_preedit = .{ .text = "16", .cursor_utf8_offset = 2 } });
    _ = theme.setMaterialVisible(true);
    publication.publish(f.cx, theme.widgetTheme(.dark));
    // The host keeps its pending rebuild until this actual Input commits.
    try std.testing.expect(old.isComposing());
    try std.testing.expect((try old.captureFocus(std.testing.allocator)) == null);
    try std.testing.expect(f.cx.focus_manager.getFocused() == input.input_container_node.?);
    inputEvent(input, .{ .ime_commit = .{ .text = "16" } });
    try std.testing.expect(!old.isComposing());
    try std.testing.expect(input.setAccessibilitySelection(2, 1));
    var focus = (try old.captureFocus(std.testing.allocator)).?;
    defer focus.deinit(std.testing.allocator);

    // Match SettingsHost's real disposal order, rather than keeping the old
    // Input or its scope alive while mounting the replacement.
    old_scope.dispose();
    f.cx.detachChild(f.cx.root.?, old.root);
    f.cx.destroyDetached(old.root);
    try std.testing.expect(f.cx.focus_manager.getFocused() == null);
    const next_scope = try f.scope.childScope();
    const next = try view.mountPage(f.cx, next_scope, &f.controller, hooks);
    try f.cx.root.?.appendChild(f.cx.allocator, next.root);
    try std.testing.expect(next.restoreFocus(focus));
    f.cx.layout();
    const replacement = inputFor(next, "settings.field.font_size");
    try std.testing.expect(replacement.input_container_node.?.id != old_id);
    try std.testing.expect(f.cx.focus_manager.getFocused() == replacement.input_container_node.?);
    try std.testing.expect(replacement.focused);
    try std.testing.expectEqualStrings("16", replacement.getText());
    try std.testing.expectEqual(@as(u16, 16), f.controller.model.value.ui.font_size);
    try std.testing.expectEqual(@as(usize, 1), replacement.cursor_pos);
    try std.testing.expectEqual(@as(?usize, 2), replacement.selection_anchor);
}

test "settings material focus restore leaves other focus and unavailable fields alone" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const size = inputFor(mounted, "settings.field.font_size");
    const height = inputFor(mounted, "settings.field.line_height");
    f.cx.setFocus(size.input_container_node);
    try std.testing.expect(size.setAccessibilitySelection(1, 1));
    var focus = (try mounted.captureFocus(std.testing.allocator)).?;
    defer focus.deinit(std.testing.allocator);
    f.cx.setFocus(height.input_container_node);
    try std.testing.expect(!mounted.restoreFocus(focus));
    try std.testing.expect(f.cx.focus_manager.getFocused() == height.input_container_node.?);
    f.cx.setFocus(null);
    size.disabled = true;
    try std.testing.expect(!mounted.restoreFocus(focus));
    try std.testing.expect(f.cx.focus_manager.getFocused() == null);
    size.disabled = false;
    try std.testing.expect(mounted.restoreFocus(focus));
    try std.testing.expectEqual(@as(usize, 1), size.cursor_pos);
    try std.testing.expect(size.selection_anchor == null);
    f.cx.setFocus(mounted.reset_button);
    try std.testing.expect((try mounted.captureFocus(std.testing.allocator)) == null);

    f.cx.setFocus(null);
    f.controller.model.selectPage(9);
    const plugins = try f.mount();
    try std.testing.expect(!plugins.restoreFocus(focus));
    try std.testing.expect(f.cx.focus_manager.getFocused() == null);
}

test "appearance geometry uses V3 card padding and 32 pixel field controls" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    const mounted = try f.mount();
    _ = f.cx.render(); // Settle the responsive pair after-layout hook before measuring.
    try std.testing.expectApproxEqAbs(@as(f32, 284), byId(mounted.root, "settings.appearance.surface").?.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 139), byId(mounted.root, "settings.appearance.app_icon").?.globalRect().h, 0.1);
    const icon_label = textNode(mounted.root, "图标背景").?.globalRect();
    const icon_help = byId(mounted.root, "settings.appearance.help.icon_background").?.globalRect();
    try std.testing.expect(icon_help.x >= icon_label.x + icon_label.w);
    // 字体与排版位于独立的「终端配置」页。
    f.controller.model.selectPage(1);
    const terminal = try f.mount();
    _ = f.cx.render();
    const font = byId(terminal.root, "settings.appearance.font").?.globalRect();
    const family = byId(terminal.root, "settings.field.font_family").?.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 588), font.w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 332), family.x - font.x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 74), family.y - font.y, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 240), family.w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 32), family.h, 0.1);
    const material = byId(mounted.root, "settings.appearance.materials").?.globalRect();
    try std.testing.expectApproxEqAbs(@as(f32, 64), byId(mounted.root, "settings.materials.header").?.globalRect().h, 0.1);
    for ([_][]const u8{ "fit", "alignment" }) |field| {
        var buffer: [80]u8 = undefined;
        const control = byId(mounted.root, try std.fmt.bufPrint(&buffer, "settings.field.{s}", .{field})).?.globalRect();
        const pair = byId(mounted.root, "settings.background.position_fields").?.globalRect();
        const fit = byId(mounted.root, "settings.field.fit").?.globalRect();
        const alignment = byId(mounted.root, "settings.field.alignment").?.globalRect();
        try std.testing.expect(alignment.y > fit.y);
        try std.testing.expectApproxEqAbs(pair.w - 126, control.w, 0.1);
        try std.testing.expect(control.x >= material.x and control.x + control.w <= material.x + material.w);
        try std.testing.expectApproxEqAbs(@as(f32, 32), control.h, 0.1);
    }
    for ([_][]const u8{ "transparency", "blur_px" }) |field| {
        var buffer: [80]u8 = undefined;
        const number = byId(mounted.root, try std.fmt.bufPrint(&buffer, "settings.field.{s}", .{field})).?.globalRect();
        try std.testing.expectApproxEqAbs(@as(f32, 90), number.w, 0.1);
        try std.testing.expectApproxEqAbs(@as(f32, 32), number.h, 0.1);
    }
    // Turning a background off does not hide its editable draft.
    try std.testing.expect(!f.controller.model.value.ui.materials.background.enabled);
    try std.testing.expect(byId(mounted.root, "settings.background.choose") != null);
}

test "appearance directory controls follow detected source without a source selector" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    const file = try f.mount();
    try std.testing.expect(byId(file.root, "settings.field.source") == null);
    try std.testing.expect(byId(file.root, "settings.field.order") == null);
    try std.testing.expect(byId(file.root, "settings.field.interval_minutes") == null);
    try f.controller.editKey("ui.materials.background", "source", .{ .text = "directory" });
    const directory = try f.mount();
    try std.testing.expectEqual(@as(u16, 5), f.controller.model.value.ui.materials.background.interval_minutes);
    try std.testing.expect(byId(directory.root, "settings.field.order") != null);
    try std.testing.expect(byId(directory.root, "settings.field.interval_minutes") != null);
    _ = f.cx.render();
    const order = byId(directory.root, "settings.field.order").?;
    const interval = byId(directory.root, "settings.field.interval_minutes").?;
    const fit = byId(directory.root, "settings.field.fit").?;
    const alignment = byId(directory.root, "settings.field.alignment").?;
    try std.testing.expect(interval.globalRect().y > order.globalRect().y);
    try std.testing.expect(alignment.globalRect().y > fit.globalRect().y);
    // Wider panels show the paired fields side by side; narrow panels stack them.
    f.cx.setViewport(708, 628);
    f.cx.root.?.setStyleInline(f.cx.allocator, .{ .width = .{ .px = 708 } });
    f.cx.layout();
    _ = f.cx.render();
    try std.testing.expectApproxEqAbs(order.globalRect().y, interval.globalRect().y, 0.1);
    try std.testing.expectApproxEqAbs(fit.globalRect().y, alignment.globalRect().y, 0.1);
    try std.testing.expect(order.globalRect().x + order.globalRect().w <= interval.globalRect().x);
    const pair = byId(directory.root, "settings.background.rotation_fields").?.globalRect();
    try std.testing.expectApproxEqAbs((pair.w - 16) / 2 - 126, order.globalRect().w, 0.1);
    f.cx.setViewport(500, 628);
    f.cx.root.?.setStyleInline(f.cx.allocator, .{ .width = .{ .px = 500 } });
    f.cx.layout();
    _ = f.cx.render();
    try std.testing.expect(interval.globalRect().y > order.globalRect().y);
    try std.testing.expect(alignment.globalRect().y > fit.globalRect().y);
}

test "appearance V3 inline preview and theme import expose real capability" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    try f.controller.editKey("ui.materials.background", "path", .{ .text = "/fixture.png" });
    const mounted = try f.mount();
    const preview = byId(mounted.root, "settings.background.preview").?;
    try std.testing.expectApproxEqAbs(@as(f32, 102), preview.globalRect().h, 0.1);
    try std.testing.expect(byId(mounted.root, "settings.materials.preview.full") != null);
    const remove = byId(mounted.root, "settings.theme.remove.current").?;
    _ = f.cx.render();
    try std.testing.expect(remove.behavior.interaction.a11y.?.disabled);
    try std.testing.expectEqual(@as(f32, 1), remove.getOpacity());
    try std.testing.expect(byId(mounted.root, "settings.theme.import") != null);
    f.controller.model.selectPage(1);
    const terminal = try f.mount();
    try std.testing.expect(byId(terminal.root, "settings.font.preview.caret") != null);
}

test "appearance removed thumbnail clears while failed replacement retains last good" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.context.mount_image = struct {
        fn mount(_: *anyopaque, cx: *ui.Cx, _: *ui.Scope, width: f32, height: f32) anyerror!*ui.Node {
            const node = try ui.box(cx, .{ .width = .{ .px = width }, .height = .{ .px = height } }, .{});
            node.meta.ownership.meta.test_id = "test.prepared.thumbnail";
            return node;
        }
    }.mount;
    try f.controller.editKey("ui.materials.background", "enabled", .{ .boolean = true });
    var request_good = try f.controller.requestBackground("/good.png");
    defer request_good.deinit();
    var good: @import("config/background_asset.zig").Prepared = .{
        .draft_id = request_good.request.draft_id,
        .asset_revision = request_good.request.asset_revision,
        .path = try std.testing.allocator.dupe(u8, request_good.request.path),
        .image = .{ .width = 1, .height = 1, .pixels = try std.testing.allocator.dupe(u8, &.{ 255, 0, 0, 255 }) },
    };
    try std.testing.expect(try f.controller.completeBackground(&good));
    const ready = try f.mount();
    try std.testing.expect(byId(ready.root, "test.prepared.thumbnail") != null);
    try std.testing.expect(!byId(ready.root, "settings.materials.preview.open").?.behavior.interaction.a11y.?.disabled);

    var request_bad = try f.controller.requestBackground("/bad.png");
    defer request_bad.deinit();
    f.context.selected_image_path = request_bad.request.path;
    try std.testing.expect(f.controller.failBackground(request_bad.request, error.InvalidImage));
    const failed = try f.mount();
    try std.testing.expect(byId(failed.root, "test.prepared.thumbnail") != null);
    try std.testing.expectEqualStrings("bad.png", byId(failed.root, "settings.background.filename").?.getText().?.content);
    try std.testing.expect(!byId(failed.root, "settings.materials.preview.open").?.behavior.interaction.a11y.?.disabled);

    clickButton(byId(failed.root, "settings.background.remove").?);
    // SettingsHost clears the selected worker path on this ordinary draft edit.
    f.context.selected_image_path = "";
    const empty = try f.mount();
    const preview = byId(empty.root, "settings.materials.preview.open").?;
    try std.testing.expect(byId(preview, "test.prepared.thumbnail") == null);
    try std.testing.expect(firstImage(preview) != null);
    try std.testing.expect(!preview.behavior.interaction.a11y.?.disabled);
    try std.testing.expectEqualStrings("尚未选择图片", byId(empty.root, "settings.background.filename").?.getText().?.content);
    try std.testing.expectEqualStrings("", f.controller.model.value.ui.materials.background.path);
    try std.testing.expectEqualStrings("/good.png", f.controller.background.last_good.?.path);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, f.controller.background.last_good.?.image.pixels);
}

test "appearance footer reports failed replacement even with clean configuration fields" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.deinit();
    f.controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{
        .ui = .{ .materials = .{ .background = .{ .enabled = true, .path = "/saved.png" } } },
    });
    const mounted = try f.mount();
    try std.testing.expectEqualStrings("", mounted.status_label.getText().?.content);
    var bad = try f.controller.requestBackground("/broken.png");
    defer bad.deinit();
    try std.testing.expect(f.controller.failBackground(bad.request, error.InvalidImage));
    try std.testing.expect(!f.controller.model.dirty);
    try std.testing.expectEqualStrings("/saved.png", f.controller.model.value.ui.materials.background.path);
    mounted.refreshFooter();
    try std.testing.expectEqualStrings("背景图片准备失败，草稿已保留", mounted.status_label.getText().?.content);
    try std.testing.expect(mounted.save_button.behavior.interaction.a11y.?.disabled);
    const rebuilt = try f.mount();
    try std.testing.expectEqualStrings("背景图片准备失败，草稿已保留", rebuilt.status_label.getText().?.content);

    try f.controller.editKey("ui.materials.background", "enabled", .{ .boolean = false });
    rebuilt.refreshFooter();
    try std.testing.expectEqualStrings("未保存", rebuilt.status_label.getText().?.content);
    try std.testing.expect(!rebuilt.save_button.behavior.interaction.a11y.?.disabled);
    try std.testing.expect(f.controller.background.problem != null);
}

test "appearance legacy library state keeps the inline theme browser and applies its query" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.theme_library.open = true;
    f.context.library_dismissed = true;
    try f.controller.theme_library.setQuery(std.testing.allocator, "zz-no-match");
    try f.controller.editKey("ui", "font_size", .{ .unsigned = 21 });
    const mounted = try f.mount();
    const strip = byId(mounted.root, "settings.theme.strip").?;
    try std.testing.expectApproxEqAbs(@as(f32, 85), strip.globalRect().h, 0.1);
    try std.testing.expect(byId(mounted.root, "settings.theme.grid") == null);
    try std.testing.expect(byId(mounted.root, "settings.theme.library.open") == null);
    try std.testing.expect(byId(mounted.root, "settings.theme.library.close") == null);

    const light = byId(mounted.root, "settings.theme.light").?;
    const empty = byId(mounted.root, "settings.theme.empty").?;
    try std.testing.expectEqual(@as(f32, 0), light.globalRect().w);
    try std.testing.expect(empty.isDisplayedInTree());

    const search = inputFor(mounted, "settings.theme.search");
    try std.testing.expectEqualStrings("zz-no-match", search.getText());
    inputEvent(search, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
    inputEvent(search, .{ .text_input = .{ .text = "VANTA LIGHT" } });
    _ = f.cx.render();
    f.cx.layout();
    try std.testing.expect(!empty.isDisplayedInTree());
    try std.testing.expectApproxEqAbs(@as(f32, 151), light.globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 73), light.globalRect().h, 0.1);
    clickButton(light);
    try std.testing.expectEqualStrings("light", f.controller.model.value.ui.theme);
    try std.testing.expectEqual(@as(u16, 21), f.controller.model.value.ui.font_size);
    try std.testing.expectEqualStrings("VANTA LIGHT", f.controller.theme_library.query);
}

test "appearance numeric input keeps invalid raw and composition while footer tracks host readiness" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const size = inputFor(mounted, "settings.field.font_size");
    inputEvent(size, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
    inputEvent(size, .{ .text_input = .{ .text = "97" } });
    try std.testing.expectEqualStrings("97", size.getText());
    try std.testing.expectEqual(@as(u16, 12), f.controller.model.value.ui.font_size);
    try std.testing.expect(!mounted.save_button.behavior.interaction.a11y.?.disabled);
    try std.testing.expectEqual(@as(usize, 0), f.rebuilds);
    inputEvent(size, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
    try std.testing.expect(mounted.isComposing());
    f.cx.setFocus(size.input_container_node);
    try std.testing.expect(!mounted.consumeEscape());
    const capture = size.input_container_node.?.behavior.events.on_event_capture.?;
    try std.testing.expectEqual(.ignored, capture(.{ .key_down = .{ .key = .escape } }, size.input_container_node.?.behavior.events.capture_context));
    inputEvent(size, .{ .ime_preedit = .{ .text = "", .cursor_utf8_offset = 0 } });
    try std.testing.expect(mounted.consumeEscape());
    try std.testing.expect(!mounted.consumeEscape());
    try std.testing.expectEqualStrings("12", size.getText());
    try f.controller.editKey("ui", "font_size", .{ .unsigned = 15 });
    mounted.refreshFooter();
    try std.testing.expect(!mounted.save_button.behavior.interaction.a11y.?.disabled);
    f.busy = true;
    mounted.refreshFooter();
    try std.testing.expect(mounted.save_button.behavior.interaction.a11y.?.disabled);
    f.busy = false;
    f.font_problem = @import("config/appearance_font.zig").problemMessage(error.UnsupportedWeight);
    mounted.refreshFooter();
    try std.testing.expect(mounted.save_button.behavior.interaction.a11y.?.disabled);
    try std.testing.expect(textNode(mounted.root, "当前字体不支持所选字重，请选择其他字重。") != null);
}

test "settings fixed footer stays outside the scrolling viewport at canonical size" {
    // V3 keeps the heading and footer fixed while only the body scrolls.
    for ([_]f32{ 628, 556 }) |height| {
        const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
        defer cx.deinit();
        cx.setViewport(636, height);
        const root = try ui.box(cx, .{ .width = .{ .px = 636 }, .height = .{ .px = height }, .direction = .column }, .{});
        cx.root = root;
        const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
        defer scope.dispose();
        var controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{});
        defer controller.deinit();
        controller.model.selectPage(5);
        var context: u8 = 0;
        const page = try view.mountPage(cx, scope, &controller, .{ .context = &context, .changed = changed, .request_edit = request, .action = action, .mount_providers = tallProviders });
        try root.appendChild(cx.allocator, page.root);
        cx.layout();
        const viewport = byId(page.root, "settings.viewport").?;
        const footer = byId(page.root, "settings.footer").?;
        const before = footer.globalRect();
        try std.testing.expectApproxEqAbs(@as(f32, 65), viewport.globalRect().y, 0.1);
        try std.testing.expectApproxEqAbs(height - 121, viewport.globalRect().h, 0.1);
        try std.testing.expectApproxEqAbs(height - 56, before.y, 0.1);
        try std.testing.expectApproxEqAbs(@as(f32, 56), before.h, 0.1);
        try std.testing.expectEqual(ui.Padding{ .left = 24, .right = 24, .top = 12, .bottom = 20 }, page.scroll_content.style.padding);
        try std.testing.expectApproxEqAbs(@as(f32, 0), before.y - viewport.globalRect().y - viewport.globalRect().h, 0.1);
        page.scroll_state.viewport_height = viewport.globalRect().h;
        page.scroll_state.content_height = page.scroll_content.globalRect().h;
        try std.testing.expect(page.scroll_state.maxScrollY() > 0);
        ui.widgets.setScrollY(page.scroll_state, page.scroll_content, page.scroll_state.maxScrollY());
        cx.layout();
        try std.testing.expectEqual(before, footer.globalRect());
        try std.testing.expect(page.save_button.behavior.interaction.a11y.?.disabled);
        try std.testing.expect(!page.reset_button.behavior.interaction.a11y.?.disabled);
    }
}

test "enabled settings save label stays visible within its button in every theme" {
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    defer theme.select(previous);
    for (std.enums.values(theme.Name)) |name| {
        theme.select(name);
        const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
        defer cx.deinit();
        cx.setTheme(theme.widgetTheme(name));
        cx.setViewport(636, 628);
        cx.root = try ui.box(cx, .{ .width = .{ .px = 636 }, .height = .{ .px = 628 } }, .{});
        const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
        defer scope.dispose();
        var controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{});
        defer controller.deinit();
        controller.model.selectPage(9);
        try controller.editKey("ui", "font_size", .{ .unsigned = 15 });
        var context: u8 = 0;
        const page = try view.mountPage(cx, scope, &controller, .{ .context = &context, .changed = changed, .request_edit = request, .action = action });
        try cx.root.?.appendChild(cx.allocator, page.root);
        cx.layout();
        try std.testing.expect(!page.save_button.behavior.interaction.a11y.?.disabled);
        const label = textNode(page.save_button, "保存更改").?;
        const label_rect = label.globalRect();
        const button_rect = page.save_button.globalRect();
        try std.testing.expect(label_rect.w > 0 and label_rect.h > 0);
        try std.testing.expect(label_rect.x >= button_rect.x and label_rect.x + label_rect.w <= button_rect.x + button_rect.w);
        try std.testing.expect(label_rect.y >= button_rect.y and label_rect.y + label_rect.h <= button_rect.y + button_rect.h);
        const ink = relativeLuminance(label.getText().?.color);
        const background = relativeLuminance(page.save_button.getBackground());
        const contrast = (@max(ink, background) + 0.05) / (@min(ink, background) + 0.05);
        try std.testing.expect(contrast >= 4.5);
    }
}

fn firstImage(node: *ui.Node) ?*ui.Node {
    if (node.getIcon() != null or node.getImage() != null) return node;
    for (node.children.items) |child| if (firstImage(child)) |found| return found;
    return null;
}

fn relativeLuminance(color: ui.Color) f32 {
    var total: f32 = 0;
    for ([_]u8{ color.r, color.g, color.b }, [_]f32{ 0.2126, 0.7152, 0.0722 }) |value, weight| {
        const channel = @as(f32, @floatFromInt(value)) / 255;
        total += weight * (if (channel <= 0.04045) channel / 12.92 else std.math.pow(f32, (channel + 0.055) / 1.055, 2.4));
    }
    return total;
}

test "global material settings keep flat sections and shared chooser roles while raw draft survives rebuild" {
    const theme = @import("ui/app_theme.zig");
    const previous = theme.currentName();
    const was_visible = theme.materialVisible();
    defer {
        theme.select(previous);
        _ = theme.setMaterialVisible(was_visible);
    }
    for (std.enums.values(theme.Name)) |name| {
        theme.select(name);
        _ = theme.setMaterialVisible(true);
        var f: AppearanceFixture = undefined;
        try f.init();
        defer f.deinit();
        f.cx.setTheme(theme.widgetTheme(name));
        f.controller.folded_sections = 0;
        try f.controller.setSearch("font");
        try f.controller.editKey("ui", "font_size", .{ .unsigned = 15 });
        const mounted = try f.mount();
        try std.testing.expectEqual(ui.Color.TRANSPARENT, mounted.root.getBackground());
        // The shared window supplies the page background; sections retain a
        // distinct theme-derived card surface.
        try std.testing.expectEqual(theme.settingsCard(), byId(mounted.root, "settings.appearance.font").?.getBackground());
        const family = byId(mounted.root, "settings.field.font_family").?;
        try std.testing.expectEqual(theme.current().well, family.getBackground());
        _ = f.cx.render();
        const family_rect = family.globalRect();
        f.cx.handleMouseDown(family_rect.x + 8, family_rect.y + 8, .{});
        f.cx.handleMouseUp(family_rect.x + 8, family_rect.y + 8);
        const select: *ui.widgets.select.SelectState = @ptrCast(@alignCast(family.behavior.events.event_context.?));
        try std.testing.expectEqual(theme.current().overlay, select.panel.getBackground());
        try std.testing.expect(mounted.consumeEscape());
        const button_glass = mounted.save_button.style.glass_params().?;
        try std.testing.expectEqual(theme.current().action_accent, button_glass.glass_tint);
        // Buttons sample the surface they sit on, never the window backdrop.
        try std.testing.expect(button_glass.capture_current_target);
        try std.testing.expect(!mounted.save_button.behavior.interaction.a11y.?.disabled);
        const size = inputFor(mounted, "settings.field.font_size");
        inputEvent(size, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
        inputEvent(size, .{ .text_input = .{ .text = "97" } });
        try std.testing.expectEqualStrings("97", size.getText());
        _ = theme.setMaterialVisible(false);
        f.cx.setTheme(theme.widgetTheme(name));
        const rebuilt = try f.mount();
        try std.testing.expectEqualStrings("97", inputFor(rebuilt, "settings.field.font_size").getText());
        try std.testing.expectEqual(@as(u16, 15), f.controller.model.value.ui.font_size);
        try std.testing.expectEqual(ui.Color.TRANSPARENT, rebuilt.root.getBackground());
        try std.testing.expect(!rebuilt.save_button.behavior.interaction.a11y.?.disabled);
    }
}

fn expectSettingsSearchGlass(node: *ui.Node) !void {
    const theme = @import("ui/app_theme.zig");
    const contrast = @import("ui/theme_states.zig").contrast;
    const glass = node.style.glass_params().?;
    try std.testing.expect(!glass.capture_current_target);
    try std.testing.expect(node.style.effectiveRadius() >= 15);
    try std.testing.expectEqual(glass.glass_tint, node.getBackground());
    for ([_]ui.Color{ ui.Color.BLACK, ui.Color.WHITE }) |backdrop| {
        const fill = theme.patchPaint(node.getBackground(), backdrop);
        try std.testing.expect(contrast(theme.current().fg_1, fill) >= 4.5);
        try std.testing.expect(contrast(theme.current().fg_2, fill) >= 4.5);
    }
}

test "settings search repaints its retained translucent input after material readiness without losing composition" {
    const theme = @import("ui/app_theme.zig");
    const previous_parameters = theme.materialParameters();
    defer _ = theme.setMaterialParameters(previous_parameters.transparency, previous_parameters.blur);
    _ = theme.setMaterialParameters(0, 0);
    const previous = theme.currentName();
    const was_visible = theme.materialVisible();
    defer {
        theme.select(previous);
        _ = theme.setMaterialVisible(was_visible);
    }
    for (std.enums.values(theme.Name)) |name| {
        _ = theme.setMaterialVisible(false);
        _ = theme.setMaterialParameters(0, 0);
        theme.select(name);
        const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
        defer cx.deinit();
        const publication = try cx.bindState(@import("ui/shell_styles.zig").ThemePublication, .{});
        publication.publish(cx, theme.widgetTheme(name));
        const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
        defer scope.dispose();
        cx.setViewport(636, 628);
        cx.root = try ui.box(cx, .{ .width = .fill(), .height = .fill() }, .{});
        const query = try scope.createText("背景", .{});
        const input = try ui.widgets.Input(.{ .value = query, .placeholder = "搜索设置…", .leading_icon_asset = ui.icons.search, .width = @as(f32, 240) }).mountResult(scope, cx);
        input.node.style.height = .{ .px = 30 };
        try cx.root.?.appendChild(cx.allocator, input.node);
        cx.layout();
        const rect = input.node.globalRect();
        const id = input.input_container.id;
        view.styles.bindSearch(input);
        try expectSettingsSearchGlass(input.input_container);
        cx.setFocus(input.input_container);
        inputEvent(input.state, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
        const cursor = input.state.cursor_pos;
        const selection = input.state.selection_anchor;
        try std.testing.expect(input.state.imeIsComposing());
        _ = theme.setMaterialVisible(true);
        _ = theme.setMaterialParameters(75, 0);
        publication.publish(cx, theme.widgetTheme(name));
        view.styles.paintSearch(cx, &input);
        cx.layout();
        try expectSettingsSearchGlass(input.input_container);
        try std.testing.expectEqual(id, input.input_container.id);
        try std.testing.expectEqual(rect, input.node.globalRect());
        try std.testing.expectEqualStrings("背景", query.peek());
        try std.testing.expectEqual(cursor, input.state.cursor_pos);
        try std.testing.expectEqual(selection, input.state.selection_anchor);
        try std.testing.expect(input.state.imeIsComposing());
        try std.testing.expect(cx.focused_node == input.input_container);
        _ = theme.setMaterialVisible(false);
        _ = theme.setMaterialParameters(0, 0);
        publication.publish(cx, theme.widgetTheme(name));
        view.styles.paintSearch(cx, &input);
        try expectSettingsSearchGlass(input.input_container);
        try std.testing.expect(input.state.imeIsComposing());
    }
}

test "all settings pages keep a positive modal viewport through tiny resize" {
    for (0..view.modal_heights.len) |page| {
        try std.testing.expect(view.constrainedModalHeight(page, 16) >= 1);
        try std.testing.expect(view.constrainedModalHeight(page, 480) <= 448);
    }
}

test "plugin design previews never become production settings" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(9);
    // Even a retained prototype selection must return the real plugin list.
    for (std.enums.values(@import("config/plugin_page.zig").PreviewKind)) |kind| {
        f.controller.plugin_page.select(.{ .planned = .ftp_ftps });
        try f.controller.plugin_page.showPreview(kind);
        const page = try f.mount();
        try std.testing.expect(byId(page.root, "settings.plugins") != null);
        try std.testing.expect(byId(page.root, "settings.plugin.detail") == null);
        try std.testing.expect(byId(page.root, "capabilities") == null);
        try std.testing.expect(byId(page.root, "permissions") == null);
        try std.testing.expect(byId(page.root, "ftp_ftps") == null);
        try std.testing.expect(byId(page.root, "后续扩展") == null);
        try std.testing.expect(!f.controller.model.dirty);
    }
}

const SettingsProbe = struct {
    requested_key: ?view.Key = null,
    request_count: usize = 0,
    action_value: ?view.Action = null,
    action_count: usize = 0,
    allow_clear: bool = false,
    fn read(_: *anyopaque, key: view.Key) ?@import("config/settings_values.zig").Value {
        if (std.mem.eql(u8, key.section, "data") and std.mem.eql(u8, key.key, "credential_storage")) return .{ .text = "macOS 钥匙串" };
        return null;
    }
    fn requestEdit(raw: *anyopaque, key: view.Key, _: *ui.Node) void {
        const self: *SettingsProbe = @ptrCast(@alignCast(raw));
        self.requested_key = key;
        self.request_count += 1;
    }
    fn runAction(raw: *anyopaque, value: view.Action) void {
        const self: *SettingsProbe = @ptrCast(@alignCast(raw));
        self.action_value = value;
        self.action_count += 1;
    }
    fn actionState(raw: *anyopaque, value: view.Action) view.ActionState {
        const self: *SettingsProbe = @ptrCast(@alignCast(raw));
        return if ((value == .clear_logs or value == .clear_all) and !self.allow_clear) .{ .enabled = false, .reason = "请先结束活动会话" } else .{};
    }
    fn mount(self: *SettingsProbe, fixture: *AppearanceFixture, page: usize) !view.Mounted {
        fixture.controller.model.selectPage(page);
        const result = try view.mountPage(fixture.cx, fixture.scope, &fixture.controller, .{ .context = self, .changed = changed, .request_edit = requestEdit, .read = read, .action = runAction, .action_state = actionState, .mount_providers = providers });
        try fixture.cx.root.?.appendChild(fixture.cx.allocator, result.root);
        fixture.cx.layout();
        return result;
    }
};

fn replaceInput(state: *ui.widgets.input.TextInputState, text: []const u8) void {
    inputEvent(state, .{ .key_down = .{ .key = .a, .modifiers = .{ .super = true } } });
    inputEvent(state, .{ .text_input = .{ .text = text } });
}

test "native settings SSH uses precise accordion and inline control geometry" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    f.controller.folded_sections = @as(u64, 1) << 9;
    const mounted = try f.mount();
    const connection = byId(mounted.root, "settings.ssh.connection").?;
    const reconnect = byId(mounted.root, "settings.ssh.reconnect").?;
    const keepalive = byId(mounted.root, "settings.field.keepalive_sec").?;
    try std.testing.expectApproxEqAbs(@as(f32, 588), connection.globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 320), connection.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 64), reconnect.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 220), keepalive.globalRect().w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 32), keepalive.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 352), keepalive.globalRect().x - connection.globalRect().x, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 74), keepalive.globalRect().y - connection.globalRect().y, 0.1);
    try std.testing.expect(!byId(mounted.root, "settings.ssh.reconnect.header").?.behavior.interaction.a11y.?.expanded.?);
    try std.testing.expectEqualStrings("30", inputFor(mounted, "settings.field.keepalive_sec").getText());
    try std.testing.expect(!f.controller.model.dirty);
}

test "native settings invalid inline raw and IME survive without remount and Escape restores typed value" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    const mounted = try f.mount();
    const input = inputFor(mounted, "settings.field.keepalive_sec");
    replaceInput(input, "0");
    try std.testing.expectEqualStrings("0", input.getText());
    try std.testing.expectEqual(@as(u16, 30), f.controller.model.value.ssh.keepalive_sec);
    try std.testing.expectEqual(@import("config/settings_controller.zig").State.dirty_invalid, f.controller.state());
    try std.testing.expect(!mounted.save_button.behavior.interaction.a11y.?.disabled);
    try std.testing.expect(textNode(mounted.root, "请输入 1–65535 的整数") != null);
    try std.testing.expectEqual(@as(usize, 0), f.rebuilds);
    f.cx.setFocus(input.input_container_node);
    inputEvent(input, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
    try std.testing.expect(mounted.isComposing());
    try std.testing.expect(!mounted.consumeEscape());
    inputEvent(input, .{ .ime_preedit = .{ .text = "", .cursor_utf8_offset = 0 } });
    try std.testing.expect(mounted.consumeEscape());
    try std.testing.expectEqualStrings("30", input.getText());
    try std.testing.expect(!f.controller.model.dirty);
    replaceInput(input, "47");
    try std.testing.expectEqual(@as(u16, 47), f.controller.model.value.ssh.keepalive_sec);
    try std.testing.expect(textNode(mounted.root, "连接保活、超时与终端类型") != null);
}

test "native settings reconnect off and zero disable dependencies while retaining raw and typed values" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    f.controller.folded_sections = 0;
    const mounted = try f.mount();
    const max = inputFor(mounted, "settings.field.reconnect_max");
    const backoff = inputFor(mounted, "settings.field.reconnect_backoff");
    replaceInput(backoff, "[1,2]");
    try std.testing.expect(!f.controller.canSave());
    replaceInput(max, "0");
    try std.testing.expect(!max.disabled);
    try std.testing.expect(backoff.disabled);
    try std.testing.expect(byId(mounted.root, "settings.field.buffer_input").?.behavior.interaction.a11y.?.disabled);
    try std.testing.expect(f.controller.canSave());
    try std.testing.expectEqualStrings("[1,2]", backoff.getText());
    try std.testing.expectEqual([5]u8{ 1, 2, 4, 8, 16 }, f.controller.model.value.ssh.reconnect_backoff);
    try std.testing.expect(textNode(mounted.root, "自动重连与输入缓存") != null);
    f.cx.setFocus(byId(mounted.root, "settings.field.auto_reconnect").?);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(!f.controller.model.value.ssh.auto_reconnect);
    try std.testing.expect(max.disabled);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(!max.disabled);
    try std.testing.expect(backoff.disabled);
    replaceInput(max, "5");
    try std.testing.expect(!backoff.disabled);
    try std.testing.expect(!f.controller.canSave());
    replaceInput(backoff, "[0,3,5,8,13]");
    try std.testing.expect(f.controller.canSave());
    try std.testing.expectEqual(@as(u8, 13), f.controller.model.value.ssh.reconnect_backoff[4]);
}

test "native settings save operation locks controls already mounted" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    f.controller.folded_sections = 0;
    const mounted = try f.mount();
    const input = inputFor(mounted, "settings.field.keepalive_sec");
    replaceInput(input, "31");
    var save = try f.controller.beginSave(&f.runtime, false);
    defer save.deinit();
    defer _ = f.controller.failSave(&save, error.Cancelled);
    mounted.refreshFooter();
    try std.testing.expect(input.disabled);
    try std.testing.expect(byId(mounted.root, "settings.field.compression").?.behavior.interaction.a11y.?.disabled);
    const before = f.controller.folded_sections;
    const header = byId(mounted.root, "settings.ssh.reconnect.header").?;
    _ = header.behavior.events.on_event.?(.{ .key_down = .{ .key = .space } }, header.behavior.events.event_context);
    try std.testing.expectEqual(before, f.controller.folded_sections);
    try std.testing.expect(byId(mounted.root, "settings.ssh.reconnect.header").?.behavior.interaction.a11y.?.expanded.?);
}

test "native settings shortcut chips show every action and request a single editable action" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    var probe: SettingsProbe = .{};
    const mounted = try probe.mount(&f, 2);
    const keys = @import("config/keybindings.zig");
    const actions = std.enums.values(keys.Action);
    for (actions) |action_id| {
        var buffer: [96]u8 = undefined;
        const id = try std.fmt.bufPrint(&buffer, "settings.key.{s}", .{@tagName(action_id)});
        const node = byId(mounted.root, id).?;
        const before = probe.request_count;
        clickButton(node);
        if (action_id == .recent_tab or action_id == .accept_completion) {
            try std.testing.expectEqual(before, probe.request_count);
        } else {
            try std.testing.expectEqual(before + 1, probe.request_count);
            try std.testing.expectEqualStrings(@tagName(action_id), probe.requested_key.?.key);
            try std.testing.expectEqualStrings("keys", probe.requested_key.?.section);
        }
    }
    try std.testing.expectEqual(actions.len - 2, probe.request_count);
    try std.testing.expect(byId(mounted.root, "settings.key.notes_float") != null);
    try std.testing.expect(byId(mounted.root, "settings.key.notes_directory") != null);
    try std.testing.expectApproxEqAbs(@as(f32, 110), byId(mounted.root, "settings.key.tab_9").?.globalRect().w, 0.1);
    try std.testing.expect(!f.controller.model.dirty);
}

test "native settings shortcut hover hint closes when its retained page is hidden" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    try f.cx.setTestFrameStep(100);
    f.controller.folded_sections = 0;
    var probe: SettingsProbe = .{};
    const mounted = try probe.mount(&f, 2);
    const button = byId(mounted.root, "settings.key.new_tab").?;
    const rect = button.globalRect();
    f.cx.handleMouseMove(rect.x + rect.w / 2, rect.y + rect.h / 2);
    for (0..12) |_| {
        f.cx.advanceFrameClock();
        _ = f.cx.render();
    }
    const tip = byId(f.cx.root.?, "settings.key.tooltip.new_tab").?;
    try std.testing.expect(tip.getOpacity() > 0.9);
    mounted.root.setDisplay(.none);
    for (0..12) |_| {
        f.cx.advanceFrameClock();
        _ = f.cx.render();
    }
    try std.testing.expect(tip.getOpacity() < 0.01);
}

test "native settings cross category search retains invalid draft and restores the original page" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.editRaw("ui", "font_size", "97") catch {};
    const folds = f.controller.folded_sections;
    try f.controller.setSearch("重连");
    try std.testing.expectEqual(@as(usize, 0), f.controller.model.page_index);
    const mounted = try f.mount();
    try std.testing.expect(textNode(mounted.root, "4 个结果 · SSH 与网络") == null);
    try std.testing.expect(byId(mounted.root, "settings.ssh.connection") == null);
    try std.testing.expect(byId(mounted.root, "settings.field.reconnect_max") != null);
    try std.testing.expect(byId(mounted.root, "settings.notifications.events") != null);
    try std.testing.expect(byId(mounted.root, "settings.field.reconnect") != null);
    try std.testing.expect(byId(mounted.root, "settings.field.transfer_done") == null);
    try f.controller.setSearch("通知");
    const category = try f.mount();
    try std.testing.expect(byId(category.root, "settings.notifications.attention") != null);
    try std.testing.expect(byId(category.root, "settings.field.quiet_hours") != null);
    try f.controller.setSearch("unmatched-setting-zzz");
    const empty = try f.mount();
    try std.testing.expect(textNode(empty.root, "没有匹配的设置") != null);
    try std.testing.expectEqualStrings("unmatched-setting-zzz", f.controller.search_query);
    try f.controller.setSearch("");
    try std.testing.expectEqual(@as(usize, 0), f.controller.model.page_index);
    try std.testing.expectEqual(folds, f.controller.folded_sections);
    try std.testing.expectEqualStrings("97", f.controller.raw_fields[@import("config/settings_schema.zig").find("ui", "font_size").?].input.?);
}

test "native settings data actions use host availability and leave the draft intact" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    try f.controller.editKey("ui", "font_size", .{ .unsigned = 18 });
    var probe: SettingsProbe = .{};
    const blocked = try probe.mount(&f, 11);
    const clear = byId(blocked.root, "settings.data.clear_logs").?;
    const clear_all = byId(blocked.root, "settings.data.clear_all").?;
    try std.testing.expect(clear_all.behavior.interaction.a11y.?.disabled);
    clickButton(clear_all);
    try std.testing.expect(textNode(blocked.root, "macOS 钥匙串") != null);
    try std.testing.expect(byId(blocked.root, "settings.data.credential_local") != null);
    try std.testing.expect(textNode(blocked.root, "~/.zerowork/") == null);
    try std.testing.expect(clear.behavior.interaction.a11y.?.disabled);
    clickButton(clear);
    try std.testing.expectEqual(@as(usize, 0), probe.action_count);
    probe.allow_clear = true;
    const ready = try probe.mount(&f, 11);
    clickButton(byId(ready.root, "settings.data.clear_logs").?);
    try std.testing.expectEqual(view.Action.clear_logs, probe.action_value.?);
    try std.testing.expectEqual(@as(usize, 1), probe.action_count);
    clickButton(byId(ready.root, "settings.data.clear_all").?);
    try std.testing.expectEqual(view.Action.clear_all, probe.action_value.?);
    try std.testing.expectEqual(@as(usize, 2), probe.action_count);
    try std.testing.expectEqual(@as(u16, 18), f.controller.model.value.ui.font_size);
    try std.testing.expect(f.controller.model.dirty);
}

test "native settings explanations use focusable hints without changing the draft" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    f.controller.folded_sections = 0;
    const mounted = try f.mount();
    const marker = byId(mounted.root, "settings.help.totp_autofill").?;
    try std.testing.expect(marker.behavior.interaction.focusable);
    try std.testing.expect(marker.behavior.interaction.a11y.?.label.?.len != 0);
    try std.testing.expectEqual(@as(usize, 1), nonemptyTexts(byId(mounted.root, "settings.row.totp_autofill").?));
    f.cx.setFocus(marker);
    try std.testing.expect(mounted.consumeEscape());
    try std.testing.expect(!mounted.consumeEscape());
    try std.testing.expect(!f.controller.model.dirty);
}

fn nonemptyTexts(node: *ui.Node) usize {
    if (node.style.display == .none) return 0;
    var count: usize = if (node.getText()) |text| @intFromBool(text.content.len != 0) else 0;
    for (node.children.items) |child| count += nonemptyTexts(child);
    return count;
}
fn sectionSummary(node: *ui.Node) ?*ui.Node {
    if (node.meta.ownership.meta.test_id) |id| if (std.mem.endsWith(u8, id, ".summary")) return node;
    for (node.children.items) |child| if (sectionSummary(child)) |found| return found;
    return null;
}
fn expectCleanSectionHeaders(node: *ui.Node) !void {
    if (node.meta.ownership.meta.test_id) |id| {
        if (std.mem.endsWith(u8, id, ".header")) {
            if (sectionSummary(node)) |value| {
                try std.testing.expect(value.getText() != null);
                const shown = value.getText().?.content.len != 0;
                try std.testing.expectEqual(if (shown) ui.types.Display.flex else ui.types.Display.none, value.style.display);
                try std.testing.expectEqual(@as(usize, if (shown) 2 else 1), nonemptyTexts(node));
                // Title + summary form the flexible middle column, leaving the
                // native chevron at the trailing edge even on narrow panels.
                try std.testing.expect(node.children.items.len == 3 or node.children.items.len == 4);
                const heading = node.children.items[1];
                try std.testing.expectEqual(@as(f32, 1), heading.style.flex);
                if (shown) {
                    const title = heading.children.items[0].globalRect();
                    const detail = value.globalRect();
                    try std.testing.expectApproxEqAbs(title.x, detail.x, 0.1);
                    try std.testing.expect(detail.y >= title.y + title.h + 1.9);
                }
            } else try std.testing.expectEqual(@as(usize, 1), nonemptyTexts(node));
        }
    }
    for (node.children.items) |child| try expectCleanSectionHeaders(child);
}

test "native settings expanded headers show descriptions while fields remain editable" {
    for (0..13) |index| {
        var f: AppearanceFixture = undefined;
        try f.init();
        defer f.deinit();
        f.controller.model.selectPage(index);
        f.controller.folded_sections = 0;
        const mounted = try view.mountPage(f.cx, f.scope, &f.controller, .{ .context = &f, .changed = AppearanceFixture.rebuild, .request_edit = request, .action = action, .appearance = &f.context, .mount_providers = providers });
        try f.cx.root.?.appendChild(f.cx.allocator, mounted.root);
        f.cx.layout();
        try expectCleanSectionHeaders(mounted.root);
        if (index == 0) {
            const summary = byId(mounted.root, "settings.appearance.themes.summary").?;
            const header = byId(mounted.root, "settings.appearance.themes.header").?;
            try std.testing.expectEqualStrings("选择应用与终端配色方案", summary.getText().?.content);
            foldHeader(header);
            try std.testing.expectEqualStrings(f.registry.get(f.controller.model.value.ui.theme).?.theme.name, summary.getText().?.content);
            foldHeader(header);
            try std.testing.expectEqualStrings("选择应用与终端配色方案", summary.getText().?.content);
        }
        if (index == 3) {
            const keepalive = inputFor(mounted, "settings.field.keepalive_sec");
            replaceInput(keepalive, "44");
            try std.testing.expectEqual(@as(u16, 44), f.controller.model.value.ssh.keepalive_sec);
        }
        if (index == 6) {
            const permissions = byId(mounted.root, "settings.ai.permissions.header").?;
            try std.testing.expect(textNode(permissions, "确认后执行") == null);
            try std.testing.expect(textNode(byId(mounted.root, "settings.field.permission_mode").?, "确认后执行") != null);
        }
    }
}

test "native settings appearance icon and workspace folds remain independent after remount" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    const mounted = try f.mount();
    const icon = byId(mounted.root, "settings.appearance.app_icon.header").?;
    try std.testing.expect(icon.behavior.interaction.a11y.?.expanded.?);
    _ = icon.behavior.events.on_event.?(.{ .key_down = .{ .key = .space } }, icon.behavior.events.event_context);
    const remounted = try f.mount();
    try std.testing.expect(!byId(remounted.root, "settings.appearance.app_icon.header").?.behavior.interaction.a11y.?.expanded.?);
    // 终端与工作区折叠在独立的「终端配置」页保持自身状态。
    f.controller.model.selectPage(1);
    const terminal = try f.mount();
    const aids = byId(terminal.root, "settings.appearance.aids.header").?;
    const aids_expanded = aids.behavior.interaction.a11y.?.expanded.?;
    _ = aids.behavior.events.on_event.?(.{ .key_down = .{ .key = .space } }, aids.behavior.events.event_context);
    const terminal_remounted = try f.mount();
    try std.testing.expectEqual(!aids_expanded, byId(terminal_remounted.root, "settings.appearance.aids.header").?.behavior.interaction.a11y.?.expanded.?);
    try std.testing.expect(!f.controller.model.dirty);
}

test "native settings section headers retain readable collapsed summaries across all pages" {
    for (0..13) |index| {
        var f: AppearanceFixture = undefined;
        try f.init();
        defer f.deinit();
        f.controller.model.selectPage(index);
        f.controller.folded_sections = std.math.maxInt(u64);
        const mounted = try view.mountPage(f.cx, f.scope, &f.controller, .{ .context = &f, .changed = AppearanceFixture.rebuild, .request_edit = request, .action = action, .appearance = &f.context, .mount_providers = providers });
        try f.cx.root.?.appendChild(f.cx.allocator, mounted.root);
        f.cx.layout();
        try expectCleanSectionHeaders(mounted.root);
        if (index == 0) {
            const selected = f.registry.get(f.controller.model.value.ui.theme).?.theme.name;
            try std.testing.expectEqualStrings(selected, byId(mounted.root, "settings.appearance.themes.summary").?.getText().?.content);
        }
        if (index == 1) {
            try std.testing.expectEqualStrings("辅助显示、回滚缓冲与侧栏", byId(mounted.root, "settings.appearance.aids.summary").?.getText().?.content);
        }
        if (index == 11) {
            const value = byId(mounted.root, "settings.data.history.summary").?;
            try std.testing.expectEqualStrings("缓冲、快照与保留策略", value.getText().?.content);
        }
    }
}

test "native settings unit suffixes stay outside editable numeric values" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(11);
    f.controller.folded_sections = 0;
    const mounted = try f.mount();
    for ([_][]const u8{ "ring_mb", "checkpoint_sec", "retention_days" }, [_][]const u8{ "MiB", "秒", "天" }) |name, unit| {
        var buffer: [96]u8 = undefined;
        const id = try std.fmt.bufPrint(&buffer, "settings.field.{s}", .{name});
        try std.testing.expect(textNode(byId(mounted.root, id).?, unit) != null);
    }
    const input = inputFor(mounted, "settings.field.ring_mb");
    try std.testing.expectEqualStrings("64", input.getText());
    replaceInput(input, "128");
    try std.testing.expectEqual(@as(u16, 128), f.controller.model.value.log.ring_mb);
    try std.testing.expectEqualStrings("缓冲、快照与保留策略", byId(mounted.root, "settings.data.history.summary").?.getText().?.content);
    try std.testing.expectEqual(ui.types.Display.flex, byId(mounted.root, "settings.data.history.summary").?.style.display);
}

// Presentation rounding must never write the rounded value back without input.
test "settings line height display preserves precise value when submitted unchanged" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    f.controller.model.value.ui.line_height = 1.5714285;
    const expected = f.controller.model.value.ui.line_height;
    const mounted = try f.mount();
    const input = inputFor(mounted, "settings.field.line_height");
    try std.testing.expectEqualStrings("1.57", input.getText());
    f.cx.setFocus(input.input_container_node);
    f.cx.handleKeyDown(.@"return", .{});
    try std.testing.expectEqual(expected, f.controller.model.value.ui.line_height);
}

test "settings section cards explicitly suppress inherited outline on every edge" {
    const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
    defer cx.deinit();
    const root = try ui.box(cx, .{}, .{});
    cx.root = root;
    const scope = try ui.Scope.init(std.testing.allocator, null, cx.owner);
    defer scope.dispose();
    var controller = try @import("config/settings_controller.zig").Controller.init(std.testing.allocator, .{});
    defer controller.deinit();
    controller.model.selectPage(3);
    var context: u8 = 0;
    const content = try view.mountContent(cx, scope, &controller, .{ .context = &context, .changed = changed, .request_edit = request, .action = action, .mount_providers = providers });
    try root.appendChild(cx.allocator, content);
    const card = byId(content, "settings.ssh.connection").?;
    for (card.style.border.resolvedWidths()) |edge| try std.testing.expectEqual(@as(f32, 0), edge);
}

test "appearance material and density segments edit and restore the same draft" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    try std.testing.expectEqual(@as(?usize, 0), @import("config/settings_search.zig").firstPage("surface_style"));
    try std.testing.expectEqual(@as(?usize, 0), @import("config/settings_search.zig").firstPage("紧凑"));

    const mounted = try f.mount();
    const material = byId(mounted.root, "settings.segment.surface_style.modern").?;
    const density = byId(mounted.root, "settings.segment.density.compact").?;
    // The product default surface is now .modern; blend_theme is the alternative.
    try std.testing.expect(byId(mounted.root, "settings.segment.surface_style.modern").?.behavior.interaction.a11y.?.selected);
    try std.testing.expect(byId(mounted.root, "settings.segment.density.comfortable").?.behavior.interaction.a11y.?.selected);
    try std.testing.expect(material.globalRect().w > 35 and density.globalRect().w > 50);
    const thumbnail = byId(mounted.root, "settings.material.sample.modern").?;
    const blend = byId(mounted.root, "settings.material.sample.blend_theme").?;
    const original = byId(mounted.root, "settings.material.sample.use_theme").?;
    try std.testing.expect(!ui.Color.eql(thumbnail.getBackground(), blend.getBackground()));
    try std.testing.expect(!ui.Color.eql(blend.getBackground(), original.getBackground()));
    try std.testing.expect(thumbnail.globalRect().w > 45 and thumbnail.globalRect().h == 52);
    try std.testing.expectEqual(@as(usize, 2), thumbnail.children.items.len);
    f.cx.setFocus(material);
    f.cx.handleKeyDown(.space, .{});
    f.cx.setFocus(density);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expectEqual(.modern, f.controller.model.value.ui.materials.surface_style);
    try std.testing.expectEqual(.compact, f.controller.model.value.ui.density);
    try std.testing.expect(f.controller.canSave());
    try std.testing.expect(density.behavior.interaction.a11y.?.selected);
    try std.testing.expect(f.cx.focused_node == density);
    try std.testing.expectEqual(@as(usize, 0), f.rebuilds);

    try f.controller.setSearch("density");
    const rebuilt = try f.mount();
    const selected = byId(rebuilt.root, "settings.segment.density.compact").?;
    try std.testing.expect(selected.behavior.interaction.a11y.?.selected);
    try std.testing.expect(selected.style.glass_params() == null);
    try std.testing.expectEqual(@import("ui/search_glass.zig").readableCoat(settings_styles.theme.popupSelection(), 225), selected.getBackground());
    try std.testing.expect(byId(rebuilt.root, "settings.toggle.enabled") == null);
}

test "appearance slider buttons respect bounds and sync input, keyboard and preview" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const size = inputFor(mounted, "settings.field.font_size");
    const minus = byId(mounted.root, "settings.slider.decrease.font_size").?;
    const plus = byId(mounted.root, "settings.slider.increase.font_size").?;
    f.cx.setFocus(size.input_container_node);
    replaceInput(size, "9");
    clickButton(minus);
    try std.testing.expect(minus.behavior.interaction.a11y.?.disabled);
    try std.testing.expectEqual(@as(u8, 8), f.controller.model.value.ui.font_size);
    try std.testing.expectEqualStrings("8", size.getText());
    replaceInput(size, "47");
    clickButton(plus);
    try std.testing.expect(plus.behavior.interaction.a11y.?.disabled);
    try std.testing.expectEqual(@as(u8, 48), f.controller.model.value.ui.font_size);
    try std.testing.expectEqualStrings("48", size.getText());
    try std.testing.expectEqual(@as(f32, 48), byId(mounted.root, "settings.font.preview.command").?.getText().?.font_size);
    f.cx.setFocus(byId(mounted.root, "settings.slider.font_size").?);
    f.cx.handleKeyDown(.left, .{});
    try std.testing.expectEqualStrings("47", size.getText());

    clickButton(byId(mounted.root, "settings.slider.decrease.letter_spacing").?);
    try std.testing.expectEqual(@as(f32, -0.25), f.controller.model.value.ui.letter_spacing);
    try std.testing.expectEqualStrings("-0.25", inputFor(mounted, "settings.field.letter_spacing").getText());
    try std.testing.expect(f.controller.canSave());
}

test "advanced terminal settings edit spacing and contrast on the retained draft" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const spacing = byId(mounted.root, "settings.slider.letter_spacing").?;
    f.cx.setFocus(spacing);
    f.cx.handleKeyDown(.right, .{});
    try std.testing.expectEqual(@as(f32, 0.25), f.controller.model.value.ui.letter_spacing);
    const font_size = byId(mounted.root, "settings.slider.font_size").?;
    f.cx.setFocus(font_size);
    f.cx.handleKeyDown(.right, .{});
    try std.testing.expectEqual(@as(u8, 13), f.controller.model.value.ui.font_size);

    for ([_][]const u8{ "minimum_contrast", "force_theme_palette", "use_display_p3", "font_ligatures" }) |key| {
        try f.controller.setSearch(key);
        const searched = try f.mount();
        var test_id: [80]u8 = undefined;
        const control = byId(searched.root, try std.fmt.bufPrint(&test_id, "settings.toggle.{s}", .{key})).?;
        f.cx.setFocus(control);
        f.cx.handleKeyDown(.space, .{});
    }
    const draft = f.controller.model.value.ui;
    try std.testing.expectEqual(@as(f32, 4.5), draft.minimum_contrast);
    try std.testing.expect(draft.force_theme_palette and !draft.use_display_p3 and !draft.font_ligatures);
    try std.testing.expectEqual(@as(f32, 0.25), draft.letter_spacing);
}

test "settings terminal preview matches live glyph options at both scales and polarities" {
    const fixture = @import("ui/terminal_surface_tests.zig");
    const TerminalView = @import("ui/terminal_view.zig").TerminalViewNode;
    for ([_][]const u8{ "merino-light", "merino-dark" }) |theme_id| {
        for ([_]f32{ 1, 2 }) |scale| {
            var f: AppearanceFixture = undefined;
            try f.init();
            defer f.deinit();
            f.cx.window_scale = scale;
            f.cx.window_active = true;
            f.controller.folded_sections = 0;
            f.controller.model.selectPage(1);
            try f.controller.editKey("ui", "theme", .{ .text = theme_id });
            const theme = f.registry.get(theme_id).?.theme;

            var transport: fixture.FakeTransport = undefined;
            try transport.init(3, 40);
            defer transport.deinit();
            try transport.controller.feedOutput(fixture.owner, 1, "zig build test\r\n中文│0OIl1", 1);
            const cx = try ui.Cx.init(std.testing.allocator, std.testing.io);
            defer cx.deinit();
            cx.setWindowMetrics(600, 160, scale);
            cx.window_active = true;
            var live = try TerminalView.mount(cx);
            cx.root = live.root;
            defer live.releaseBuffers(cx);
            try live.setTypographyFamily(@floatFromInt(f.controller.model.value.ui.font_size), f.controller.model.value.ui.line_height, 400, "Monaco", 0);
            try live.setTerminalTheme(.{ .revision = 1, .foreground = theme.fg, .background = theme.bg, .cursor = theme.cursor, .selection = theme.selection.?, .ansi = theme.ansi });
            live.setTimestampGutter(false);
            try live.bindTerminalService(transport.service());
            cx.setFocus(live.root);
            _ = cx.render();
            f.font_cell_width = live.measured_cell_width;
            const mounted = try f.mount();
            const command = byId(mounted.root, "settings.font.preview.command").?;
            const multilingual = byId(mounted.root, "settings.font.preview.multilingual").?;
            const surface = live.terminal_surface.?;
            for ([_]bool{ false, true }) |sync| {
                for ([_]bool{ true, false }) |smooth| {
                    for ([_]bool{ false, true }) |correct| {
                        try f.controller.editKey("ui", "font_sync_terminal", .{ .boolean = sync });
                        try f.controller.editKey("ui", "font_smoothing", .{ .boolean = smooth });
                        try f.controller.editKey("ui", "text_linear_correction", .{ .boolean = correct });
                        mounted.refreshFooter();
                        live.setTextRendering(f.controller.model.value.ui);
                        _ = try live.refreshTerminalService(fixture.owner, true);
                        for ([_]*ui.Node{ command, multilingual }, 0..) |sample, row| {
                            const glyph = surface.rows.items[row].glyphs.items[0].node.getText().?;
                            try std.testing.expect(std.mem.startsWith(u8, glyph.content, if (row == 0) "zig" else "中"));
                            try std.testing.expectEqual(sync and smooth, glyph.font_smoothing);
                            try std.testing.expectEqual(!sync or correct, glyph.linear_correction);
                            const props = sample.getText().?;
                            try std.testing.expectEqual(glyph.font_family, props.font_family);
                            try std.testing.expectEqual(glyph.use_monospace_font, props.use_monospace_font);
                            try std.testing.expectEqual(glyph.font_smoothing, props.font_smoothing);
                            try std.testing.expectEqual(glyph.linear_correction, props.linear_correction);
                            try std.testing.expectEqual(glyph.font_ligatures, props.font_ligatures);
                            try std.testing.expectEqual(glyph.font_size, props.font_size);
                            try std.testing.expectEqual(glyph.font_weight, props.font_weight);
                            try std.testing.expectEqual(glyph.monospace_char_width, props.monospace_char_width);
                            try std.testing.expectEqual(glyph.line_height, props.line_height);
                            try std.testing.expectEqual(glyph.bg_hint_rgba, props.bg_hint_rgba);
                        }
                    }
                }
            }
        }
    }
}

test "settings terminal preview follows the draft and drawable without replacing focused controls" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.font_cell_width = 8;
    f.cx.window_scale = 2;
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    try f.controller.editKey("ui", "theme", .{ .text = "abyssal-trench" });
    const source = f.registry.get("abyssal-trench").?.theme;
    const mounted = try f.mount();
    const preview = byId(mounted.root, "settings.font.preview").?;
    const command = byId(preview, "settings.font.preview.command").?;
    const prompt = byId(preview, "settings.font.preview.prompt").?;
    const warning = byId(preview, "settings.font.preview.warning").?;
    const diagnostic = byId(preview, "settings.font.preview.diagnostic").?;
    const failure = byId(preview, "settings.font.preview.error").?;
    const success = byId(preview, "settings.font.preview.success").?;
    const row0 = byId(preview, "settings.font.preview.line.0").?;
    const row1 = byId(preview, "settings.font.preview.line.1").?;
    const row2 = byId(preview, "settings.font.preview.line.2").?;
    try std.testing.expectEqual(@as(f32, 108), preview.globalRect().h);
    try std.testing.expectEqual(@as(f32, 10), preview.style.effectiveRadius());
    try std.testing.expect(row0.globalRect().y < row1.globalRect().y and row1.globalRect().y < row2.globalRect().y);
    try std.testing.expectEqualStrings("~/zerowork main $ ", prompt.getText().?.content);
    try std.testing.expectEqualStrings("zig build test", command.getText().?.content);
    try std.testing.expectEqualStrings("All 80 themes passed!", success.getText().?.content);
    try std.testing.expect(warning.getText().?.use_italic_font);
    try std.testing.expectEqual(command.getText().?.font_weight + 300, success.getText().?.font_weight);
    try std.testing.expect(!ui.Color.eql(warning.getText().?.color, failure.getText().?.color));
    try std.testing.expectEqual(@as(f32, 8), command.getText().?.monospace_char_width);

    const font_size = inputFor(mounted, "settings.field.font_size");
    f.cx.setFocus(font_size.input_container_node);
    replaceInput(font_size, "17");
    try std.testing.expectEqual(@as(f32, 17), command.getText().?.font_size);
    f.cx.handleKeyDown(.@"return", .{});
    try std.testing.expect(f.cx.focused_node == font_size.input_container_node);
    const cursor = font_size.cursor_pos;
    inputEvent(font_size, .{ .ime_preedit = .{ .text = "ni", .cursor_utf8_offset = 2 } });
    try f.controller.editKey("ui", "line_height", .{ .decimal = 1.75 });
    mounted.refreshFooter();
    try std.testing.expectEqual(@as(f32, 30.0 / 17.0), command.getText().?.line_height);
    try std.testing.expect(font_size.imeIsComposing());
    try std.testing.expectEqual(cursor, font_size.cursor_pos);
    inputEvent(font_size, .{ .ime_preedit = .{ .text = "", .cursor_utf8_offset = 0 } });

    const spacing = byId(mounted.root, "settings.slider.letter_spacing").?;
    f.cx.setFocus(spacing);
    f.cx.handleKeyDown(.right, .{});
    try std.testing.expectEqual(@as(f32, 8.5), command.getText().?.monospace_char_width);
    try std.testing.expect(f.cx.focused_node == spacing);
    const unsnapped = diagnostic.getText().?.color;
    for ([_][]const u8{ "font_smoothing", "text_linear_correction", "font_ligatures", "force_theme_palette" }) |key| {
        var buffer: [80]u8 = undefined;
        const control = byId(mounted.root, try std.fmt.bufPrint(&buffer, "settings.toggle.{s}", .{key})).?;
        f.cx.setFocus(control);
        f.cx.handleKeyDown(.space, .{});
        try std.testing.expect(f.cx.focused_node == control);
    }
    // Smoothing now defaults on, so toggling it in the test turns it off.
    try std.testing.expect(!command.getText().?.font_smoothing);
    try std.testing.expect(!command.getText().?.linear_correction);
    try std.testing.expectEqual(false, command.getText().?.font_ligatures.?);
    try std.testing.expect(!ui.Color.eql(unsnapped, diagnostic.getText().?.color));

    const terminal_colors = @import("ui/terminal_colors.zig");
    const raw = diagnostic.getText().?.color;
    try f.controller.editKey("ui", "minimum_contrast", .{ .decimal = 14 });
    mounted.refreshFooter();
    try std.testing.expectEqual(terminal_colors.ensureContrast(raw, preview.getBackground(), 14, false), diagnostic.getText().?.color);
    try std.testing.expect(!command.getText().?.display_p3);
    f.cx.window_display_p3 = true;
    _ = f.cx.render();
    const wide_background = @import("ui/terminal_surface.zig").p3Color(source.display_p3.?.bg, 255);
    try std.testing.expectEqual(wide_background, command.getText().?.bg_hint_rgba.?);
    try std.testing.expectEqual(wide_background, preview.getBackground());
    try std.testing.expect(command.getText().?.display_p3);
    const p3 = byId(mounted.root, "settings.toggle.use_display_p3").?;
    f.cx.setFocus(p3);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(!command.getText().?.display_p3);
    try std.testing.expectEqual(@as(usize, 0), f.rebuilds);
}

test "appearance transparency uses tenths for display submission and slider keyboard" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.value.ui.materials.background.transparency = 74.48309;
    const mounted = try f.mount();
    const input = inputFor(mounted, "settings.field.transparency");
    try std.testing.expectEqualStrings("74.5", input.getText());
    f.cx.setFocus(input.input_container_node);
    f.cx.handleKeyDown(.@"return", .{});
    try std.testing.expectApproxEqAbs(@as(f32, 74.5), f.controller.model.value.ui.materials.background.transparency, 0.0001);
    const slider = byId(mounted.root, "settings.slider.transparency").?;
    try std.testing.expectEqualStrings("GlassSlider", slider.meta.ownership.meta.component_name.?);
    f.cx.setFocus(slider);
    f.cx.handleKeyDown(.right, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 74.6), f.controller.model.value.ui.materials.background.transparency, 0.0001);
    try std.testing.expectEqualStrings("74.6", input.getText());
    clickButton(byId(mounted.root, "settings.slider.decrease.transparency").?);
    try std.testing.expectEqualStrings("74.5", input.getText());
    try std.testing.expectApproxEqAbs(@as(f32, 74.5), f.controller.model.value.ui.materials.background.transparency, 0.0001);
}

test "command info global toggle participates in the saved appearance draft" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.folded_sections = 0;
    f.controller.model.selectPage(1);
    const mounted = try f.mount();
    const toggle = byId(mounted.root, "settings.toggle.command_info").?;
    try std.testing.expectEqualStrings("GlassToggle", toggle.meta.ownership.meta.component_name.?);
    try std.testing.expect(f.controller.model.value.ui.command_info);
    try std.testing.expectEqual(true, toggle.behavior.interaction.a11y.?.checked.?);
    f.cx.setFocus(toggle);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(!f.controller.model.value.ui.command_info);
    try std.testing.expectEqual(false, toggle.behavior.interaction.a11y.?.checked.?);
    try std.testing.expect(f.controller.model.dirty and f.controller.canSave());
    try std.testing.expect(f.controller.model.value.ssh.auto_shell_integration);
    f.busy = true;
    mounted.refreshFooter();
    try std.testing.expect(toggle.behavior.interaction.a11y.?.disabled);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(!f.controller.model.value.ui.command_info);
    f.busy = false;
    mounted.refreshFooter();
    f.cx.setFocus(toggle);
    f.cx.handleKeyDown(.space, .{});
    try std.testing.expect(f.controller.model.value.ui.command_info);
    try std.testing.expect(!f.controller.model.dirty);
}

fn foldFrame(cx: *ui.Cx) void {
    // Explicitly drive deterministic frames; production wakes via a real timer.
    cx.requestRedraw();
    cx.advanceFrameClock();
    _ = cx.render();
}
fn foldHeader(header: *ui.Node) void {
    _ = header.behavior.events.on_event.?(.{ .key_down = .{ .key = .space } }, header.behavior.events.event_context);
}

test "settings folds animate locally and keep fields summaries and accessory alignment" {
    const pages = [_]usize{ 0, 3, 9 };
    const headers = [_][]const u8{ "settings.materials.header", "settings.ssh.connection.header", "已内置" };
    const summaries = [_][]const u8{ "settings.appearance.materials.summary", "settings.ssh.connection.summary", "已内置.summary" };
    for (pages, headers, summaries) |page, header_id, summary_id| {
        var f: AppearanceFixture = undefined;
        try f.init();
        defer f.deinit();
        try f.cx.setTestFrameStep(16);
        f.controller.model.selectPage(page);
        f.controller.folded_sections = 0;
        const plugins = [_]@import("host/plugin_registry.zig").PluginManifest{
            .{ .id = "ssh", .display_name = "SSH", .plugin_version = "1.0", .origin = .builtin, .workspace_kind = "terminal", .content_renderer = "terminal" },
        };
        if (page == 9) f.controller.plugin_page.registry_source = .{ .published = .{ .entries = &plugins, .renderers = &.{} } };
        const mounted = try f.mount();
        foldFrame(f.cx);
        const header = byId(mounted.root, header_id) orelse {
            std.debug.print("missing fold header page={d} id={s}\n", .{ page, header_id });
            return error.MissingFoldHeader;
        };
        try std.testing.expect(header.behavior.interaction.a11y.?.expanded.?);
        const item = header.parent.?;
        const content = byId(item, "accordion.content").?;
        const open_height = content.globalRect().h;
        try std.testing.expect(open_height > 0);
        const field = if (page == 3) byId(mounted.root, "settings.field.keepalive_sec") else null;
        if (field) |node| replaceInput(@ptrCast(@alignCast(node.behavior.events.event_context.?)), "47");
        const changes_before = f.rebuilds;
        foldHeader(header);
        foldFrame(f.cx);
        foldFrame(f.cx);
        try std.testing.expect(content.globalRect().h > 0);
        try std.testing.expect(content.globalRect().h < open_height);
        try std.testing.expectApproxEqAbs(@as(f32, 64), header.globalRect().h, 0.1);
        // Reverse before collapse completes; the same instance animates back.
        const partial = content.globalRect().h;
        foldHeader(header);
        foldFrame(f.cx);
        try std.testing.expect(content.globalRect().h >= partial - 0.1);
        for (0..30) |_| foldFrame(f.cx);
        try std.testing.expectApproxEqAbs(open_height, content.globalRect().h, 0.2);
        try std.testing.expect(byId(mounted.root, summary_id).?.style.display != .none);
        foldHeader(header);
        for (0..30) |_| foldFrame(f.cx);
        try std.testing.expectApproxEqAbs(@as(f32, 0), content.globalRect().h, 0.1);
        try std.testing.expectApproxEqAbs(@as(f32, 64), header.globalRect().h, 0.1);
        try std.testing.expect(byId(mounted.root, summary_id).?.style.display != .none);
        try std.testing.expectEqual(changes_before, f.rebuilds);
        try std.testing.expectEqual(header, byId(mounted.root, header_id).?);
        if (field) |node| {
            try std.testing.expectEqual(node, byId(mounted.root, "settings.field.keepalive_sec").?);
            const input: *ui.widgets.input.TextInputState = @ptrCast(@alignCast(node.behavior.events.event_context.?));
            try std.testing.expectEqualStrings("47", input.getText());
        }
        if (page == 0) {
            const toggle = byId(mounted.root, "settings.toggle.enabled").?.globalRect();
            try std.testing.expectApproxEqAbs(header.globalRect().y + 16 + (header.globalRect().h - 26) / 2, toggle.y + toggle.h / 2, 0.1);
        }
    }
}

test "settings folds respect reduced motion without remounting" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    f.controller.model.selectPage(3);
    f.controller.folded_sections = 0;
    f.cx.reduced_motion = true;
    const mounted = try f.mount();
    foldFrame(f.cx);
    const header = byId(mounted.root, "settings.ssh.connection.header").?;
    const content = byId(header.parent.?, "accordion.content").?;
    const open_height = content.globalRect().h;
    foldHeader(header);
    foldFrame(f.cx);
    try std.testing.expectApproxEqAbs(@as(f32, 0), content.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 64), header.globalRect().h, 0.1);
    foldHeader(header);
    foldFrame(f.cx);
    try std.testing.expectApproxEqAbs(open_height, content.globalRect().h, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 64), header.globalRect().h, 0.1);
    try std.testing.expectEqual(@as(usize, 0), f.rebuilds);
}

test "notification position 6-corner picker supports radiogroup keyboard navigation and draft restore" {
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    const notify_page = @import("config/settings_search.zig").firstPage("弹出位置").?;
    f.controller.model.selectPage(notify_page);
    f.controller.folded_sections = 0;
    const mounted = try f.mount();

    const group = byId(mounted.root, "settings.notifications.position").?;
    try std.testing.expectEqual(.radiogroup, group.behavior.interaction.a11y.?.role);
    const top_right = byId(mounted.root, "settings.notifications.position.top_right").?;
    const bottom_right = byId(mounted.root, "settings.notifications.position.bottom_right").?;
    const bottom_left = byId(mounted.root, "settings.notifications.position.bottom_left").?;
    try std.testing.expectEqual(.radio, top_right.behavior.interaction.a11y.?.role);
    try std.testing.expect(top_right.behavior.interaction.a11y.?.checked.?);
    try std.testing.expectEqual(.top_right, f.controller.model.value.notify.position);

    // Down arrow moves from top_right (index 2) to bottom_right (index 5).
    f.cx.setFocus(top_right);
    f.cx.handleKeyDown(.down, .{});
    try std.testing.expectEqual(.bottom_right, f.controller.model.value.notify.position);
    try std.testing.expect(bottom_right.behavior.interaction.a11y.?.checked.?);
    try std.testing.expect(!top_right.behavior.interaction.a11y.?.checked.?);
    try std.testing.expect(f.cx.isFocused(bottom_right));

    // Clicking bottom_left selects it in the draft.
    const rect = bottom_left.globalRect();
    f.cx.handleMouseDown(rect.x + rect.w / 2, rect.y + rect.h / 2, .{});
    f.cx.handleMouseUp(rect.x + rect.w / 2, rect.y + rect.h / 2);
    try std.testing.expectEqual(.bottom_left, f.controller.model.value.notify.position);
    try std.testing.expect(bottom_left.behavior.interaction.a11y.?.checked.?);
    try std.testing.expect(f.controller.canSave());

    // Discarding restores the default top_right.
    f.controller.discard();
    try std.testing.expectEqual(.top_right, f.controller.model.value.notify.position);
}

fn settingsLayoutFrame(cx: *ui.Cx) void {
    cx.frame_count += 1;
    cx.frame_time_ms += 16;
    cx.layout();
    _ = cx.render();
}

test "settings retained geometry modal and cancel keep mode dimensions through hover and theme" {
    const theme = settings_styles.theme;
    const previous = theme.currentName();
    defer theme.select(previous);
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    const open = try f.scope.createSignal(bool, false);
    const modal = try view.mountDecisionModal(f.cx, f.scope, open);
    _ = try @import("ui/scoped_modal.zig").bind(f.cx, f.scope, modal, .{ .owner = .{ .node = f.cx.root.? } });
    const cancel = try ui.widgets.Button(.{ .label = "取消", .variant = .secondary }).mount(f.scope, f.cx);
    try modal.body.appendChild(f.cx.allocator, cancel);
    open.set(true);
    for ([_]bool{ true, false, true }) |closing| {
        view.sizeDecisionCancel(f.cx.allocator, cancel, closing);
        const width: f32 = if (closing) 112 else 96;
        for ([_]theme.Name{ .light, .dark }) |name| {
            theme.select(name);
            f.cx.setTheme(theme.widgetTheme(name));
            for ([_]bool{ true, false }) |hover| {
                if (hover) cancel.behavior.events.on_hover.?.invoke() else cancel.behavior.events.on_leave.?.invoke();
                settingsLayoutFrame(f.cx);
                try std.testing.expect(cancel.isDisplayedInTree());
                try std.testing.expectEqual(width, cancel.globalRect().w);
                try std.testing.expectEqual(@as(f32, 34), cancel.globalRect().h);
                try std.testing.expectEqual(@as(f32, 480), modal.dialog.globalRect().w);
                try std.testing.expectEqual(@as(f32, 208), modal.dialog.globalRect().h);
            }
        }
    }
}

test "settings retained geometry preview save stays fixed through dirty busy clean and theme" {
    const theme = settings_styles.theme;
    const previous = theme.currentName();
    defer theme.select(previous);
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    const preview = try view.mountMaterialPreviewActions(f.cx, f.scope, &f.controller, .{ .context = &f, .changed = changed, .request_edit = request, .action = action, .appearance = &f.context });
    try f.cx.root.?.appendChild(f.cx.allocator, preview.root);
    const save = byId(preview.root, "settings.materials.preview.save").?;
    // Same live control: first enable via draft, then publish busy, then discard.
    for (0..4) |step| {
        if (step == 1) try f.controller.editKey("ui", "font_size", .{ .unsigned = 18 });
        f.busy = step == 2;
        if (step == 3) f.controller.discard();
        preview.refreshFooter();
        for ([_]theme.Name{ .dark, .light }) |name| {
            theme.select(name);
            f.cx.setTheme(theme.widgetTheme(name));
            for ([_]bool{ true, false }) |hover| {
                if (hover) save.behavior.events.on_hover.?.invoke() else save.behavior.events.on_leave.?.invoke();
                settingsLayoutFrame(f.cx);
                try std.testing.expect(save.isDisplayedInTree());
                try std.testing.expectEqual(step != 1, save.behavior.interaction.a11y.?.disabled);
                try std.testing.expectEqual(@as(f32, 0), save.style.flex_shrink);
                try std.testing.expectEqual(@as(f32, 128), save.globalRect().w);
                try std.testing.expectEqual(@as(f32, 32), save.globalRect().h);
            }
        }
    }
}

test "settings retained geometry outer panel alone retains floating glass after a theme change" {
    const theme = settings_styles.theme;
    const old = theme.currentName();
    const visible = theme.materialVisible();
    defer {
        theme.select(old);
        _ = theme.setMaterialVisible(visible);
    }
    _ = theme.setMaterialVisible(true);
    var f: AppearanceFixture = undefined;
    try f.init();
    defer f.deinit();
    const shell = @import("ui/shell_styles.zig");
    const panel = try ui.boxStyled(f.cx, shell.settingsPanel, .{});
    const body = try ui.boxStyled(f.cx, shell.settingsBody, .{});
    const navigation = try ui.boxStyled(f.cx, shell.settingsNavigation, .{});
    try f.cx.root.?.appendChild(f.cx.allocator, panel);
    try panel.appendChild(f.cx.allocator, body);
    try body.appendChild(f.cx.allocator, navigation);
    for ([_]theme.Name{ .light, .dark }) |name| {
        theme.select(name);
        f.cx.setTheme(theme.widgetTheme(name));
        settingsLayoutFrame(f.cx);
        try std.testing.expectEqualDeep(theme.floatingPaneGlass(), panel.style.glass_params().?);
        try std.testing.expect(navigation.style.glass_params() == null);
        try std.testing.expect(navigation.getBackground().a <= 51);
        try std.testing.expect(navigation.getBackground().a > 0);
        try std.testing.expectEqual(@import("ui/v3_geometry.zig").settings_sidebar, navigation.globalRect().w);
    }
}
