const std = @import("std");
const ui = @import("ui");
const binding = @import("../settings_content_view.zig");

const draft = @import("../settings_ai_draft.zig");
const controls = @import("settings_controls.zig");

pub fn matchesProviders(query: []const u8) bool {
    return binding.matches(query, "Provider 模型 API Key 地址 endpoint anthropic OpenAI 兼容 Ollama 服务提供方");
}

/// AI 模型服务：服务提供方与模型。
pub fn mountModelServices(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.ai.models");
    if (matchesProviders(bound.controller.search_query)) try page.root.appendChild(cx.allocator, try bound.providers(cx));
    return page.finish();
}

/// AI 助手：权限、运行方式、对话显示与上下文隐私。
pub fn mountContent(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.ai");
    const query = bound.controller.search_query;
    if (binding.matches(query, "权限 确认 执行 自动执行 完全控制 permission_mode 运行方式 批处理 交互式 自行判断 每次询问 execution_mode 保留 任务结束 空闲后关闭 保留任务会话 session_retention interactive_batch_fallback 终端被占用 独立无状态命令")) {
        const section = try page.section("权限与执行", "", ui.icons.shield, 24, "settings.ai.permissions", null);
        try section.segmented(.{ .section = "ai", .key = "permission_mode" }, "默认权限模式", "确认后执行：执行命令前确认。自动执行：授权范围内可自动运行命令和工具，包括组内写操作。", &[_]ui.widgets.SelectOption{ .{ .value = "confirm", .label = "确认后执行" }, .{ .value = "auto", .label = "自动执行" } }, null);
        try section.select(.{ .section = "ai", .key = "execution_mode" }, "默认运行方式", "交互式由助手按任务选择使用当前终端或新建工作会话。", &[_]ui.widgets.SelectOption{
            .{ .value = "auto", .label = "自行判断" },
            .{ .value = "ask", .label = "每次询问" },
            .{ .value = "isolated_exec", .label = "批处理" },
            .{ .value = "interactive", .label = "交互式" },
        }, null);
        try section.select(.{ .section = "ai", .key = "session_retention" }, "任务会话处理", "空闲后关闭、每次询问或保留任务会话。只作用于随后由 AI 创建的资源；已有终端和已创建资源保留原策略。", &[_]ui.widgets.SelectOption{
            .{ .value = "auto_idle", .label = "空闲后关闭" },
            .{ .value = "ask", .label = "每次询问" },
            .{ .value = "keep", .label = "保留任务会话" },
        }, null);
        try section.toggle(.{ .section = "ai", .key = "interactive_batch_fallback" }, "交互式批处理回退", "终端被占用时，独立无状态命令可走批处理执行（交互模式下）。关闭则严格禁止切换。", null);
    }
    if (binding.matches(query, "对话 与显示 跟进行为 排队 引导 follow_up_mode queue steer 服务提供方 默认 Provider 错误 提示 error_hint default_provider 步骤默认显示 步骤 聚合 折叠 展开 step_display")) {
        const section = try page.section("对话与显示", "", ui.icons.settings, 27, "settings.ai.behavior", null);
        const options = try bound.scope.allocator.alloc(ui.widgets.SelectOption, bound.controller.model.value.ai.provider_count);
        defer bound.scope.allocator.free(options);
        var count: usize = 0;
        for (bound.controller.model.value.ai.providers[0..bound.controller.model.value.ai.provider_count]) |provider| {
            const text = try controls.owned(bound.scope, draft.providerName(provider));
            options[count] = .{ .value = text, .label = text, .disabled = !provider.enabled or !draft.eligible(provider) };
            count += 1;
        }
        if (count != 0) try section.select(.{ .section = "ai", .key = "default_provider" }, "默认服务提供方", "新对话默认使用的模型服务。", options[0..count], null);
        try section.segmented(.{ .section = "ai", .key = "follow_up_mode" }, "跟进行为", "引导：补充到当前任务。排队：当前任务完成后依次处理。", &[_]ui.widgets.SelectOption{
            .{ .value = "steer", .label = "引导", .test_id = "settings.follow_up_mode.steer" },
            .{ .value = "queue", .label = "排队", .test_id = "settings.follow_up_mode.queue" },
        }, null);
        try section.segmented(.{ .section = "ai", .key = "step_display" }, "步骤默认显示", "只决定新步骤组的初始状态；已有组和手动收展状态保持不变。", &[_]ui.widgets.SelectOption{
            .{ .value = "collapsed", .label = "折叠", .test_id = "settings.step_display.collapsed" },
            .{ .value = "expanded", .label = "展开", .test_id = "settings.step_display.expanded" },
        }, null);
        try section.select(.{ .section = "ai", .key = "error_hint" }, "错误轻提示", "智能模式下，前台显示失败命令、输出和退出码，后台长命令失败时提醒。关闭提示不影响命令记录。", &[_]ui.widgets.SelectOption{
            .{ .value = "smart", .label = "智能" },
            .{ .value = "all", .label = "所有非零退出码" },
            .{ .value = "off", .label = "关闭" },
        }, null);
    }
    if (binding.matches(query, "上下文 隐藏连接身份 来源 脱敏 隐私 IP 主机 用户 redact_ip 附件 图片 本地 文本 文件 引用 attachment")) {
        const section = try page.section("上下文与隐私", "", ui.icons.file_text, 25, "settings.ai.context", null);
        try section.toggle(.{ .section = "ai", .key = "redact_ip" }, "隐藏连接身份", "隐藏 SSH 连接的 IP、主机名和用户名。终端正文与附件仍按原文发送，请检查敏感内容。", null);
        try section.readonly("图片附件上限", "最多 4 张 · 单张 10 MB");
        try section.readonly("本地文本上限", "UTF-8 · 64 KiB");
    }
    if (query.len == 0) try page.footnote("引导模式下可使用 ⌘⇧Enter 临时改为排队发送。");
    return page.finish();
}

/// AI 子 Agent：子 Agent、多智能体与角色模板。
pub fn mountChildren(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.ai.children");
    const query = bound.controller.search_query;
    if (binding.matches(query, "子 Agent 默认上下文 独立 继承 复用策略 每次新建 优先复用 模型决定 预算 并发 上限 child_context_mode child_reuse_policy child_max_active child_request_concurrency model_slots")) {
        const section = try page.section("子 Agent 默认与预算", "只用于之后创建的子配置；已有子配置保持原选择", ui.icons.get("messages-square").?, 30, "settings.ai.children", null);
        try section.segmented(.{ .section = "ai", .key = "child_context_mode" }, "默认上下文", "独立上下文从任务材料开始；继承上下文复制创建时已消费的合法历史。", &[_]ui.widgets.SelectOption{
            .{ .value = "independent", .label = "独立上下文", .test_id = "settings.child_context.independent" },
            .{ .value = "inherit", .label = "继承当前", .test_id = "settings.child_context.inherit" },
        }, null);
        try section.select(.{ .section = "ai", .key = "child_reuse_policy" }, "默认复用策略", "每次新建默认不可自动复用；优先复用会提示模型先列出并选择明确候选；模型决定默认保守，仍需显式设置可复用。", &[_]ui.widgets.SelectOption{
            .{ .value = "new", .label = "每次新建", .test_id = "settings.child_reuse.new" },
            .{ .value = "prefer_reuse", .label = "优先复用", .test_id = "settings.child_reuse.prefer_reuse" },
            .{ .value = "model", .label = "模型决定", .test_id = "settings.child_reuse.model" },
        }, null);
        try section.input(.{ .section = "ai", .key = "child_max_active" }, "每任务最大活跃数", "1–16，默认 4。", null);
        try section.input(.{ .section = "ai", .key = "child_request_concurrency" }, "每任务并发模型请求", "1–8，默认 2。", null);
        try section.input(.{ .section = "ai", .key = "model_slots" }, "进程级模型请求槽", "2–8，默认 4，进程启动时生效。", null);
    }
    if (binding.matches(query, "并发 会话 标签页 attached max_attached_per_owner")) {
        const section = try page.section("会话并发", "同一标签页并发 AI 会话", ui.icons.get("message-square").?, 32, "settings.ai.concurrency", null);
        try section.input(.{ .section = "ai", .key = "max_attached_per_owner" }, "单标签页最大并发会话", "1–16，默认 4；超出时优先回收最久未使用的空闲会话。", null);
    }
    if (binding.matches(query, "多智能体 编排 模式 停滞 催父 轮次 swarm swarm_mode_default swarm_stall_minutes swarm_stall_parent_minutes boost_max_rounds")) {
        const section = try page.section("多智能体编排", "Swarm 编排默认与停滞检测", ui.icons.get("network").?, 31, "settings.ai.swarm", null);
        try section.select(.{ .section = "ai", .key = "swarm_mode_default" }, "会话初始编排模式", "Auto 由宿主按信号与实质自动判定；Swarm 多子并行；Boost 深度攻坚（仅手动进入）。", &[_]ui.widgets.SelectOption{
            .{ .value = "auto", .label = "Auto 自动判定" },
            .{ .value = "swarm", .label = "Swarm 多子并行" },
            .{ .value = "boost", .label = "Boost 深度攻坚" },
        }, null);
        try section.input(.{ .section = "ai", .key = "swarm_stall_minutes" }, "停滞第一级阈值（分钟）", "1–30，默认 3。", null);
        try section.input(.{ .section = "ai", .key = "swarm_stall_parent_minutes" }, "停滞第二级阈值（分钟）", "1–30，默认 2。", null);
        try section.input(.{ .section = "ai", .key = "boost_max_rounds" }, "Boost 轮次上限", "1–8，默认 5。", null);
    }
    if (binding.matches(query, "角色模板 编排 多智能体 模型 推理强度")) {
        const section = try page.section("角色模板", "", ui.icons.get("layers").?, 32, "settings.ai.role_templates", null);
        try @import("settings_role_templates.zig").mount(section);
    }
    return page.finish();
}

/// 技能与 MCP：独立的本地技能 SKILL.md 与 MCP 工具服务管理页。
pub fn mountExtensionsPage(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    const page = try controls.Page.create(cx, bound, "settings.ai.extensions");
    const query = bound.controller.search_query;
    if (binding.matches(query, "技能与 MCP 本地技能 技能 SKILL MCP 服务 工具 导入 stdio HTTP 环境变量 请求头")) {
        if (bound.hooks.mount_extensions) |mount| try page.root.appendChild(cx.allocator, try mount(bound.hooks.context, cx, bound.scope));
    }
    return page.finish();
}

/// 兼容入口：转调技能与 MCP 页。
pub fn mountContext(cx: *ui.Cx, bound: *binding.Binding) !*ui.Node {
    return mountExtensionsPage(cx, bound);
}
