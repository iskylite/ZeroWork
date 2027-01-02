//! Non-UI application service. Controller calls are serialized; each agent's
//! stable runner keeps identity and commit state; its optional Worker owns
//! the model transcript, cancellation, approvals and stream until End releases it.
const std = @import("std");
const identity = @import("../host/identity.zig");
const lifecycle = @import("session_lifecycle.zig");
pub const input = @import("session_input.zig");
const provider = @import("provider.zig");
const wire = @import("wire_history.zig");
const scope = @import("tool_scope.zig");
const Manager = @import("turn_manager.zig").Manager;
const tools = @import("tool_loop.zig");
const stream = @import("stream_mailbox.zig");
const workspace_text = @import("../host/workspace_text_reference.zig");
pub const task_budget = @import("task_budget.zig");

pub const Context = struct {
    fence: input.Fence,
    task: identity.TaskId,
    turn: u64,
    worker_generation: u64 = 0,
    child_origin: ?@import("host_tools.zig").ChildOrigin = null,
    parent_task: ?identity.TaskId = null,
    root_task: identity.TaskId = .{},
    owner: scope.Owner,
    submission: identity.SubmissionId = .{},
    approvals: ?*@import("host_approval.zig").Broker = null,
    questions: ?*@import("user_interaction.zig").Broker = null,
    pub fn authority(self: Context) @import("host_tools.zig").Context {
        return .{ .conversation_id = self.fence.conversation, .task_id = self.task, .binding = self.owner, .binding_revision = self.fence.binding, .grant_revision = self.fence.environment, .child_origin = self.child_origin };
    }
};
pub const Prepared = struct {
    reasoning: ?*const @import("live_reasoning.zig").State = null,
    file_references: ?@import("../host/local_file_reference.zig").Projection = null,
    workspace_file: ?*workspace_text.Lease = null,
    skills: ?@import("skill_context.zig").Loader = null,
    provider: provider.Provider,
    request: provider.ChatRequest,
    scope: scope.Scope,
    host: ?tools.Host = null,
    policy: @import("permission.zig").Engine = .{},
    limits: tools.Limits = .{},
    observer: ?Manager.Observer = null,
    policy_revision: u64 = 1,
    compaction: ?@import("provider_config.zig").ProviderConfig = null,
    /// Worker-owned allocations/bridges are disposed only after the IO call
    /// and all tool consumers have returned. No UI Scope or Node may be held.
    context: ?*anyopaque = null,
    destroy: ?*const fn (*anyopaque) void = null,
    fn deinit(self: *Prepared) void {
        if (self.destroy) |release| release(self.context.?);
    }
};
pub const Backend = struct {
    context: *anyopaque,
    prepare: *const fn (*anyopaque, std.mem.Allocator, std.Io, Context) anyerror!Prepared,
    capture: ?*const fn (*anyopaque, Context) anyerror!void = null,
    /// Notify resource owners as soon as the worker joins, before disk writes.
    joined: ?*const fn (*anyopaque, *Runner) void = null,
    completed: ?*const fn (*anyopaque, *Runner) anyerror!void = null,
    stop: ?*const fn (*anyopaque, Context) void = null,
    /// Nonblocking controller query. Required for a tool backend: worker
    /// completion alone never proves a PTY/input lease has been released.
    local_released: ?*const fn (*anyopaque, Context) bool = null,
    /// The next model turn may start while a previous execution remains owned
    /// by the backend. End still waits for local_released and release_worker.
    ready_for_next: ?*const fn (*anyopaque, Context) bool = null,
    /// Wake only this agent's approval/question wait, without approving it or
    /// cancelling an already dispatched operation. The bridge returns a real
    /// superseded/unsent receipt and rechecks the dispatch fence after waiting.
    supersede: ?*const fn (*anyopaque, Context) void = null,
    supersede_handoff: ?*const fn (*anyopaque, Context) void = null,
    /// Controller-safe End barrier, after join/capture/completed and local
    /// release. Save final presentation and release backend request resources.
    /// May return ResourceCleanupPending; retry without publishing an unbind.
    release_worker: ?*const fn (*anyopaque) anyerror!void = null,
};
pub const Native = struct {
    arena: std.heap.ArenaAllocator,
    config: @import("provider_config.zig").ProviderConfig,
    pub fn init(a: std.mem.Allocator, config: @import("provider_config.zig").ProviderConfig) !Native {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const owned = arena.allocator();
        var frozen = config;
        frozen.endpoint = try owned.dupe(u8, config.endpoint);
        frozen.model = try owned.dupe(u8, config.model);
        frozen.credential_ref = if (config.credential_ref) |reference| try owned.dupe(u8, reference) else null;
        frozen.auth = switch (config.auth) {
            .none => .none,
            .bearer_memory => |value| .{ .bearer_memory = try owned.dupe(u8, value) },
            .anthropic_memory => |value| .{ .anthropic_memory = try owned.dupe(u8, value) },
        };
        return .{ .arena = arena, .config = frozen };
    }
    pub fn deinit(self: *Native) void {
        if (self.config.auth.value()) |secret| std.crypto.secureZero(u8, @constCast(secret));
        self.arena.deinit();
    }
    /// Native and its owned frozen config outlive the joined runtime.
    pub fn backend(self: *Native) Backend {
        return .{ .context = self, .prepare = prepare };
    }
    fn prepare(raw: *anyopaque, a: std.mem.Allocator, io: std.Io, context: Context) !Prepared {
        const self: *Native = @ptrCast(@alignCast(raw));
        try self.config.validate();
        const Owned = struct {
            allocator: std.mem.Allocator,
            native: @import("provider_transport.zig").NativeContext,
            client: @import("provider_client.zig").Client,
            binding: @import("provider_client.zig").Client.Binding,
            fn release(ptr: *anyopaque) void {
                const value: *@This() = @ptrCast(@alignCast(ptr));
                value.allocator.destroy(value);
            }
        };
        const owned = try a.create(Owned);
        errdefer a.destroy(owned);
        owned.allocator = a;
        owned.native = .{ .io = io };
        owned.client = @import("provider_client.zig").Client.native(a, &owned.native, switch (self.config.kind) {
            .anthropic => .anthropic,
            .ollama => .ollama,
            .openai_compat => .openai_compat,
        });
        owned.binding = .{ .client = &owned.client, .config = self.config };
        return .{ .provider = owned.binding.asProvider(), .request = self.config.chatRequest(.{ .model = self.config.model, .system = "", .messages = &.{} }), .scope = .{ .owner = context.owner, .members = .{} }, .limits = .{ .context_window = self.config.context_window }, .context = owned, .destroy = Owned.release };
    }
};
pub const Worker = struct {
    manager: Manager,
    output: stream.Mailbox,
    cancel: provider.CancelToken = .{},
    base: wire.History = .{},
    result: wire.History = .{},
    approvals: @import("host_approval.zig").Broker = .{},
    questions: @import("user_interaction.zig").Broker = .{},
    conflicts: @import("host_conflict_arbiter.zig").Broker = .{},

    fn deinit(self: *Worker, a: std.mem.Allocator) void {
        self.approvals.stop();
        self.questions.stop();
        self.conflicts.stop();
        self.manager.deinit();
        self.base.deinit();
        self.result.deinit();
        self.output.deinit();
        a.destroy(self);
    }
};
pub const Runner = struct {
    allocator: std.mem.Allocator,
    agent: *lifecycle.Agent,
    backend: Backend,
    worker: ?*Worker = null,
    worker_generation: u64 = 0,
    worker_released: bool = false,
    parent_task: ?identity.TaskId = null,
    root_task: ?identity.TaskId = null,
    task_root: ?*task_budget.Root = null,
    auto_end: bool = false,
    end_when_idle: bool = false,
    pending_task: ?identity.TaskId = null,
    task_outcome: task_budget.Status = .failed,
    slots: ?*task_budget.Slots = null,
    thread: ?std.Thread = null,
    state: std.atomic.Value(enum(u8) { idle, running, done, failed, stopped }) = .init(.idle),
    context: ?Context = null,
    commit_fence: ?input.Fence = null,
    historical_messages: usize = 0,
    record: ?*lifecycle.Record = null,
    failure: ?anyerror = null,
    persistence_failure: ?anyerror = null,
    stats: provider.ChatStats = .{},
    has_tools: bool = false,
    pending_commit: bool = false,
    checkpoint_write: ?lifecycle.Persistence.Write = null,
    pending_notify: bool = false,
    persistence_retry_at_ns: i128 = 0,
    controller_busy: bool = false,
    saved: bool = true,
    capture_failed: bool = false,
    capture_final: bool = false,
    answer_only: bool = false,
    observation_only: bool = false,
    local_files: task_budget.LocalFiles = .none,

    pub fn persistenceRetryDelayNs(self: *const Runner) u64 {
        return @intCast(@max(0, self.persistence_retry_at_ns - @import("../platform/realtime.zig").monotonicNs()));
    }

    fn resetOutput(raw: *anyopaque) void {
        const self: *Runner = @ptrCast(@alignCast(raw));
        self.worker.?.output.reset();
    }
    fn delta(raw: *anyopaque, value: provider.Delta) !void {
        const self: *Runner = @ptrCast(@alignCast(raw));
        switch (value) {
            .text => |bytes| try self.worker.?.output.append(bytes),
            .thinking => |bytes| try self.worker.?.output.appendThinking(bytes),
            else => {},
        }
    }
    fn run(self: *Runner) void {
        var io: std.Io.Threaded = .init(self.allocator, .{});
        defer io.deinit();
        const completed = self.execute(io.io());
        if (completed) |value| {
            self.stats = value;
        } else |err| {
            self.failure = err;
        }
        self.record.?.inbox.closeInput(self.context.?.turn);
        self.state.store(if (self.worker.?.cancel.isCancelled()) .stopped else if (self.failure != null) .failed else .done, .release);
    }
    fn execute(self: *Runner, io: std.Io) !provider.ChatStats {
        var prepared = try self.backend.prepare(self.backend.context, self.allocator, io, self.context.?);
        defer prepared.deinit();
        if (!prepared.scope.owner.eql(self.context.?.owner)) return error.BindingChanged;
        if (prepared.request.run_timeout_ms) |timeout_ms| try self.task_root.?.configure(self.context.?.task, timeout_ms);
        self.has_tools = prepared.host != null;
        if (self.has_tools and self.backend.local_released == null) return error.HostCleanupContractRequired;
        if (prepared.request.tool_table) |table| if (table.host_context) |captured| {
            if (!captured.conversation_id.eql(self.context.?.fence.conversation) or !captured.task_id.eql(self.context.?.task) or captured.binding_revision != self.context.?.fence.binding or !std.meta.eql(captured.child_origin, self.context.?.child_origin)) return error.InvalidHostAuthority;
        };
        if (self.context.?.child_origin != null) {
            if (prepared.host != null and prepared.request.tool_table == null) return error.InvalidHostAuthority;
            for (prepared.scope.memberIds()) |id| {
                for (self.agent.targets) |target| if (@backingInt(target.session_id) == id) break else {} else return error.TargetOutsideAssistant;
            }
            if (prepared.request.tool_table) |table| {
                for (table.captured_scope.memberIds()) |id| {
                    for (self.agent.targets) |target| if (@backingInt(target.session_id) == id) break else {} else return error.TargetOutsideAssistant;
                }
                for (table.entries) |entry| for (entry.targets) |binding| {
                    for (self.agent.targets) |target| if (target.eql(binding.owner)) break else {} else return error.TargetOutsideAssistant;
                };
            }
        }
        self.worker.?.manager.read_only = self.observation_only;
        self.worker.?.manager.scope = prepared.scope;
        self.worker.?.manager.tool_host = prepared.host;
        self.worker.?.manager.permission_engine = prepared.policy;
        self.worker.?.manager.tool_limits = prepared.limits;
        self.worker.?.manager.policy_revision = prepared.policy_revision;
        self.worker.?.manager.compaction_config = prepared.compaction;
        self.worker.?.manager.input = &self.record.?.inbox;
        self.worker.?.manager.shared_task = .{ .root = self.task_root.?, .task = self.context.?.task };
        self.worker.?.manager.turn_id = self.context.?.turn;
        self.worker.?.manager.observer = prepared.observer orelse .{ .context = self, .reset = resetOutput, .delta = delta };
        var request = prepared.request;
        request.messages = self.worker.?.base.messages;
        var task_control: TaskControl = .{ .runner = self };
        var task_cancel: provider.CancelToken = .{ .source = .{ .context = &task_control, .poll = TaskControl.cancelled, .user_wait = TaskControl.userWait, .resource_wait = TaskControl.resourceWait } };
        request.cancel = &task_cancel;
        var projection: Projection = .{ .allocator = self.allocator, .original = prepared.provider, .manager = &self.worker.?.manager, .context = self.context.?, .historical_messages = self.historical_messages, .root = self.task_root.?, .slots = self.slots.?, .read_only = self.observation_only, .reasoning = prepared.reasoning, .file_references = prepared.file_references };
        if (prepared.workspace_file) |lease| projection.workspace = .{ .lease = lease, .io = io, .inbox = &self.record.?.inbox, .context_window = prepared.limits.context_window };
        var skill_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer skill_arena.deinit();
        projection.skills = if (prepared.skills) |loader| .{ .loader = loader, .allocator = skill_arena.allocator(), .io = io, .context_window = prepared.limits.context_window } else null;
        const adapter: provider.Provider = .{ .ctx = &projection, .chat = Projection.chat, .models = Projection.models };
        if (self.answer_only) {
            if (self.worker.?.manager.tool_run) |loop| loop.request.cancel = &task_cancel;
        }
        defer if (self.worker.?.manager.tool_run) |loop| {
            loop.request.cancel = &self.worker.?.cancel;
        };
        const result = if (self.answer_only) self.worker.?.manager.resumeAnswer(adapter, &self.worker.?.cancel) else self.worker.?.manager.run(adapter, request);
        const succeeded = if (result) |_| true else |_| false;
        // Preserve the actual ledger even when Stop/budget wins. Never invent
        // a tool output to make a dangling transcript appear recoverable.
        self.capture_final = succeeded and !self.worker.?.cancel.isCancelled();
        try self.capture();
        if (result) |stats| return stats else |err| {
            if (err == error.Cancelled and !self.worker.?.cancel.isCancelled()) self.task_root.?.check() catch |reason| return reason;
            return err;
        }
    }
    fn capture(self: *Runner) !void {
        self.capture_failed = true;
        if (self.worker.?.manager.tool_run) |loop| {
            try loop.sealInterrupted();
            _ = loop.discardRevokedResults();
            const snapshot = try wire.History.copy(self.allocator, loop.messages.items, if (self.capture_final and self.worker.?.manager.saw_done) self.worker.?.manager.round_text.items else "");
            self.worker.?.result.deinit();
            self.worker.?.result = snapshot;
        }
        self.capture_failed = false;
    }
    const TaskControl = struct {
        runner: *Runner,
        fn cancelled(raw: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            if (self.runner.worker.?.cancel.isCancelled()) return true;
            self.runner.task_root.?.check() catch return true;
            return false;
        }
        fn resourceWait(raw: *const anyopaque, entering: bool) void {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            self.runner.task_root.?.state(self.runner.context.?.task, if (entering) .waiting_model else .running, "") catch {};
        }
        fn userWait(raw: *const anyopaque, entering: bool) void {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            self.runner.task_root.?.userWait(self.runner.context.?.task, entering) catch {};
            if (entering) {
                if (self.runner.worker.?.questions.snapshot()) |question| {
                    self.runner.task_root.?.state(self.runner.context.?.task, .human_wait, question.question.text()) catch {};
                } else if (self.runner.worker.?.approvals.snapshot() != null) self.runner.task_root.?.state(self.runner.context.?.task, .human_wait, "Waiting for an explicit user approval; a parent model cannot grant it.") catch {};
            }
        }
    };
    const Projection = struct {
        allocator: std.mem.Allocator,
        original: provider.Provider,
        manager: *Manager,
        context: Context,
        historical_messages: usize,
        root: *task_budget.Root,
        slots: *task_budget.Slots,
        read_only: bool = false,
        reasoning: ?*const @import("live_reasoning.zig").State = null,
        file_references: ?@import("../host/local_file_reference.zig").Projection = null,
        workspace: ?struct { lease: *workspace_text.Lease, io: std.Io, inbox: *input.Inbox, context_window: u32 } = null,
        skills: ?@import("skill_context.zig").RequestContext = null,
        const BodyBoundary = struct {
            lease: *workspace_text.Lease,
            io: std.Io,
            inbox: *input.Inbox,
            fence: input.Fence,
            cancel: ?*const provider.CancelToken,
            fn begin(raw: *anyopaque) !void {
                const self: *BodyBoundary = @ptrCast(@alignCast(raw));
                try self.lease.beginBody(self.io, self.inbox, self.fence, self.cancel);
            }
        };
        fn models(raw: *anyopaque, a: std.mem.Allocator) ![]provider.ModelInfo {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.original.models(self.original.ctx, a);
        }
        fn chat(raw: *anyopaque, request: provider.ChatRequest, sink: *const fn (*anyopaque, provider.Delta) void, ctx: *anyopaque) !provider.ChatStats {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const workspace_index = workspaceMessage(request.messages);
            if ((workspace_index == null) != (self.workspace == null)) return error.WorkspaceFileReselectRequired;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var projected = request;
            projected.system = try std.fmt.allocPrint(a, "{s}\n本轮起始绑定版本 {d}，环境版本 {d}；当前范围以最新宿主上下文通知和工具表为准。历史环境的连接、目录、执行和审批标识不提供当前操作权；仅当前工具表及本轮查询可确定目标。历史环境前缀用于识别上下文来源，请直接回答用户并省略此前缀。", .{ request.system, self.context.fence.binding, self.context.fence.environment });
            if (self.context.child_origin != null) {
                const board_rules = @import("swarm_prompts.zig").board_protocol_prompt;
                projected.system = try std.fmt.allocPrint(a, "{s}\n你是当前父对话分配的子智能体，只处理本次分配的范围。你不能再派生子智能体、修改父级绑定或管理兄弟任务。需要终端时优先使用已分配且空闲的终端；如没有可用终端，用 host__get_ucurrent_ucontext 或 host__list_usessions 获取来源引用，再用 host__create_ugroup 创建后台工作组，使用返回的 group_ref 和来源引用以 new_only 调用 host__open_usession。来源仅用于创建独立会话，不能在只提供来源的终端执行。等待新会话就绪，再用其 session_ref 调用 host__run_uin_uterminal。继承的历史、技能和用户补充不扩大本次目标或操作授权；当前工具目录和宿主复验决定真实能力。做不到就直说并请父级升级处理，不绕过限制，不伪造结果。\n{s}", .{ projected.system, board_rules });
            }
            if (self.read_only) projected.system = try std.fmt.allocPrint(a, "{s}\n本任务仅允许只读核验。此前结果未知的操作仍是未知，禁止重放、修复或任何写入；只报告本次实际观察及其局限。", .{projected.system});
            const slot_wait = provider.CancelToken.beginResourceWait(request.cancel);
            var waiting = true;
            defer if (waiting) slot_wait.end();
            try self.root.state(self.context.task, .waiting_model, "");
            const ticket = try self.slots.enqueue(self.context.root_task);
            defer self.slots.cancel(ticket);
            while (!self.slots.tryAcquire(ticket)) {
                if (request.cancel) |cancel| if (cancel.isCancelled()) return error.Cancelled;
                try self.root.check();
                (@import("retry.zig").Clock{}).sleep(5 * std.time.ns_per_ms);
            }
            defer self.slots.release(ticket);
            slot_wait.end();
            waiting = false;
            if (request.cancel) |cancel| if (cancel.isCancelled()) return error.Cancelled;
            if (self.manager.tool_run) |loop| {
                if (request.messages.ptr != loop.messages.items.ptr and loop.discardRevokedResults()) return error.ToolResultRevoked;
            }
            const messages = try a.dupe(provider.Message, request.messages);
            for (messages) |*message| {
                if (self.file_references) |*projection| message.content = try projection.project(a, message.content, message.file_reference_spans);
                message.file_reference_spans = &.{};
            }
            const history_environment = @import("history_environment.zig");
            for (messages[0..@min(self.historical_messages, messages.len)]) |*message| {
                const content = if (message.role == .assistant) history_environment.assistantText(message.content) else message.content;
                message.content = try std.fmt.allocPrint(a, history_environment.marker ++ "\n{s}", .{content});
                message.image_owner = null;
                message.image_transform = 0;
                const offloaded = try a.dupe(provider.OffloadedImage, message.offloaded_images);
                for (offloaded) |*value| value.owner = null;
                message.offloaded_images = offloaded;
            }
            projected.messages = messages;
            if (self.reasoning) |live| projected = live.apply(projected);
            if (self.skills) |*skills| try skills.apply(a, projected, messages, request.messages);
            try self.root.take(self.context.task, 1, 0);
            if (self.manager.tool_run) |loop| if (loop.discardRevokedResults()) {
                if (request.messages.ptr != loop.messages.items.ptr) {
                    try self.root.usage(self.context.task, null);
                    return error.ToolResultRevoked;
                }
                for (messages, request.messages) |*message, current| {
                    if (current.role == .tool and std.mem.eql(u8, current.content, tools.Loop.revoked_result_body)) message.* = current;
                }
            };
            var boundary: BodyBoundary = undefined;
            if (self.workspace) |current| {
                errdefer self.root.usage(self.context.task, null) catch {};
                const index = workspace_index.?;
                const bytes = try current.lease.takeForSend(a, current.io, current.inbox, self.context.fence, request.cancel);
                // This is the ephemeral provider copy, never the inbox or the
                // manager's retained history. The model gets no file locator.
                const filename = try std.json.Stringify.valueAlloc(a, current.lease.relative, .{});
                messages[index].content = try std.fmt.allocPrint(a, "{s}\n\n<workspace_text_attachment>\nrelative_path={s}\nbytes={d}\ntext:\n{s}\n</workspace_text_attachment>", .{ messages[index].content, filename, bytes.len, bytes });
                messages[index].workspace_reselect_required = false;
                try @import("local_text_request.zig").checkContext(projected, current.context_window);
                try current.lease.requireCurrent(current.inbox, self.context.fence);
                boundary = .{ .lease = current.lease, .io = current.io, .inbox = current.inbox, .fence = self.context.fence, .cancel = request.cancel };
                projected.workspace_body_gate = .{ .context = &boundary, .begin = BodyBoundary.begin };
            }
            const result = self.original.chat(self.original.ctx, projected, sink, ctx);
            try self.root.usage(self.context.task, if (result) |stats| stats else |_| null);
            if (self.workspace != null) return result catch |err| switch (err) {
                error.Cancelled, error.WorkspaceFileLocalFixtureOnly => return err,
                else => return error.WorkspaceFileReselectRequired,
            };
            return result;
        }
    };

    /// Historical user turns may retain a reselect hint but never grant a
    /// fresh request. Ignore assistant/tool/internal context messages.
    fn workspaceMessage(messages: []const provider.Message) ?usize {
        var i = messages.len;
        while (i != 0) {
            i -= 1;
            if (messages[i].role == .user and messages[i].origin == .user_or_tool)
                return if (messages[i].workspace_reselect_required) i else null;
        }
        return null;
    }
    fn ensureWorker(self: *Runner) !*Worker {
        if (self.worker) |worker| return worker;
        const generation = if (self.worker_generation == 0) 1 else try identity.advance(self.worker_generation);
        const worker = try self.allocator.create(Worker);
        worker.* = .{ .manager = Manager.init(self.allocator), .output = stream.Mailbox.init(self.allocator) };
        self.worker = worker;
        self.worker_generation = generation;
        return worker;
    }
    fn stopWorker(self: *Runner) void {
        if (self.worker) |worker| {
            worker.cancel.cancel();
            worker.approvals.stop();
            worker.questions.stop();
            worker.conflicts.stop();
        }
    }
    fn supersedeWorker(self: *Runner) void {
        if (self.worker) |worker| {
            worker.approvals.supersede();
            worker.questions.supersede();
            worker.conflicts.supersede();
        }
    }
    fn supersedeWorkerForHandoff(self: *Runner) void {
        if (self.worker) |worker| {
            worker.approvals.supersedeForHandoff();
            worker.questions.supersede();
            worker.conflicts.supersede();
        }
    }
    fn releaseWorker(self: *Runner) void {
        if (self.worker) |worker| worker.deinit(self.allocator);
        self.worker = null;
        // A failed durable unbind retains only the fence/record and saved
        // receipt; no pointer in Context may keep the destroyed brokers alive.
        if (self.context) |*context| {
            context.approvals = null;
            context.questions = null;
        }
    }
    fn deinit(self: *Runner) void {
        self.stopWorker();
        if (self.thread) |thread| thread.join();
        if (self.checkpoint_write) |write| write.release(write.context);
        self.checkpoint_write = null;
        self.releaseWorker();
        self.allocator.destroy(self);
    }
};
pub const Service = struct {
    allocator: std.mem.Allocator,
    store: lifecycle.Store,
    runners: std.ArrayList(*Runner) = .empty,
    next_turn: u64 = 1,
    task_roots: std.ArrayList(*task_budget.Root) = .empty,
    slots: task_budget.Slots = .{},
    mode: input.Mode = .steer,
    /// V0.7 §2.3: frozen child task limit for new roots (1–16).
    child_limit: u8 = 4,
    /// Per-Owner live attached Agent ceiling (default 4, configurable).
    max_attached_limit: usize = max_attached_per_owner,
    pub fn init(a: std.mem.Allocator) Service {
        return .{ .allocator = a, .store = lifecycle.Store.init(a) };
    }
    pub fn applySettings(self: *Service, ai: @import("../config/config.zig").Ai) void {
        self.mode = ai.follow_up_mode;
        // V0.7 §2.3: freeze the process-level model slots and per-root request
        // concurrency from configuration; a mid-run edit applies only where
        // the design allows (slot config takes effect at process start, the
        // call below is idempotent for the already-frozen default).
        self.slots.configure(ai.model_slots, ai.child_request_concurrency);
        self.child_limit = ai.child_max_active;
        self.max_attached_limit = ai.max_attached_per_owner;
        self.store.max_attached_per_owner = ai.max_attached_per_owner;
    }
    pub fn deinit(self: *Service) void {
        for (self.runners.items) |runner| runner.stopWorker();
        for (self.runners.items) |runner| runner.deinit();
        self.runners.deinit(self.allocator);
        for (self.task_roots.items) |root| {
            root.deinit();
            self.allocator.destroy(root);
        }
        self.task_roots.deinit(self.allocator);
        self.store.deinit();
    }
    pub fn attach(self: *Service, owner: scope.Owner, backend: Backend) !*Runner {
        const agent = try self.store.attach(owner);
        for (self.runners.items) |runner| if (runner.agent.id.eql(agent.id)) return runner;
        try self.runners.ensureUnusedCapacity(self.allocator, 1);
        const runner = try self.allocator.create(Runner);
        runner.* = .{ .allocator = self.allocator, .agent = agent, .backend = backend };
        self.runners.appendAssumeCapacity(runner);
        return runner;
    }
    pub const max_attached_per_owner = lifecycle.Store.default_max_attached_per_owner;
    /// Reserve a free attachment for this Owner, LRU-reclaiming the oldest
    /// idle one when the Owner is full. Returns the Agent without binding a
    /// backend: the host still has to construct its executor and publish it
    /// through `attachAgent`. `AttachedLimitReached` means every attachment
    /// is busy, drafted or awaiting confirmation and the caller must surface
    /// the "tag concurrency limit" message instead of silently evicting work.
    pub fn reserveAdditional(self: *Service, owner: scope.Owner) !*lifecycle.Agent {
        // Bounded loop: a victim reclaimed synchronously frees its slot; if it
        // is still draining we report ResourceCleanupPending so the controller
        // retries on a later tick instead of evicting anything else.
        var attempts: usize = 0;
        while (attempts <= self.max_attached_limit) : (attempts += 1) {
            if (self.store.attachAdditional(owner, self.max_attached_limit)) |agent| return agent else |err| {
                if (err != error.AttachedLimitReached) return err;
            }
            const victim = self.oldestReclaimable(owner) orelse return error.AttachedLimitReached;
            try self.reclaim(victim);
            if (victim.current != null) return error.ResourceCleanupPending;
        }
        return error.AttachedLimitReached;
    }
    fn oldestReclaimable(self: *Service, owner: scope.Owner) ?*lifecycle.Agent {
        var candidate: ?*lifecycle.Agent = null;
        for (self.store.agents.items) |value| {
            if (value.role != .attached or value.closing or value.current == null or !value.owner.eql(owner)) continue;
            if (!self.store.attachedReclaimable(value)) continue;
            const runner = self.runnerFor(value.id);
            if (runner) |r| {
                if (r.controller_busy or r.thread != null or r.pending_commit or r.pending_notify or !r.saved) continue;
                if (r.worker) |w| {
                    if (w.approvals.snapshot() != null or w.questions.snapshot() != null or w.conflicts.snapshot() != null) continue;
                }
            }
            if (candidate == null or value.last_used_seq < candidate.?.last_used_seq) candidate = value;
        }
        return candidate;
    }
    /// Publish the executor for an Agent reserved by `reserveAdditional`.
    /// Existing runners for the same Agent are returned unchanged.
    pub fn attachAgent(self: *Service, agent_id: identity.AgentId, backend: Backend) !*Runner {
        for (self.runners.items) |runner| if (runner.agent.id.eql(agent_id)) return runner;
        const agent = self.store.agent(agent_id) orelse return error.AgentNotFound;
        if (agent.role != .attached or agent.closing) return error.AgentClosed;
        try self.runners.ensureUnusedCapacity(self.allocator, 1);
        const runner = try self.allocator.create(Runner);
        runner.* = .{ .allocator = self.allocator, .agent = agent, .backend = backend };
        self.runners.appendAssumeCapacity(runner);
        return runner;
    }
    /// LRU reclamation: end and unbind the victim's idle conversation, keep the
    /// Agent slot alive and un-retired so it can be reused immediately and the
    /// ended conversation stays restorable on the same Agent & environment.
    fn reclaim(self: *Service, victim: *lifecycle.Agent) !void {
        const id = victim.current orelse return;
        const runner = self.runnerFor(victim.id) orelse return error.ResourceCleanupPending;
        if (runner.controller_busy or runner.thread != null or runner.pending_commit or runner.pending_notify or !runner.saved) return error.ResourceCleanupPending;
        const record = self.store.find(id) orelse return error.ConversationNotFound;
        const operation = if (record.ending) |ending| ending.operation else identity.HostOperationId.generate();
        const ticket = try self.store.fence(id);
        try self.endConversation(ticket, operation);
        // An idle conversation has no worker to join; drive End to its durable
        // unbind here. `pollRunner` also calls finishEnd when thread==null.
        try self.pollRunner(runner);
        if (victim.current != null) return error.ResourceCleanupPending;
    }
    /// Every attachment this Owner holds, including ones another window or
    /// group currently displays. Tab/Group close, application quit and the
    /// session→group handoff all iterate this list; none may stop at the first.
    pub fn runnersForOwner(self: *Service, owner: scope.Owner, out: []*Runner) []const *Runner {
        var count: usize = 0;
        for (self.runners.items) |runner| {
            if (runner.agent.role != .attached or runner.agent.closing or !runner.agent.owner.eql(owner)) continue;
            if (count == out.len) break;
            out[count] = runner;
            count += 1;
        }
        return out[0..count];
    }
    /// Retire every live attachment on this Owner. Reports false while any
    /// executor still has work; callers poll `closeWindow` before this.
    pub fn retireOwner(self: *Service, owner: scope.Owner) bool {
        for (self.runners.items) |runner| {
            if (runner.agent.role != .attached or runner.agent.closing or !runner.agent.owner.eql(owner)) continue;
            self.retire(runner.agent.id) catch return false;
        }
        return true;
    }
    /// Main-thread binding/factory publication. This does not start a model;
    /// the caller submits an explicit owned task input through the same inbox.
    pub fn useChild(self: *Service, parent: input.Fence, agent_id: identity.AgentId, revision: u64, live: scope.Scope, targets: []const identity.SessionHandle, backend: Backend, parent_task: ?identity.TaskId) !*Runner {
        if (parent_task) |task| {
            const parent_runner = self.runnerFor(parent.agent) orelse return error.NoActiveParentTask;
            const context = parent_runner.context orelse return error.NoActiveParentTask;
            if (!context.root_task.valid() or !context.task.eql(task) or !context.fence.conversation.eql(parent.conversation)) return error.NoActiveParentTask;
        }
        const record = try self.store.childFor(parent, agent_id);
        if (parent_task != null and record.closed_revision != null and !record.child.?.info.reusable) return error.ChildNotReusable;
        const existing = self.runnerFor(agent_id);
        if (existing) |runner| if (runner.worker != null or runner.thread != null or runner.pending_commit or runner.pending_notify or !runner.saved or runner.agent.current != null) return error.ResourceCleanupPending;
        try self.runners.ensureUnusedCapacity(self.allocator, @intFromBool(existing == null));
        const fresh = if (existing == null) try self.allocator.create(Runner) else null;
        errdefer if (fresh) |runner| self.allocator.destroy(runner);
        const ticket = try self.store.bindChild(parent, agent_id, revision, live, targets);
        const runner = existing orelse fresh.?;
        if (existing == null) {
            runner.* = .{ .allocator = self.allocator, .agent = self.store.agent(agent_id).?, .backend = backend };
            self.runners.appendAssumeCapacity(runner);
        } else runner.backend = backend;
        runner.record = record;
        runner.commit_fence = ticket;
        runner.context = null;
        runner.has_tools = false;
        runner.worker_released = false;
        runner.parent_task = null;
        runner.root_task = null;
        runner.observation_only = false;
        runner.local_files = .none;
        runner.auto_end = false;
        runner.end_when_idle = false;
        runner.pending_task = null;
        runner.task_root = null;
        if (parent_task != null) {
            const context = self.runnerFor(parent.agent).?.context.?;
            runner.parent_task = context.task;
            runner.root_task = context.root_task;
        }
        return runner;
    }
    pub fn adoptChild(self: *Service, record: *lifecycle.Record, backend: Backend, root: *task_budget.Root, fact: task_budget.Fact) !*Runner {
        const agent_id = record.child.?.info.agent;
        const runner = self.runnerFor(agent_id) orelse fresh: {
            try self.runners.ensureUnusedCapacity(self.allocator, 1);
            const fresh = try self.allocator.create(Runner);
            fresh.* = .{ .allocator = self.allocator, .agent = self.store.agent(agent_id).?, .backend = backend };
            self.runners.appendAssumeCapacity(fresh);
            break :fresh fresh;
        };
        runner.backend = backend;
        runner.observation_only = fact.read_only;
        runner.local_files = fact.local_files;
        runner.context = null;
        runner.record = record;
        runner.commit_fence = try self.store.fence(record.id);
        runner.parent_task = fact.parent;
        runner.root_task = fact.root;
        runner.task_root = root;
        runner.slots = &self.slots;
        runner.pending_task = fact.task;
        runner.auto_end = true;
        runner.end_when_idle = false;
        runner.worker_released = false;
        runner.saved = true;
        return runner;
    }
    pub fn validateAuthority(self: *Service, authority: @import("host_tools.zig").Context) !*lifecycle.Record {
        try authority.validate();
        const record = self.store.find(authority.conversation_id) orelse return error.ScopeChanged;
        const ticket = self.store.fence(record.id) catch return error.ScopeChanged;
        _ = self.store.validateExecution(ticket) catch return error.ScopeChanged;
        const runner = self.runnerFor(ticket.agent) orelse return error.ScopeChanged;
        const context = runner.context orelse return error.ScopeChanged;
        const current_fence = runner.commit_fence orelse context.fence;
        if (runner.worker == null or runner.worker_released or !context.fence.conversation.eql(authority.conversation_id) or !context.task.eql(authority.task_id) or !runner.agent.owner.eql(authority.binding) or current_fence.binding != authority.binding_revision or !std.meta.eql(context.child_origin, authority.child_origin)) return error.ScopeChanged;
        return record;
    }
    /// Controller-only capability check for both catalog publication and
    /// dispatch. The caller supplies current application and parent policy.
    pub fn localFiles(self: *Service, authority: @import("host_tools.zig").Context, host_ceiling: task_budget.LocalFiles, parent_ceiling: task_budget.LocalFiles) !task_budget.LocalFiles {
        const record = try self.validateAuthority(authority);
        const runner = self.runnerFor(record.binding.?.agent) orelse return error.ScopeChanged;
        if (runner.answer_only or runner.worker.?.cancel.isCancelled()) return .none;
        const available = host_ceiling.intersect(if (runner.observation_only) .read else .write);
        if (record.child == null) return available;
        if (runner.local_files == .none or !self.activeFileParent(runner)) return .none;
        return available.intersect(parent_ceiling).intersect(runner.local_files);
    }

    fn activeFileParent(self: *Service, child: *Runner) bool {
        const delegated_by = child.parent_task orelse return false;
        const parent = child.agent.parent_binding orelse return false;
        const parent_runner = self.runnerFor(parent.agent) orelse return false;
        const context = parent_runner.context orelse return false;
        const parent_fence = parent_runner.commit_fence orelse context.fence;
        const worker = parent_runner.worker orelse return false;
        if (!context.task.eql(delegated_by) or !parent_fence.eql(parent) or
            parent_runner.worker_released or parent_runner.thread == null or
            parent_runner.state.load(.acquire) != .running or worker.cancel.isCancelled())
            return false;
        _ = self.store.validateExecution(parent) catch return false;
        return child.task_root == parent_runner.task_root;
    }

    /// Controller-side reservation lasts until child settlement releases its runner.
    pub fn childReservesSession(self: *const Service, owner: identity.SessionHandle, requesting_task: identity.TaskId) bool {
        for (self.runners.items) |runner| {
            if (runner.agent.role != .child or runner.agent.current == null or runner.worker_released) continue;
            if (runner.context) |context| if (context.task.eql(requesting_task)) continue;
            for (runner.agent.targets) |target| if (target.eql(owner)) return true;
        }
        return false;
    }

    pub fn runnerFor(self: *Service, agent: identity.AgentId) ?*Runner {
        for (self.runners.items) |runner| if (runner.agent.id.eql(agent)) return runner;
        return null;
    }
    pub fn retire(self: *Service, agent_id: identity.AgentId) !void {
        const runner = self.runnerFor(agent_id) orelse return error.AgentNotFound;
        if (runner.controller_busy or runner.thread != null or runner.pending_commit or runner.pending_notify or !runner.saved) return error.ResourceCleanupPending;
        try self.store.retire(agent_id);
        runner.stopWorker();
    }
    pub fn previewInput(self: *Service, ticket: input.Fence, mode: input.Mode) !input.Route {
        const record = try self.store.validateExecution(ticket);
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        const route = record.inbox.previewRoute(mode);
        if (mode == .queue and route == .start and nextTurnWait(runner, record) != null) return .queue;
        return route;
    }
    pub fn submit(self: *Service, ticket: input.Fence, id: identity.SubmissionId, message: provider.Message, override: ?input.Mode) !input.Receipt {
        const record = try self.store.validateExecution(ticket);
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        {
            record.inbox.beginAdmission();
            defer record.inbox.endAdmission();
            const previous = record.inbox.receipt(id);
            const accepted = try record.inbox.admit(ticket, id, message, override orelse if (previous) |prior| prior.mode else self.mode);
            if (previous == null and accepted.route == .steer) {
                runner.supersedeWorker();
                if (!runner.worker_released) if (runner.backend.supersede) |wake| if (runner.context) |context| wake(runner.backend.context, context);
            }
        }
        self.store.touchAgent(runner.agent);
        // Admission has succeeded. Startup failure must leave the input owned
        // and observable, never return a false "not accepted" to the sender.
        self.pump(runner) catch |err| {
            runner.failure = err;
            record.inbox.pauseAll(.failure);
        };
        return record.inbox.receipt(id).?;
    }
    pub fn createAndSubmit(self: *Service, agent_id: identity.AgentId, id: identity.SubmissionId, message: provider.Message, override: ?input.Mode) !input.Receipt {
        const runner = self.runnerFor(agent_id) orelse return error.AgentNotFound;
        if (runner.agent.current) |current| {
            const record = self.store.find(current).?;
            if (record.inbox.receipt(id) == null) return error.BindingConflict;
            return self.submit(try self.store.fence(current), id, message, override);
        }
        const ticket = try self.store.createWithInput(agent_id, id, message, override orelse self.mode);
        const record = self.store.find(ticket.conversation).?;
        self.pump(runner) catch |err| {
            runner.failure = err;
            record.inbox.pauseAll(.failure);
        };
        return record.inbox.receipt(id).?;
    }
    pub fn pump(self: *Service, runner: *Runner) !void {
        if (runner.controller_busy or runner.thread != null or runner.agent.busy or runner.pending_commit or runner.pending_notify) return;
        const conversation = runner.agent.current orelse return;
        const record = self.store.find(conversation).?;
        if (record.ending != null) return;
        const queued = record.inbox.next() orelse return;
        if (nextTurnWait(runner, record) != null) return;
        if (runner.pending_task) |task| {
            const root = runner.task_root orelse return error.TaskNotFound;
            const fact = try root.factForTask(task);
            var waiting = false;
            if (fact.dependencies) |dependencies| for (dependencies) |dependency| {
                const prior = try root.factForTask(dependency);
                if (!task_budget.terminal(prior.status)) {
                    waiting = true;
                } else if (prior.status != .succeeded) {
                    var msg_buf: [256]u8 = undefined;
                    const reason = std.fmt.bufPrint(&msg_buf, "前序任务 #{d} ({s}) 未通过（状态：{s}）", .{
                        prior.seq,
                        if (prior.label.len != 0) prior.label else "未命名",
                        @tagName(prior.status),
                    }) catch "前序任务未通过";
                    return self.cancelPendingChild(runner, reason);
                }
            };
            if (waiting) {
                if (fact.status != .queued_dependency) try root.state(task, .queued_dependency, "");
                return;
            }
            if (fact.status == .queued_dependency) try root.state(task, .running, "");
        }
        try self.start(runner, record, queued);
    }
    fn pruneSettledTaskRoots(self: *Service) void {
        const max_retained_roots: usize = 32;
        if (self.task_roots.items.len <= max_retained_roots) return;
        var i: usize = 0;
        while (i < self.task_roots.items.len and self.task_roots.items.len > max_retained_roots) {
            const root = self.task_roots.items[i];
            var referenced = false;
            for (self.runners.items) |runner| {
                if (runner.task_root == root) {
                    referenced = true;
                    break;
                }
            }
            if (referenced) {
                i += 1;
                continue;
            }
            var all_terminal = true;
            root.lock();
            for (root.facts[0..root.count]) |fact| {
                if (!task_budget.terminal(fact.status)) {
                    all_terminal = false;
                    break;
                }
            }
            root.mutex.unlock();
            if (!all_terminal) {
                i += 1;
                continue;
            }
            _ = self.task_roots.orderedRemove(i);
            root.deinit();
            self.allocator.destroy(root);
        }
    }

    fn start(self: *Service, runner: *Runner, record: *lifecycle.Record, queued: input.Receipt) !void {
        _ = try runner.ensureWorker();
        runner.worker_released = false;
        const conversation = record.id;
        const ticket = try self.store.fence(conversation);
        _ = try self.store.validateExecution(ticket);
        if (record.last_turn != 0) self.next_turn = @max(self.next_turn, try identity.advance(record.last_turn));
        const next = try identity.advance(self.next_turn);
        var base = try wire.History.copy(self.allocator, record.history.messages, "");
        var owned = true;
        errdefer if (owned) base.deinit();
        const task = runner.pending_task orelse identity.TaskId.generate();
        const context: Context = .{ .child_origin = if (runner.agent.parent_binding) |parent| .{ .agent = runner.agent.id, .parent = parent, .worker_generation = runner.worker_generation, .scope_revision = runner.agent.environment } else null, .parent_task = runner.parent_task, .root_task = runner.root_task orelse task, .fence = ticket, .task = task, .turn = self.next_turn, .worker_generation = runner.worker_generation, .owner = runner.agent.owner, .submission = queued.id, .approvals = &runner.worker.?.approvals, .questions = &runner.worker.?.questions };
        if (runner.parent_task != null) {
            const parent_runner = self.runnerFor(runner.agent.parent_binding.?.agent) orelse return error.NoActiveParentTask;
            runner.task_root = parent_runner.task_root orelse return error.NoActiveParentTask;
        } else {
            self.pruneSettledTaskRoots();
            try self.task_roots.ensureUnusedCapacity(self.allocator, 1);
            const root = try self.allocator.create(task_budget.Root);
            root.* = task_budget.Root.init(self.allocator);
            root.persist = .{ .context = &self.store, .write = lifecycle.Store.persistTask };
            // V0.7 §11.1: board posts ride the same session journal.
            root.board_persist = .{ .context = &self.store, .write = lifecycle.Store.persistBoardPost };
            // V0.7 §2.3: the root freezes the configured child limit.
            root.child_limit = self.child_limit;
            self.task_roots.appendAssumeCapacity(root);
            runner.task_root = root;
        }
        runner.slots = &self.slots;
        if (runner.pending_task == null) try runner.task_root.?.add(.{ .root = context.root_task, .task = context.task, .parent = context.parent_task, .conversation = record.id, .agent = runner.agent.id, .generation = runner.worker_generation, .read_only = runner.observation_only, .local_files = runner.local_files, .targets = if (runner.agent.role == .child) runner.agent.targets else null });
        record.task_pending = true;
        try runner.worker.?.approvals.configure(context.authority(), ticket.environment);
        runner.worker.?.questions.configure(context.authority());
        _ = try record.inbox.claim(queued.id, queued.revision, null, self.next_turn, .start);
        record.inbox.setWorkPhase(context.turn, .starting);
        runner.worker.?.base.deinit();
        runner.worker.?.base = base;
        owned = false;
        runner.worker.?.result.deinit();
        runner.failure = null;
        runner.persistence_retry_at_ns = 0;
        runner.stats = .{};
        runner.worker.?.cancel = .{};
        runner.saved = false;
        runner.capture_failed = false;
        runner.capture_final = false;
        runner.answer_only = false;
        runner.context = context;
        runner.commit_fence = ticket;
        runner.historical_messages = record.historical_messages;
        runner.record = record;
        runner.has_tools = runner.backend.local_released != null;
        self.next_turn = next;
        runner.pending_task = null;
        runner.worker.?.manager.discardTranscript();
        if (runner.backend.capture) |capture| capture(runner.backend.context, context) catch |err| {
            std.log.warn("AI request capture failed: {s}", .{@errorName(err)});
            runner.failure = err;
            runner.saved = true;
            runner.pending_notify = true;
            runner.state.store(.failed, .release);
            record.inbox.finish(context.turn, .failure);
            if (runner.backend.joined) |joined| joined(runner.backend.context, runner);
            return err;
        };
        runner.agent.busy = true;
        runner.state.store(.running, .release);
        runner.thread = std.Thread.spawn(.{}, Runner.run, .{runner}) catch |err| {
            runner.agent.busy = false;
            runner.state.store(.failed, .release);
            runner.failure = err;
            record.inbox.finish(runner.context.?.turn, .failure);
            runner.saved = true;
            runner.pending_notify = true;
            if (runner.backend.joined) |joined| joined(runner.backend.context, runner);
            return err;
        };
    }
    fn commitSync(self: *Service, runner: *Runner, turn: u64) !void {
        self.store.checkpoint(runner.commit_fence.?, turn, runner.worker.?.result.messages, true) catch |err| {
            runner.persistence_failure = err;
            runner.record.?.inbox.pauseAll(.failure);
            return err;
        };
    }
    fn readyForNext(runner: *Runner) bool {
        if (runner.worker_released or !runner.has_tools) return true;
        const context = runner.context orelse return true;
        const check = if (runner.end_when_idle) runner.backend.local_released else runner.backend.ready_for_next orelse runner.backend.local_released;
        const ready = check orelse return false;
        return ready(runner.backend.context, context);
    }
    pub const NextTurnWait = enum { current_turn, saving, tools };
    pub fn nextTurnWait(runner: *Runner, record: *const lifecycle.Record) ?NextTurnWait {
        if (runner.pending_commit or runner.pending_notify) return .saving;
        if (runner.controller_busy or runner.thread != null or runner.agent.busy) return .current_turn;
        if (record.task_pending and runner.pending_task == null) return .saving;
        if (!readyForNext(runner)) return .tools;
        return null;
    }
    /// Serialized controller tick; join only after release-store. A durable
    /// store performs IO here, so use the application coordinator, not a view
    /// render/input callback, when a journal is bound.
    pub fn poll(self: *Service) !void {
        var failure: ?anyerror = null;
        for (self.runners.items) |runner| self.pollRunner(runner) catch |err| {
            // A full/conflicted/unwritable journal cannot recover on the next
            // display frame. Keep the durable work pending without a hot loop.
            switch (err) {
                error.JournalLimit, error.JournalConflict, error.NoSpaceLeft, error.DiskQuota, error.InputOutput, error.AccessDenied => runner.persistence_retry_at_ns = @import("../platform/realtime.zig").monotonicNs() + 5 * std.time.ns_per_s,
                else => {},
            }
            if (failure == null) failure = err;
        };
        if (failure) |err| return err;
    }
    fn pollRunner(self: *Service, runner: *Runner) !void {
        if (runner.persistenceRetryDelayNs() != 0) return;
        const state = runner.state.load(.acquire);
        if (runner.thread != null and state != .running) {
            runner.thread.?.join();
            runner.thread = null;
            runner.pending_commit = true;
            if (runner.backend.joined) |joined| joined(runner.backend.context, runner);
        }
        if (runner.pending_commit) {
            if (runner.capture_failed) try runner.capture();
            const context = runner.context.?;
            const record = runner.record.?;
            if (runner.worker.?.result.messages.len != 0) {
                if (self.store.persist) |persistence| if (persistence.checkpoint) |begin| {
                    if (runner.checkpoint_write == null) {
                        _ = try self.store.validate(runner.commit_fence.?);
                        _ = try identity.advance(record.content_revision);
                        runner.checkpoint_write = begin(persistence.context, .{ .kind = .checkpoint, .conversation = record.id, .agent = runner.commit_fence.?.agent, .revision = record.revision, .turn = context.turn, .messages = runner.worker.?.result.messages, .recoverable = true }) catch |err| {
                            if (err == error.WorkerBusy) return;
                            runner.persistence_failure = err;
                            record.inbox.pauseAll(.failure);
                            return err;
                        };
                    }
                    const write = runner.checkpoint_write.?;
                    if (!write.ready(write.context)) return;
                    write.finish(write.context) catch |err| {
                        write.release(write.context);
                        runner.checkpoint_write = null;
                        runner.persistence_failure = err;
                        record.inbox.pauseAll(.failure);
                        return err;
                    };
                    write.release(write.context);
                    runner.checkpoint_write = null;
                    try self.store.publishDurableCheckpoint(runner.commit_fence.?, context.turn, &runner.worker.?.result, true);
                } else {
                    try self.commitSync(runner, context.turn);
                } else try self.commitSync(runner, context.turn);
                runner.persistence_failure = null;
                if (runner.commit_fence.?.environment != context.fence.environment) record.historical_messages = record.history.messages.len;
            }
            runner.saved = true;
            runner.pending_commit = false;
            const uncertain = if (runner.worker.?.manager.tool_run) |loop| loop.uncertain else false;
            record.inbox.finish(context.turn, if (state == .stopped) .stop else if (state == .done and runner.failure == null and !uncertain) null else .failure);
            runner.agent.busy = false;
            runner.pending_notify = true;
        }
        if (runner.pending_notify) {
            if (runner.backend.completed) |completed| completed(runner.backend.context, runner) catch |err| {
                if (err == error.PresentationPending) return;
                return err;
            };
            if (runner.task_root) |root| if (runner.context) |context| {
                runner.task_outcome = if (runner.worker.?.manager.tool_run != null and runner.worker.?.manager.tool_run.?.uncertain) .outcome_unknown else if (state == .stopped) .cancelled else if (runner.failure != null) .failed else .succeeded;
                const summary = if (runner.worker) |worker| if (worker.manager.saw_done) worker.manager.finalAnswer() else "" else "";
                const queued_input = runner.end_when_idle and queuedInputs(runner.record.?);
                if (queued_input) {
                    const ready = runner.record.?.inbox.next() != null;
                    try root.state(context.task, if (ready) .settling else .human_wait, if (ready) summary else "排队输入等待继续或处理");
                } else if (!runner.end_when_idle and (context.parent_task == null or !runner.auto_end)) {
                    try root.state(context.task, runner.task_outcome, summary);
                    runner.record.?.task_pending = false;
                } else {
                    try root.state(context.task, .settling, summary);
                    if (runner.record.?.ending == null) _ = try self.store.beginEnd(runner.commit_fence.?, identity.HostOperationId.generate());
                }
            };
            runner.pending_notify = false;
            const record = runner.record.?;
            if (record.ending) |ending| {
                try self.finishEnd(runner, ending);
            }
        } else if (runner.thread == null and !runner.pending_commit and runner.record != null) {
            if (runner.record.?.ending) |ending| {
                try self.finishEnd(runner, ending);
            } else if (runner.worker_released and runner.record.?.task_pending) {
                // Unbind may already be durable while the final task fact is
                // still pending. Keep retrying the same completed End receipt.
                if (runner.record.?.last_end) |ending| try self.finishEnd(runner, ending);
            }
        }
        if (runner.end_when_idle and runner.record != null and runner.record.?.ending == null and runner.thread == null and !runner.pending_commit and !runner.pending_notify and runner.record.?.task_pending and runner.record.?.inbox.next() != null and readyForNext(runner)) {
            if (!try self.continueChildQueue(runner)) return;
        }
        if (runner.thread == null and !runner.agent.busy) self.pump(runner) catch |err| {
            runner.failure = err;
            if (runner.record) |record| record.inbox.pauseAll(.failure);
            return err;
        };
    }
    fn queuedInputs(record: *lifecycle.Record) bool {
        record.inbox.lock();
        defer record.inbox.unlock();
        for (record.inbox.entries.items) |entry| if (!entry.receipt.archived and (entry.receipt.delivery == .queued or entry.receipt.delivery == .accepted or entry.receipt.delivery == .submitting or entry.receipt.delivery == .outcome_unknown)) return true;
        return false;
    }
    fn continueChildQueue(self: *Service, runner: *Runner) !bool {
        const context = runner.context orelse return error.TurnChanged;
        if (!runner.worker_released) {
            if (runner.backend.release_worker) |release| release(runner.backend.context) catch |err| {
                if (err == error.ResourceCleanupPending) return false;
                return err;
            };
            runner.releaseWorker();
            runner.worker_released = true;
        }
        const root = runner.task_root.?;
        if (context.parent_task != null) {
            const next_task = identity.TaskId.generate();
            const ceiling: task_budget.LocalFiles = if (!self.activeFileParent(runner))
                .none
            else if (runner.observation_only or runner.task_outcome == .outcome_unknown)
                .read
            else
                .write;
            const local_files = runner.local_files.intersect(ceiling);
            try root.rollover(context.task, runner.task_outcome, .{ .root = context.root_task, .task = next_task, .parent = context.parent_task, .conversation = context.fence.conversation, .agent = runner.agent.id, .generation = try identity.advance(runner.worker_generation), .read_only = runner.observation_only, .local_files = local_files, .targets = runner.agent.targets });
            runner.local_files = local_files;
            runner.pending_task = next_task;
        } else try root.state(context.task, runner.task_outcome, "");
        runner.record.?.task_pending = false;
        return true;
    }
    fn finishEnd(self: *Service, runner: *Runner, ending: lifecycle.End) !void {
        if (runner.controller_busy or runner.thread != null or runner.pending_commit or runner.pending_notify or !runner.saved or self.store.hasBoundChildren(ending.fence.conversation)) return;
        const released = runner.worker_released or if (runner.backend.local_released) |check| if (runner.context) |context| check(runner.backend.context, context) else true else !runner.has_tools;
        if (!released) return;
        if (!runner.worker_released) {
            if (runner.backend.release_worker) |release| release(runner.backend.context) catch |err| {
                if (err == error.ResourceCleanupPending) return;
                return err;
            };
            runner.releaseWorker();
            runner.worker_released = true;
        }
        try self.store.commitEnd(ending.fence, ending.operation, .{ .worker_joined = runner.thread == null, .dispatch_closed = true, .local_released = released, .transcript_saved = runner.saved });
        // An unbound record can now be removed. Keep no executor pointer into
        // its inbox or lifecycle state after publishing the release receipt.
        if (runner.task_root) |root| if (runner.context) |context| if (context.parent_task != null or runner.end_when_idle) {
            try root.state(context.task, runner.task_outcome, "");
        };
        if (runner.record) |record| record.task_pending = false;
        runner.record = null;
        runner.context = null;
        runner.commit_fence = null;
        runner.has_tools = false;
        runner.local_files = .none;
    }
    fn cancelPendingChild(self: *Service, runner: *Runner, reason: []const u8) !void {
        const record = runner.record orelse return error.ScopeChanged;
        try runner.task_root.?.state(runner.pending_task.?, .cancelled, reason);
        record.inbox.pauseAll(.stop);
        record.task_pending = false;
        try self.endConversation(try self.store.fence(record.id), identity.HostOperationId.generate());
        runner.pending_task = null;
    }

    pub fn stop(self: *Service, ticket: input.Fence) !void {
        const record = try self.store.validate(ticket);
        const runner = self.runnerFor(ticket.agent).?;
        if (runner.agent.role == .child and runner.pending_task != null and runner.context == null) return self.cancelPendingChild(runner, "已停止");
        record.inbox.pauseAll(.stop);
        runner.stopWorker();
        if (!runner.worker_released) if (runner.backend.stop) |stop_backend| if (runner.context) |context| stop_backend(runner.backend.context, context);
        if (!runner.worker_released) if (runner.backend.supersede) |wake| if (runner.context) |context| wake(runner.backend.context, context);
        if (runner.context) |context| for (self.runners.items) |child_runner| {
            const direct_parent = child_runner.agent.parent_binding orelse continue;
            const parent_task = child_runner.parent_task orelse continue;
            if (direct_parent.conversation.eql(ticket.conversation) and parent_task.eql(context.task) and child_runner.agent.current != null) try self.stop(try self.store.fence(child_runner.agent.current.?));
        };
    }
    pub const StopChildrenResult = struct { stopped: usize = 0, failed: usize = 0 };

    pub fn stopChildren(self: *Service, parent: *Runner) StopChildrenResult {
        var result: StopChildrenResult = .{};
        const context = parent.context orelse return result;
        const root = parent.task_root orelse return result;
        if (parent.agent.role == .child) return result;

        for (self.runners.items) |child| {
            const conversation = child.agent.current orelse continue;
            const direct_parent = child.agent.parent_binding orelse continue;
            const task = child.pending_task orelse if (child.context) |active| active.task else continue;
            const parent_task = child.parent_task orelse continue;
            if (child.task_root != root or !direct_parent.conversation.eql(context.fence.conversation) or !parent_task.eql(context.task)) continue;

            root.lock();
            var unsettled = false;
            for (root.facts[0..root.count]) |fact| {
                if (fact.task.eql(task) and fact.agent.eql(child.agent.id) and !task_budget.terminal(fact.status)) {
                    unsettled = true;
                    break;
                }
            }
            root.mutex.unlock();
            if (!unsettled) continue;

            const fence = self.store.fence(conversation) catch {
                result.failed += 1;
                continue;
            };
            self.stop(fence) catch {
                result.failed += 1;
                continue;
            };
            result.stopped += 1;
        }
        return result;
    }

    pub fn resumeConversation(self: *Service, id: identity.ConversationId, agent_id: identity.AgentId, revision: u64) !input.Fence {
        const runner = self.runnerFor(agent_id) orelse return error.AgentNotFound;
        if (runner.controller_busy or runner.thread != null or runner.pending_commit or runner.pending_notify or !runner.saved) return error.ResourceCleanupPending;
        const ticket = try self.store.resumeConversation(id, agent_id, revision);
        runner.record = self.store.find(id);
        runner.context = null;
        runner.has_tools = false;
        return ticket;
    }
    pub fn forkAndUse(self: *Service, source: identity.ConversationId, revision: u64, agent_id: identity.AgentId) !input.Fence {
        const runner = self.runnerFor(agent_id) orelse return error.AgentNotFound;
        if (runner.controller_busy or runner.thread != null or runner.pending_commit or runner.pending_notify or !runner.saved) return error.ResourceCleanupPending;
        const ticket = try self.store.forkAndUse(source, revision, agent_id);
        runner.record = self.store.find(ticket.conversation);
        runner.context = null;
        runner.has_tools = false;
        return ticket;
    }
    pub fn continueQueue(self: *Service, ticket: input.Fence) !void {
        const record = try self.store.validate(ticket);
        try record.inbox.continueQueue(ticket);
        try self.pump(self.runnerFor(ticket.agent) orelse return error.AgentNotFound);
    }
    /// Answer-only recovery reuses the joined Task's ledger. It creates no
    /// input or permission, exposes no tools, and cannot replay dispatches.
    pub fn resumeAnswer(self: *Service, ticket: input.Fence) !void {
        const record = try self.store.validate(ticket);
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        if (record.ending != null or runner.controller_busy or runner.thread != null or runner.agent.busy or runner.pending_commit or runner.pending_notify) return error.ResourceCleanupPending;
        if (runner.worker == null) return error.NoToolTurnToResume;
        var context = runner.context orelse return error.NoToolTurnToResume;
        if (!context.fence.conversation.eql(ticket.conversation) or runner.worker.?.manager.tool_run == null) return error.BindingChanged;
        context.fence = ticket;
        context.owner = runner.agent.owner;
        record.inbox.lock();
        defer record.inbox.unlock();
        if (!record.inbox.admission) return error.ConversationEnding;
        try runner.task_root.?.resumeAnswer(context.task);
        record.task_pending = true;
        runner.context = context;
        runner.commit_fence = ticket;
        runner.worker.?.cancel = .{};
        runner.worker.?.result.deinit();
        runner.failure = null;
        runner.saved = false;
        runner.answer_only = true;
        runner.persistence_retry_at_ns = 0;
        runner.capture_final = false;
        runner.capture_failed = false;
        runner.stats = .{};
        record.inbox.active_turn = context.turn;
        record.inbox.closing = true;
        runner.agent.busy = true;
        runner.state.store(.running, .release);
        runner.thread = std.Thread.spawn(.{}, Runner.run, .{runner}) catch |err| {
            runner.agent.busy = false;
            runner.saved = true;
            runner.state.store(.failed, .release);
            record.inbox.active_turn = null;
            record.inbox.closing = false;
            return err;
        };
    }
    pub fn reissue(self: *Service, ticket: input.Fence, original: identity.SubmissionId, revision: u64, id: identity.SubmissionId, current_payload: provider.Message) !input.Receipt {
        const record = try self.store.validate(ticket);
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        _ = try record.inbox.reissue(ticket, original, revision, id, current_payload, .queue);
        self.pump(runner) catch |err| {
            runner.failure = err;
            record.inbox.pauseAll(.failure);
        };
        return record.inbox.receipt(id).?;
    }
    /// Resource invalidation is immediate. The stopped worker can commit only
    /// its audit history; pending old-environment inputs stay paused.
    pub fn environmentChanged(self: *Service, ticket: input.Fence) !input.Fence {
        _ = try self.store.validate(ticket);
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        const next = try self.store.environmentChanged(ticket.agent);
        runner.commit_fence = next;
        try self.stop(next);
        return next;
    }
    /// Host-confirmed session-to-group handoff preserves this Task and worker.
    /// The backend's existing authority-refresh hook rebuilds the next table.
    pub fn handoff(self: *Service, ticket: input.Fence, owner: scope.Owner) !input.Fence {
        return self.handoffImpl(ticket, owner, false);
    }
    /// Only the lifecycle controller's validated, same-Task group transaction
    /// carries its exact route choice. Manual grouping continues to revoke it.
    pub fn handoffLifecycle(self: *Service, ticket: input.Fence, owner: scope.Owner) !input.Fence {
        return self.handoffImpl(ticket, owner, true);
    }
    fn handoffImpl(self: *Service, ticket: input.Fence, owner: scope.Owner, preserve_route: bool) !input.Fence {
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        const next = try self.store.handoff(ticket, owner);
        runner.commit_fence = next;
        if (preserve_route) runner.supersedeWorkerForHandoff() else runner.supersedeWorker();
        if (!runner.worker_released) if (runner.context) |context| {
            const wake = if (preserve_route) runner.backend.supersede_handoff orelse runner.backend.supersede else runner.backend.supersede;
            if (wake) |callback| callback(runner.backend.context, context);
        };
        return next;
    }
    /// Controlled group-to-session handoff for an idle group conversation
    /// during group dissolution. Refuses to migrate while any runner work is active.
    pub fn handoffDissolve(self: *Service, ticket: input.Fence, session_id: u64) !input.Fence {
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        if (runner.thread != null or runner.agent.busy or runner.pending_commit or runner.pending_notify) return error.LifecycleBusy;
        const next = try self.store.dissolveHandoff(ticket, session_id);
        runner.commit_fence = next;
        return next;
    }
    /// Explicit queue-to-steer keeps the submission identity. Idle send-now
    /// starts the selected item, rather than silently consuming another head.
    pub fn sendNow(self: *Service, ticket: input.Fence, id: identity.SubmissionId, revision: u64) !input.Receipt {
        const record = try self.store.validate(ticket);
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        if (runner.controller_busy) return error.ResourceCleanupPending;
        const item = record.inbox.receipt(id) orelse return error.SubmissionNotFound;
        if (item.revision != revision) return error.QueueChanged;
        if (item.delivery != .queued or item.pause != null) return error.SubmissionNotReady;
        if (record.inbox.previewRoute(.steer) == .steer) {
            const turn = runner.context orelse return error.TurnChanged;
            record.inbox.beginAdmission();
            defer record.inbox.endAdmission();
            _ = try record.inbox.claim(id, revision, null, turn.turn, .steer);
            runner.supersedeWorker();
            if (!runner.worker_released) if (runner.backend.supersede) |wake| wake(runner.backend.context, turn);
        } else {
            if (nextTurnWait(runner, record) != null) return error.ResourceCleanupPending;
            try self.start(runner, record, item);
        }
        return record.inbox.receipt(id).?;
    }
    pub fn endConversation(self: *Service, ticket: input.Fence, operation: identity.HostOperationId) !void {
        const completed = self.store.beginEnd(ticket, operation) catch |err| {
            if (self.store.find(ticket.conversation)) |record| if (record.ending) |ending| if (ending.failed and ending.fence.eql(ticket)) {
                if (self.runnerFor(ticket.agent)) |runner| {
                    runner.stopWorker();
                    if (!runner.worker_released) if (runner.backend.stop) |stop_backend| if (runner.context) |context| stop_backend(runner.backend.context, context);
                    if (!runner.worker_released) if (runner.backend.supersede) |wake| if (runner.context) |context| wake(runner.backend.context, context);
                }
            };
            return err;
        };
        if (completed) return;
        const runner = self.runnerFor(ticket.agent) orelse return error.AgentNotFound;
        runner.stopWorker();
        if (!runner.worker_released) if (runner.backend.stop) |stop_backend| if (runner.context) |context| stop_backend(runner.backend.context, context);
        if (!runner.worker_released) if (runner.backend.supersede) |wake| if (runner.context) |context| wake(runner.backend.context, context);
        runner.record = self.store.find(ticket.conversation);
        var child_failure: ?anyerror = null;
        for (self.store.records.items) |record| if (record.child) |owned| {
            if (!owned.info.owning_parent_conversation.eql(ticket.conversation) or record.binding == null) continue;
            const child_ticket = try self.store.fence(record.id);
            const child_operation = if (record.ending) |ending| ending.operation else identity.HostOperationId.generate();
            self.endConversation(child_ticket, child_operation) catch |err| {
                if (child_failure == null) child_failure = err;
            };
        };
        if (child_failure) |err| return err;
        if (runner.thread == null) try self.finishEnd(runner, runner.record.?.ending.?);
    }
    /// One main-thread poll. The parent task/root stays alive; no join or wait
    /// occurs under a UI/Bridge lock. poll() owns final worker/fact settlement.
    pub fn quiesceChildren(self: *Service, parent: input.Fence, operation: identity.HostOperationId) !bool {
        try self.store.beginTransition(parent, operation);
        var failure: ?anyerror = null;
        for (self.store.records.items) |record| if (record.child) |owned| {
            if (!owned.info.owning_parent_conversation.eql(parent.conversation) or record.binding == null) continue;
            // A committed End is already being driven by poll(); do not write
            // the same request on every waiting frame. Failed saves may retry.
            if (record.ending) |pending| if (!pending.failed) continue;
            const ticket = try self.store.fence(record.id);
            const ending = if (record.ending) |pending| pending.operation else identity.HostOperationId.generate();
            self.endConversation(ticket, ending) catch |err| {
                if (failure == null) failure = err;
            };
        };
        if (failure) |err| return err;
        return !self.store.hasBoundChildren(parent.conversation);
    }
};

test "notes result delivery rechecks after waiting for model capacity and before transport" {
    const a = std.testing.allocator;
    const Fixture = struct {
        revoked: bool = false,
        revoke_during_accounting: bool,
        calls: usize = 0,

        fn wait(raw: *const anyopaque, entering: bool) void {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            if (!entering and !self.revoke_during_accounting) self.revoked = true;
        }
        fn persist(raw: *anyopaque, fact: task_budget.Fact) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.revoke_during_accounting and fact.counters.pending_requests != 0) self.revoked = true;
        }
        fn poll(_: *const anyopaque) bool {
            return false;
        }
        fn verify(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.revoked) return error.Unavailable;
        }
        fn release(_: *anyopaque, _: std.mem.Allocator) void {}
        fn sink(_: *anyopaque, _: provider.Delta) void {}
        fn chat(raw: *anyopaque, request: provider.ChatRequest, _: *const fn (*anyopaque, provider.Delta) void, _: *anyopaque) !provider.ChatStats {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try std.testing.expectEqualStrings(tools.Loop.revoked_result_body, request.messages[1].content);
            return .{};
        }
        fn models(_: *anyopaque, alloc: std.mem.Allocator) ![]provider.ModelInfo {
            return alloc.alloc(provider.ModelInfo, 0);
        }
    };
    const Case = struct { detached: bool, revoke_during_accounting: bool };
    for ([_]Case{
        .{ .detached = false, .revoke_during_accounting = false },
        .{ .detached = true, .revoke_during_accounting = false },
        .{ .detached = false, .revoke_during_accounting = true },
        .{ .detached = true, .revoke_during_accounting = true },
    }) |case| {
        var fixture: Fixture = .{ .revoke_during_accounting = case.revoke_during_accounting };
        const task = identity.TaskId.generate();
        const agent = identity.AgentId.generate();
        const conversation = identity.ConversationId.generate();
        const owner: scope.Owner = .{ .session = 1 };
        const context: Context = .{ .fence = .{ .agent = agent, .conversation = conversation, .binding = 1, .environment = 1 }, .task = task, .root_task = task, .turn = 1, .owner = owner };
        var root = task_budget.Root.init(a);
        defer root.deinit();
        root.persist = .{ .context = &fixture, .write = Fixture.persist };
        try root.add(.{ .root = task, .task = task, .agent = agent, .conversation = conversation, .generation = 1 });
        var slots: task_budget.Slots = .{};
        var manager = Manager.init(a);
        defer manager.deinit();
        const loop = try a.create(tools.Loop);
        loop.* = tools.Loop.init(a, .{ .owner = owner, .members = .{} }, 1, .{ .context_window = 8192 });
        manager.tool_run = loop;
        var cancel: provider.CancelToken = .{ .source = .{ .context = &fixture, .poll = Fixture.poll, .resource_wait = Fixture.wait } };
        const prior = [_]provider.Message{
            .{ .role = .assistant, .content = "", .tool_calls = &.{.{ .id = "read", .name = "host__notes_uread", .arguments = "{}" }} },
            .{ .role = .tool, .content = "authorized at read time", .tool_call_id = "read" },
        };
        try loop.start(.{ .model = "fixture", .system = "", .messages = &prior, .cancel = &cancel });
        try loop.records.append(loop.arena.allocator(), .{
            .key = .{ .owner = owner, .turn_id = 1, .call_id = "read" },
            .name = "host__notes_uread",
            .arguments = "{}",
            .arguments_hash = @splat(0),
            .host_result = .{
                .status = .succeeded,
                .receipt = .{ .conversation_id = conversation, .task_id = task, .operation_id = 1, .binding_revision = 1 },
                .delivery_check = .{ .context = &fixture, .verify = Fixture.verify, .release = Fixture.release },
            },
        });
        var request = loop.frozenNextRequest();
        if (case.detached) request.messages = &prior;
        var projection: Runner.Projection = .{ .allocator = a, .original = .{ .ctx = &fixture, .chat = Fixture.chat, .models = Fixture.models }, .manager = &manager, .context = context, .historical_messages = 0, .root = &root, .slots = &slots };
        if (case.detached) {
            try std.testing.expectError(error.ToolResultRevoked, Runner.Projection.chat(&projection, request, Fixture.sink, &fixture));
            try std.testing.expectEqual(@as(usize, 0), fixture.calls);
        } else {
            _ = try Runner.Projection.chat(&projection, request, Fixture.sink, &fixture);
            try std.testing.expectEqual(@as(usize, 1), fixture.calls);
        }
        try std.testing.expect(loop.records.items[0].host_result == null);
        try std.testing.expectEqual(@as(u64, 0), root.counters.pending_requests);
    }
}

test "workspace reference restored history cannot replay without a fresh lease" {
    const Probe = struct {
        calls: usize = 0,
        fn models(_: *anyopaque, _: std.mem.Allocator) ![]provider.ModelInfo {
            return error.UnexpectedProviderCall;
        }
        fn chat(raw: *anyopaque, _: provider.ChatRequest, _: *const fn (*anyopaque, provider.Delta) void, _: *anyopaque) !provider.ChatStats {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedProviderCall;
        }
        fn sink(_: *anyopaque, _: provider.Delta) void {}
    };
    var fixture: Probe = .{};
    const marked = provider.Message{ .role = .user, .content = "@file: docs/guide.txt", .workspace_reselect_required = true };
    const reply = provider.Message{ .role = .assistant, .content = "A previous answer." };
    try std.testing.expectEqual(@as(?usize, 0), Runner.workspaceMessage(&.{ marked, reply }));
    try std.testing.expectEqual(@as(?usize, null), Runner.workspaceMessage(&.{ marked, reply, .{ .role = .user, .content = "new unrelated question" } }));
    var projection: Runner.Projection = undefined;
    projection.workspace = null;
    projection.original = .{ .ctx = &fixture, .chat = Probe.chat, .models = Probe.models };
    const journal = @import("session_journal.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stored = try journal.Journal.encode(a, &.{ marked, reply });
    const serialized = try std.json.Stringify.valueAlloc(a, stored, .{});
    try std.testing.expect(std.mem.indexOf(u8, serialized, "workspace_reselect_required") != null);
    var refs: std.ArrayList(@import("image_attachments.zig").ContentRef) = .empty;
    const parsed = try std.json.parseFromSliceLeaky([]journal.Message, a, serialized, .{});
    const restored = try journal.Journal.decode(a, a, parsed, &refs);
    // A restored answer or reconnect reaches this guard before acquiring
    // provider quota, opening a connection, or projecting any message.
    try std.testing.expectError(error.WorkspaceFileReselectRequired, Runner.Projection.chat(&projection, .{ .model = "fixture", .system = "", .messages = restored }, Probe.sink, &fixture));
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}
