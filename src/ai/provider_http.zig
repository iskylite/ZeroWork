const std = @import("std");
const provider = @import("provider.zig");
const provider_config = @import("provider_config.zig");
const registry = @import("registry.zig");

/// Bounded, credential-free provider failure shared by tests and chat UI.
pub const Diagnostic = struct {
    status: u16 = 0,
    message: [1024]u8 = @splat(0),
    len: usize = 0,
    pub fn capture(self: *Diagnostic, status: u16, body: []const u8, key: ?[]const u8) void {
        self.* = .{ .status = status };
        const text = std.mem.trim(u8, body, " \t\r\n");
        var html: HtmlGuard = .{};
        if (html.feed(text)) return;
        const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, text, .{}) catch {
            self.captureMessage(status, text, key);
            return;
        };
        defer parsed.deinit();
        // Keep the original structured error when it carries codes or extra
        // details. Extracting only message would discard useful diagnostics.
        const problem = if (parsed.value == .object) parsed.value.object.get("error") orelse parsed.value else parsed.value;
        if (problem == .string and (parsed.value != .object or parsed.value.object.count() == 1))
            return self.captureMessage(status, problem.string, key);
        if (problem == .object and problem.object.count() == 1) {
            if (problem.object.get("message")) |message| {
                if (message == .string) {
                    // Top-level metadata may also contain a status or code.
                    if (parsed.value == .object and parsed.value.object.count() == 1)
                        return self.captureMessage(status, message.string, key);
                }
            }
        }
        self.captureMessage(status, text, key);
    }
    pub fn captureMessage(self: *Diagnostic, status: u16, message: []const u8, key: ?[]const u8) void {
        self.* = .{ .status = status };
        // Redact reflected credentials without hiding the surrounding error.
        var offset: usize = 0;
        while (offset < message.len and self.len < self.message.len) {
            if (key) |secret| if (secret.len != 0 and std.mem.startsWith(u8, message[offset..], secret)) {
                const replacement = "[已隐藏]";
                if (replacement.len > self.message.len - self.len) break;
                @memcpy(self.message[self.len..][0..replacement.len], replacement);
                self.len += replacement.len;
                offset += secret.len;
                continue;
            };
            const byte = message[offset];
            offset += 1;
            if (byte >= 32 or byte == '\n' or byte == '\t') {
                self.message[self.len] = byte;
                self.len += 1;
            }
        }
        while (self.len > 0 and !std.unicode.utf8ValidateSlice(self.message[0..self.len])) self.len -= 1;
    }
    pub fn captureRedirect(self: *Diagnostic, status: u16, location: ?[]const u8, key: ?[]const u8) void {
        self.* = .{ .status = status };
        const raw = location orelse return;
        const target = raw[0 .. std.mem.indexOfAny(u8, raw, "?#") orelse raw.len];
        const uri = std.Uri.parse(target) catch (std.Uri.parseAfterScheme("", target) catch return);
        if (uri.user != null or uri.password != null) return;
        self.captureMessage(status, target, key);
    }
    pub fn format(self: *const Diagnostic, buffer: []u8, err: anyerror) []const u8 {
        const summary: []const u8 = if (err == error.HtmlResponse) "该地址返回网页，请检查 HTTPS 和 API Base URL（如 /v1）" else if (err == error.InvalidModelResponse) "未收到完整有效的模型对话响应" else switch (self.status) {
            300...399 => "接口发生重定向，请检查 HTTPS 和 API 路径",
            400, 422 => "服务端拒绝请求参数",
            401 => "鉴权失败，请检查 API Key",
            403 => "当前凭据无访问权限",
            404 => "接口或模型不存在",
            408, 504 => "服务端请求超时",
            429 => "请求被限流，请稍后重试",
            500...503, 505...599 => "模型服务暂不可用",
            else => "请求失败",
        };
        return if (self.status != 0) std.fmt.bufPrint(buffer, "HTTP {d} · {s}{s}{s}", .{ self.status, summary, if (self.len > 0) "\n" else "", self.message[0..self.len] }) catch @errorName(err) else if (self.len > 0) std.fmt.bufPrint(buffer, "请求失败 · {s}\n{s}", .{ @errorName(err), self.message[0..self.len] }) catch @errorName(err) else if (err == error.Timeout) "请求超时 · 模型长时间未返回新内容" else if (err == error.HtmlResponse or err == error.InvalidModelResponse) summary else std.fmt.bufPrint(buffer, "请求失败 · {s}", .{@errorName(err)}) catch @errorName(err);
    }
};

pub const AuthStyle = enum { bearer, anthropic_key, none };
pub const RequestPlan = struct {
    method: std.http.Method = .POST,
    endpoint: []const u8,
    content_type: []const u8 = "application/json",
    accept: []const u8 = "text/event-stream",
    auth_style: AuthStyle,
    api_key: ?[]const u8 = null,
    timeout_ms: u32 = 60_000,
    idle_timeout_ms: ?u32 = null,
    cancel: ?*provider.CancelToken = null,
    workspace_body_gate: ?provider.WorkspaceBodyGate = null,
};

pub fn isWorkspaceFixture(config: provider_config.ProviderConfig) bool {
    if (config.kind != .openai_compat or config.auth != .none or config.credential_ref != null or !isLoopbackHttp(config.endpoint)) return false;
    const uri = std.Uri.parse(config.endpoint) catch return false;
    const host = uri.host orelse return false;
    const value = switch (host) {
        .raw, .percent_encoded => |name| name,
    };
    return uri.port != null and std.mem.eql(u8, value, "127.0.0.1");
}

test "workspace reference transport is limited to a numeric keyless local fixture" {
    const make = struct {
        fn config(endpoint: []const u8) provider_config.ProviderConfig {
            return .{ .kind = .openai_compat, .endpoint = endpoint, .model = "fixture", .auth = .none };
        }
    };
    try std.testing.expect(isWorkspaceFixture(make.config("http://127.0.0.1:12345/v1")));
    for ([_][]const u8{ "http://localhost:12345", "http://127.0.0.1", "https://127.0.0.1:12345", "http://127.0.0.1:12345/#remote", "http://a@127.0.0.1:12345", "http://127.0.0.1.example.invalid:12345" }) |endpoint| {
        try std.testing.expect(!isWorkspaceFixture(make.config(endpoint)));
    }
    var authenticated = make.config("http://127.0.0.1:12345/v1");
    authenticated.auth = .{ .bearer_memory = "fake-key" };
    try std.testing.expect(!isWorkspaceFixture(authenticated));
}

pub fn validateEndpoint(config: provider_config.ProviderConfig) !void {
    try config.validate();
    if (!std.mem.startsWith(u8, config.endpoint, "https://") and !isLoopbackHttp(config.endpoint)) return error.InsecureEndpoint;
}

pub fn plan(config: provider_config.ProviderConfig) !RequestPlan {
    if (config.credential_ref != null) return error.MissingApiKey;
    try validateEndpoint(config);
    var result: RequestPlan = switch (config.auth) {
        .anthropic_memory => |key| .{ .endpoint = config.endpoint, .auth_style = .anthropic_key, .api_key = key },
        .bearer_memory => |key| .{ .endpoint = config.endpoint, .auth_style = .bearer, .api_key = key },
        .none => .{ .endpoint = config.endpoint, .auth_style = .none },
    };
    if (config.kind == .ollama) result.accept = "application/x-ndjson";
    return result;
}

/// Parse the authority rather than accepting localhost.evil or 127.0.0.10 prefixes.
pub fn isLoopbackHttp(endpoint: []const u8) bool {
    const uri = std.Uri.parse(endpoint) catch return false;
    if (!std.mem.eql(u8, uri.scheme, "http") or uri.user != null or uri.password != null or uri.fragment != null) return false;
    const host = uri.host orelse return false;
    const value = switch (host) {
        .raw => |v| v,
        .percent_encoded => |v| v,
    };
    return std.mem.eql(u8, value, "localhost") or std.mem.eql(u8, value, "127.0.0.1") or std.mem.eql(u8, value, "[::1]") or std.mem.eql(u8, value, "::1");
}

pub const chatEndpoint = @import("provider_endpoint.zig").chatEndpoint;
pub const modelsEndpoint = @import("provider_endpoint.zig").modelsEndpoint;

/// Inspect only the response prefix, including across arbitrarily split chunks.
pub const HtmlGuard = struct {
    prefix: [256]u8 = undefined,
    len: usize = 0,
    pub fn feed(self: *HtmlGuard, bytes: []const u8) bool {
        const n = @min(bytes.len, self.prefix.len - self.len);
        @memcpy(self.prefix[self.len..][0..n], bytes[0..n]);
        self.len += n;
        var start: []const u8 = self.prefix[0..self.len];
        if (std.mem.startsWith(u8, start, "\xef\xbb\xbf")) start = start[3..];
        start = std.mem.trimStart(u8, start, " \t\r\n");
        return std.ascii.startsWithIgnoreCase(start, "<!doctype html") or std.ascii.startsWithIgnoreCase(start, "<html");
    }
};

test "chat endpoint supports base URLs and preserves explicit protocol endpoints" {
    const a = std.testing.allocator;
    for ([_][2][]const u8{ .{ "https://gateway.test", "https://gateway.test/v1/chat/completions" }, .{ "https://gateway.test/v1/", "https://gateway.test/v1/chat/completions" }, .{ "https://gateway.test/custom/chat?x=1", "https://gateway.test/custom/chat/chat/completions?x=1" } }) |pair| {
        const actual = try chatEndpoint(a, .openai_compat, pair[0]);
        defer a.free(actual);
        try std.testing.expectEqualStrings(pair[1], actual);
    }
}

test "provider endpoints share gateway prefixes queries and protocol suffixes" {
    const a = std.testing.allocator;
    for ([_]struct { kind: registry.Kind = .openai_compat, input: []const u8, chat: []const u8, models: []const u8 }{
        .{ .input = "https://gateway.test/", .chat = "https://gateway.test/v1/chat/completions", .models = "https://gateway.test/v1/models" },
        .{ .input = "https://api.scnet.cn/api/gw", .chat = "https://api.scnet.cn/api/gw/chat/completions", .models = "https://api.scnet.cn/api/gw/models" },
        .{ .input = "https://api.scnet.cn/api/gw/", .chat = "https://api.scnet.cn/api/gw/chat/completions", .models = "https://api.scnet.cn/api/gw/models" },
        .{ .input = "https://api.scnet.cn/api/gw/?x=1", .chat = "https://api.scnet.cn/api/gw/chat/completions?x=1", .models = "https://api.scnet.cn/api/gw/models?x=1" },
        .{ .input = "https://api.scnet.cn/api/gw/chat/completions?x=1", .chat = "https://api.scnet.cn/api/gw/chat/completions?x=1", .models = "https://api.scnet.cn/api/gw/models?x=1" },
        .{ .input = "https://api.scnet.cn/api/gw/v1", .chat = "https://api.scnet.cn/api/gw/v1/chat/completions", .models = "https://api.scnet.cn/api/gw/v1/models" },
        .{ .input = "https://gateway.test/api/gw/v1/?x=1", .chat = "https://gateway.test/api/gw/v1/chat/completions?x=1", .models = "https://gateway.test/api/gw/v1/models?x=1" },
        .{ .input = "https://gateway.test/api/gw/v1/chat/completions?x=1", .chat = "https://gateway.test/api/gw/v1/chat/completions?x=1", .models = "https://gateway.test/api/gw/v1/models?x=1" },
        .{ .input = "https://gateway.test/api/gw", .chat = "https://gateway.test/api/gw/chat/completions", .models = "https://gateway.test/api/gw/models" },
        .{ .input = "https://gateway.test/custom/chat?x=1", .chat = "https://gateway.test/custom/chat/chat/completions?x=1", .models = "https://gateway.test/custom/chat/models?x=1" },
        .{ .input = "https://gateway.test/tenant/proxy/", .chat = "https://gateway.test/tenant/proxy/chat/completions", .models = "https://gateway.test/tenant/proxy/models" },
        .{ .input = "https://gateway.test/tenant/proxy/chat/completions/?next=/v1/messages", .chat = "https://gateway.test/tenant/proxy/chat/completions?next=/v1/messages", .models = "https://gateway.test/tenant/proxy/models?next=/v1/messages" },
        .{ .input = "https://gateway.test/chat/completions", .chat = "https://gateway.test/chat/completions", .models = "https://gateway.test/models" },
        .{ .input = "https://gateway.test/chat/completions-extra?next=/chat/completions", .chat = "https://gateway.test/chat/completions-extra/chat/completions?next=/chat/completions", .models = "https://gateway.test/chat/completions-extra/models?next=/chat/completions" },
        .{ .kind = .anthropic, .input = "https://gateway.test/", .chat = "https://gateway.test/v1/messages", .models = "https://gateway.test/v1/models" },
        .{ .kind = .anthropic, .input = "https://gateway.test/tenant/anthropic/?x=1", .chat = "https://gateway.test/tenant/anthropic/v1/messages?x=1", .models = "https://gateway.test/tenant/anthropic/v1/models?x=1" },
        .{ .kind = .anthropic, .input = "https://gateway.test/proxy/v1/", .chat = "https://gateway.test/proxy/v1/messages", .models = "https://gateway.test/proxy/v1/models" },
        .{ .kind = .anthropic, .input = "https://gateway.test/proxy/v1/messages", .chat = "https://gateway.test/proxy/v1/messages", .models = "https://gateway.test/proxy/v1/models" },
        .{ .kind = .anthropic, .input = "https://gateway.test/custom/messages/?x=1", .chat = "https://gateway.test/custom/messages?x=1", .models = "https://gateway.test/custom/models?x=1" },
        .{ .kind = .anthropic, .input = "https://gateway.test/proxy/messages-extra", .chat = "https://gateway.test/proxy/messages-extra/v1/messages", .models = "https://gateway.test/proxy/messages-extra/v1/models" },
        .{ .kind = .ollama, .input = "http://localhost:11434/", .chat = "http://localhost:11434/api/chat", .models = "http://localhost:11434/api/tags" },
        .{ .kind = .ollama, .input = "http://localhost:11434/tenant/proxy/?x=1", .chat = "http://localhost:11434/tenant/proxy/api/chat?x=1", .models = "http://localhost:11434/tenant/proxy/api/tags?x=1" },
        .{ .kind = .ollama, .input = "http://localhost:11434/proxy/api/", .chat = "http://localhost:11434/proxy/api/chat", .models = "http://localhost:11434/proxy/api/tags" },
        .{ .kind = .ollama, .input = "http://localhost:11434/proxy/api/chat", .chat = "http://localhost:11434/proxy/api/chat", .models = "http://localhost:11434/proxy/api/tags" },
        .{ .kind = .ollama, .input = "http://localhost:11434/custom/chat/?x=1", .chat = "http://localhost:11434/custom/chat?x=1", .models = "http://localhost:11434/custom/tags?x=1" },
        .{ .kind = .ollama, .input = "http://localhost:11434/proxy/chat-extra", .chat = "http://localhost:11434/proxy/chat-extra/api/chat", .models = "http://localhost:11434/proxy/chat-extra/api/tags" },
    }) |item| {
        const chat = try chatEndpoint(a, item.kind, item.input);
        defer a.free(chat);
        const models = try modelsEndpoint(a, item.kind, item.input);
        defer a.free(models);
        try std.testing.expectEqualStrings(item.chat, chat);
        try std.testing.expectEqualStrings(item.models, models);
        const repeated_chat = try chatEndpoint(a, item.kind, chat);
        defer a.free(repeated_chat);
        const models_from_chat = try modelsEndpoint(a, item.kind, chat);
        defer a.free(models_from_chat);
        const repeated_models = try modelsEndpoint(a, item.kind, models);
        defer a.free(repeated_models);
        try std.testing.expectEqualStrings(item.chat, repeated_chat);
        try std.testing.expectEqualStrings(item.models, models_from_chat);
        try std.testing.expectEqualStrings(item.models, repeated_models);
    }
}

test "provider diagnostics explain redirects HTML and invalid chat without leaking credentials" {
    var d: Diagnostic = .{};
    var buffer: [1400]u8 = undefined;
    d.captureRedirect(301, "https://gateway.test/api/gw/?api_key=secret#secret", "secret");
    try std.testing.expectEqualStrings("https://gateway.test/api/gw/", d.message[0..d.len]);
    try std.testing.expect(std.mem.indexOf(u8, d.format(&buffer, error.EndpointRedirect), "接口发生重定向") != null);
    d.captureRedirect(302, "https://user:password@gateway.test/", "secret");
    try std.testing.expectEqual(@as(usize, 0), d.len);
    d.captureRedirect(302, "https://gateway.test/secret", "secret");
    try std.testing.expectEqualStrings("https://gateway.test/[已隐藏]", d.message[0..d.len]);
    d.captureMessage(200, "", null);
    try std.testing.expect(std.mem.indexOf(u8, d.format(&buffer, error.HtmlResponse), "返回网页") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.format(&buffer, error.InvalidModelResponse), "完整有效") != null);
}

test "HTML response detection handles split prefixes BOM whitespace and case" {
    for ([_][]const u8{ "<!DOCTYPE html><html>", "\xef\xbb\xbf \r\n<HtMl>", " \n<html lang=\"zh\">" }) |body| {
        var guard: HtmlGuard = .{};
        var detected = false;
        for (body) |byte| detected = guard.feed(&.{byte}) or detected;
        try std.testing.expect(detected);
    }
    var guard: HtmlGuard = .{};
    try std.testing.expect(!guard.feed("data: {\"choices\":[{\"delta\":{\"content\":\"<html>\"}}]}\n\n"));
}
test "provider diagnostic shows structured failures without credentials" {
    var diagnostic: Diagnostic = .{};
    diagnostic.capture(400, "{\"error\":{\"message\":\"unsupported model\"}}", "key");
    var buffer: [1400]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.format(&buffer, error.ProviderFailure), "HTTP 400") != null);
    try std.testing.expectEqualStrings("unsupported model", diagnostic.message[0..diagnostic.len]);
    diagnostic.capture(401, "{\"error\":{\"message\":\"invalid key secret-value\"}}", "secret-value");
    try std.testing.expectEqualStrings("invalid key [已隐藏]", diagnostic.message[0..diagnostic.len]);
}

pub const ResponseKind = enum { success, retryable, provider_error, malformed };
pub const Response = struct { status: u16, kind: ResponseKind, retry_after_ms: ?u32 = null };
/// The complete encoded JSON body, for every adapter. A legitimate 64 KiB
/// local text or tool result may expand sixfold when JSON-escaped. This wire
/// ceiling is separate from the model's context/token budget.
pub const max_request_bytes: usize = 64 * 1024 * 1024;
pub const max_text_request_bytes: usize = max_request_bytes;
pub const max_tool_request_bytes: usize = max_request_bytes;

pub fn parseRetryAfter(value: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, value, " \t");
    const seconds = std.fmt.parseInt(u32, trimmed, 10) catch return null;
    return std.math.mul(u32, seconds, 1000) catch std.math.maxInt(u32);
}

pub fn response(status: u16, retry_after_ms: ?u32) Response {
    const kind: ResponseKind = switch (status) {
        200...299 => .success,
        408, 425, 429, 500...599 => .retryable,
        400...407, 409...424, 426...428, 430...499 => .provider_error,
        else => .malformed,
    };
    return .{ .status = status, .kind = kind, .retry_after_ms = retry_after_ms };
}

/// Allocation-free preflight of the exact serializer. The host calls this
/// before accepting a frozen submission/consuming its draft attachments.
pub fn requestBodySize(kind: registry.Kind, request: provider.ChatRequest, context_window: u32) !usize {
    if (request.thinking != null and (request.reasoning_wire == .none or (kind != .openai_compat and kind != .ollama and request.reasoning_wire != .anthropic_adaptive))) return error.UnsupportedThinking;
    if (kind != .openai_compat and !request.native_effort and request.effort != null) return error.UnsupportedEffort;
    _ = try @import("image_budget.zig").validate(request);
    const image_fields = hasImages(request);
    if (image_fields and kind != .openai_compat and !request.tool_images) return error.UnsupportedImageProtocol;
    const tool_fields = hasToolFields(request);
    if (tool_fields) try validateToolMessages(request);
    var buffer: [128]u8 = undefined;
    var counter: BodyCounter = .{ .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = BodyCounter.drain } } };
    writeRequestBody(&counter.writer, kind, request, context_window) catch |err| {
        if (err == error.WriteFailed) return if (tool_fields) error.ToolRequestTooLarge else error.RequestTooLarge;
        return err;
    };
    if (counter.writer.end > max_request_bytes - counter.count) return if (tool_fields) error.ToolRequestTooLarge else error.RequestTooLarge;
    const size = counter.count + counter.writer.end;
    if (!image_fields and size > max_text_request_bytes) return if (tool_fields) error.ToolRequestTooLarge else error.RequestTooLarge;
    return size;
}

pub fn requestBody(allocator: std.mem.Allocator, kind: registry.Kind, request: provider.ChatRequest, context_window: u32) ![]u8 {
    if (request.thinking != null and (request.reasoning_wire == .none or (kind != .openai_compat and kind != .ollama and request.reasoning_wire != .anthropic_adaptive))) return error.UnsupportedThinking;
    if (kind != .openai_compat and !request.native_effort and request.effort != null) return error.UnsupportedEffort;
    _ = try @import("image_budget.zig").validate(request);
    const image_fields = hasImages(request);
    if (image_fields and kind != .openai_compat and !request.tool_images) return error.UnsupportedImageProtocol;
    const tool_fields = hasToolFields(request);
    if (tool_fields) try validateToolMessages(request);
    const limit: usize = if (image_fields) max_request_bytes else max_text_request_bytes;
    var buffer: [4096]u8 = undefined;
    var sink: BoundedListWriter = .{
        .allocator = allocator,
        .limit = limit,
        .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = BoundedListWriter.drain } },
    };
    errdefer sink.list.deinit(allocator);
    writeRequestBody(&sink.writer, kind, request, context_window) catch |err| {
        if (err == error.WriteFailed) {
            if (sink.oom) return error.OutOfMemory;
            return if (tool_fields) error.ToolRequestTooLarge else error.RequestTooLarge;
        }
        return err;
    };
    if (sink.writer.end > limit - sink.list.items.len) return if (tool_fields) error.ToolRequestTooLarge else error.RequestTooLarge;
    try sink.list.appendSlice(allocator, sink.writer.buffered());
    const body = try sink.list.toOwnedSlice(allocator);
    @import("tool_trace.zig").wire(body);
    return body;
}

const BoundedListWriter = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,
    limit: usize,
    oom: bool = false,
    writer: std.Io.Writer,

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedListWriter = @alignCast(@fieldParentPtr("writer", writer));
        var incoming = std.math.mul(usize, data[data.len - 1].len, splat) catch return error.WriteFailed;
        for (data[0 .. data.len - 1]) |part| incoming = std.math.add(usize, incoming, part.len) catch return error.WriteFailed;
        const total_add = std.math.add(usize, writer.end, incoming) catch return error.WriteFailed;
        if (total_add > self.limit - self.list.items.len) return error.WriteFailed;
        self.list.ensureUnusedCapacity(self.allocator, total_add) catch {
            self.oom = true;
            return error.WriteFailed;
        };
        if (writer.end > 0) {
            self.list.appendSliceAssumeCapacity(writer.buffer[0..writer.end]);
            writer.end = 0;
        }
        for (data[0 .. data.len - 1]) |part| self.list.appendSliceAssumeCapacity(part);
        const last = data[data.len - 1];
        if (last.len > 0) {
            for (0..splat) |_| self.list.appendSliceAssumeCapacity(last);
        }
        return incoming;
    }
};

const BodyCounter = struct {
    writer: std.Io.Writer,
    count: usize = 0,

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BodyCounter = @alignCast(@fieldParentPtr("writer", writer));
        var size = std.math.mul(usize, data[data.len - 1].len, splat) catch return error.WriteFailed;
        for (data[0 .. data.len - 1]) |part| size = std.math.add(usize, size, part.len) catch return error.WriteFailed;
        const with_buffer = std.math.add(usize, writer.end, size) catch return error.WriteFailed;
        if (with_buffer > max_request_bytes - self.count) return error.WriteFailed;
        self.count += with_buffer;
        writer.end = 0;
        return size;
    }
};

fn outputLimit(request: provider.ChatRequest, window: u32) !u32 {
    const input = try @import("local_text_request.zig").inputTokens(request);
    const available: u32 = @intCast(@max(@as(usize, window) -| input, 1));
    return if (request.max_output == 0) available else @min(request.max_output, available);
}

fn usesMaxCompletionTokens(model: []const u8) bool {
    const bare = if (std.mem.lastIndexOfScalar(u8, model, '/')) |slash| model[slash + 1 ..] else model;
    return std.ascii.startsWithIgnoreCase(bare, "o1") or
        std.ascii.startsWithIgnoreCase(bare, "o3") or
        std.ascii.startsWithIgnoreCase(bare, "o4") or
        std.ascii.startsWithIgnoreCase(bare, "gpt-5");
}

fn writeRequestBody(fw: *std.Io.Writer, kind: registry.Kind, request: provider.ChatRequest, context_window: u32) !void {
    if (kind != .openai_compat) return writeNativeRequestBody(fw, kind, request, context_window);
    const max_tokens = if (request.max_output == 0) 0 else try outputLimit(request, context_window);
    try fw.writeAll("{\"model\":\"");
    try writeJsonString(fw, request.model);
    try fw.writeAll("\",\"messages\":[");
    var message_index: usize = 0;
    if (kind == .openai_compat and request.system.len != 0) {
        try fw.writeAll("{\"role\":\"system\",\"content\":\"");
        try writeJsonString(fw, request.system);
        try fw.writeAll("\"}");
        message_index = 1;
    }
    for (request.messages, 0..) |message, source_index| {
        if (message_index != 0) try fw.writeByte(',');
        try fw.writeAll("{\"role\":\"");
        try writeJsonString(fw, @tagName(message.role));
        try fw.writeAll("\",\"content\":");
        if (message.images.len == 0 or message.role == .tool) {
            try fw.writeByte('"');
            try writeJsonString(fw, message.content);
            try fw.writeByte('"');
        } else {
            try fw.writeAll("[{\"type\":\"text\",\"text\":\"");
            try writeJsonString(fw, message.content);
            try fw.writeAll("\"}");
            for (message.images) |reference| {
                const image = reference.content() orelse return error.EmptyAttachmentResult;
                try fw.print(",{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:{s};base64,", .{image.mime.name()});
                try writeBase64(fw, image.bytes);
                try fw.writeAll("\",\"detail\":\"high\"}}");
            }
            try fw.writeByte(']');
        }
        if (message.role == .assistant and message.thinking.len != 0 and message.tool_calls.len != 0) {
            try fw.writeAll(",\"reasoning_content\":\"");
            try writeJsonString(fw, message.thinking);
            try fw.writeByte('"');
        }
        if (message.tool_call_id) |id| {
            try fw.writeAll(",\"tool_call_id\":\"");
            try writeJsonString(fw, id);
            try fw.writeByte('"');
        }
        if (message.tool_calls.len != 0) {
            try fw.writeAll(",\"tool_calls\":[");
            for (message.tool_calls, 0..) |call, index| {
                if (index != 0) try fw.writeByte(',');
                try fw.writeAll("{\"id\":\"");
                try writeJsonString(fw, call.id);
                try fw.writeAll("\",\"type\":\"function\",\"function\":{\"name\":\"");
                try writeWireToolName(fw, call.name);
                try fw.writeAll("\",\"arguments\":\"");
                try writeJsonString(fw, call.arguments);
                try fw.writeAll("\"}}");
            }
            try fw.writeByte(']');
        }
        try fw.writeByte('}');
        message_index += 1;
        // Tool results remain correlated by call ID. Image observations use the
        // provider's native user image blocks, never base64 inside result text.
        if (message.role == .tool and (source_index + 1 == request.messages.len or request.messages[source_index + 1].role != .tool)) {
            var observation_start = source_index;
            while (observation_start > 0 and request.messages[observation_start - 1].role == .tool) observation_start -= 1;
            for (request.messages[observation_start .. source_index + 1]) |observed| {
                if (observed.images.len == 0) continue;
                try fw.writeAll(",{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"Image observation from tool result ");
                try writeJsonString(fw, observed.tool_call_id.?);
                try fw.writeAll("\"}");
                for (observed.images) |reference| {
                    const image = reference.content() orelse return error.EmptyAttachmentResult;
                    try fw.print(",{{\"type\":\"image_url\",\"image_url\":{{\"url\":\"data:{s};base64,", .{image.mime.name()});
                    try writeBase64(fw, image.bytes);
                    try fw.writeAll("\",\"detail\":\"high\"}}");
                }
                try fw.writeAll("]}");
                message_index += 1;
            }
        }
    }
    try fw.writeByte(']');
    if (max_tokens != 0) {
        if (usesMaxCompletionTokens(request.model)) {
            try fw.print(",\"max_completion_tokens\":{d}", .{max_tokens});
        } else {
            try fw.print(",\"max_tokens\":{d}", .{max_tokens});
        }
    }
    try fw.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true}");
    if (systemAllowed(kind)) {
        try fw.writeAll(",\"system\":\"");
        try writeJsonString(fw, request.system);
        try fw.writeByte('"');
    }
    if (request.reasoning_wire == .openrouter and (request.effort != null or request.thinking != null)) {
        try fw.writeAll(",\"reasoning\":{");
        if (request.effort) |effort| {
            try fw.print("\"effort\":\"{s}\"", .{@tagName(effort)});
        }
        if (request.thinking) |enabled| {
            if (request.effort != null) try fw.writeByte(',');
            try fw.print("\"enabled\":{s}", .{if (enabled) "true" else "false"});
        }
        try fw.writeByte('}');
    } else {
        if (request.effort) |effort| try fw.print(",\"reasoning_effort\":\"{s}\"", .{@tagName(effort)});
        if (request.thinking) |enabled| switch (request.reasoning_wire) {
            .thinking_type => try fw.print(",\"thinking\":{{\"type\":\"{s}\"}}", .{if (enabled) "enabled" else "disabled"}),
            else => return error.UnsupportedThinking,
        };
    }
    if (request.tools.len != 0) {
        try fw.writeAll(",\"tools\":[");
        for (request.tools, 0..) |definition, index| {
            if (index != 0) try fw.writeByte(',');
            try writeToolDefinition(fw, definition, kind);
        }
        try fw.writeByte(']');
    }
    try fw.writeByte('}');
}

/// Anthropic and Ollama share the host transcript, never their wire envelopes.
fn writeNativeRequestBody(writer: *std.Io.Writer, kind: registry.Kind, request: provider.ChatRequest, context_window: u32) !void {
    try writer.writeAll("{\"model\":\"");
    try writeJsonString(writer, request.model);
    try writer.writeAll("\",\"stream\":true,");
    if (request.native_effort) if (request.effort) |effort| {
        if (kind == .anthropic) try writer.print("\"output_config\":{{\"effort\":\"{s}\"}},", .{@tagName(effort)}) else if (kind == .ollama) try writer.print("\"think\":\"{s}\",", .{@tagName(effort)});
    };
    if (kind == .anthropic and request.reasoning_wire == .anthropic_adaptive) if (request.thinking) |enabled| try writer.print("\"thinking\":{{\"type\":\"{s}\"}},", .{if (enabled) "adaptive" else "disabled"});
    if (kind == .ollama and request.effort == null) if (request.thinking) |enabled| try writer.print("\"think\":{s},", .{if (enabled) "true" else "false"});
    const limit = if (request.max_output != 0 or kind == .anthropic) try outputLimit(request, context_window) else 0;
    if (kind == .anthropic) {
        if (request.system.len != 0) {
            try writer.print("\"max_tokens\":{d},\"system\":[{{\"type\":\"text\",\"text\":\"", .{limit});
            try writeJsonString(writer, request.system);
            try writer.writeAll("\",\"cache_control\":{\"type\":\"ephemeral\"}}],");
        } else {
            try writer.print("\"max_tokens\":{d},\"system\":\"\",", .{limit});
        }
    } else {
        try writer.print("\"options\":{{\"num_ctx\":{d}", .{context_window});
        if (limit != 0) try writer.print(",\"num_predict\":{d}", .{limit});
        try writer.writeAll("},");
    }
    try writer.writeAll("\"messages\":[");
    var comma = false;
    if (kind == .ollama and request.system.len != 0) {
        try writer.writeAll("{\"role\":\"system\",\"content\":\"");
        try writeJsonString(writer, request.system);
        try writer.writeAll("\"}");
        comma = true;
    }
    const anthropic_cache_breakpoint: ?usize = if (kind == .anthropic and request.messages.len >= 3) blk: {
        var idx: usize = request.messages.len - 1;
        while (idx > 0) {
            idx -= 1;
            const role = request.messages[idx].role;
            if (role == .user or role == .tool) break :blk idx;
        }
        break :blk null;
    } else null;
    var i: usize = 0;
    while (i < request.messages.len) : (i += 1) {
        if (comma) try writer.writeByte(',');
        comma = true;
        const message = request.messages[i];
        if (kind == .anthropic) {
            const is_user_wire = message.role == .tool or message.role == .user;
            try writer.print("{{\"role\":\"{s}\",\"content\":[", .{if (is_user_wire) "user" else @tagName(message.role)});
            if (is_user_wire) {
                var block_comma = false;
                var group_end = i;
                while (group_end + 1 < request.messages.len and (request.messages[group_end + 1].role == .tool or request.messages[group_end + 1].role == .user)) {
                    group_end += 1;
                }
                const mark_cache = if (anthropic_cache_breakpoint) |bp| bp >= i and bp <= group_end else false;
                var j = i;
                while (j <= group_end) : (j += 1) {
                    const part = request.messages[j];
                    const is_last_part = j == group_end;
                    if (part.role == .tool) {
                        if (block_comma) try writer.writeByte(',');
                        block_comma = true;
                        try writer.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":\"");
                        try writeJsonString(writer, part.tool_call_id.?);
                        try writer.writeAll("\",\"content\":[{\"type\":\"text\",\"text\":\"");
                        try writeJsonString(writer, part.content);
                        try writer.writeAll("\"}");
                        for (part.images) |reference| {
                            try writer.writeByte(',');
                            try writeAnthropicImage(writer, reference);
                        }
                        try writer.print("],\"is_error\":{s}", .{if (toolResultIsError(part.content)) "true" else "false"});
                        if (mark_cache and is_last_part) try writer.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
                        try writer.writeByte('}');
                    } else {
                        const emit_text = part.content.len != 0 or part.images.len == 0;
                        if (emit_text) {
                            if (block_comma) try writer.writeByte(',');
                            block_comma = true;
                            try writer.writeAll("{\"type\":\"text\",\"text\":\"");
                            try writeJsonString(writer, part.content);
                            try writer.writeByte('"');
                            if (mark_cache and is_last_part and part.images.len == 0 and part.content.len != 0) try writer.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
                            try writer.writeByte('}');
                        }
                        for (part.images, 0..) |reference, img_idx| {
                            if (block_comma) try writer.writeByte(',');
                            block_comma = true;
                            if (mark_cache and is_last_part and img_idx + 1 == part.images.len) {
                                const image = reference.content() orelse return error.EmptyAttachmentResult;
                                try writer.print("{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\",\"data\":\"", .{image.mime.name()});
                                try writeBase64(writer, image.bytes);
                                try writer.writeAll("\"},\"cache_control\":{\"type\":\"ephemeral\"}}");
                            } else {
                                try writeAnthropicImage(writer, reference);
                            }
                        }
                    }
                }
                i = group_end;
            } else {
                var block_comma = false;
                if (message.thinking.len != 0 and message.thinking_signature.len != 0) {
                    try writer.writeAll("{\"type\":\"thinking\",\"thinking\":\"");
                    try writeJsonString(writer, message.thinking);
                    try writer.writeAll("\",\"signature\":\"");
                    try writeJsonString(writer, message.thinking_signature);
                    try writer.writeAll("\"}");
                    block_comma = true;
                }
                if (message.redacted_thinking.len != 0) {
                    if (block_comma) try writer.writeByte(',');
                    block_comma = true;
                    try writer.writeAll("{\"type\":\"redacted_thinking\",\"data\":\"");
                    try writeJsonString(writer, message.redacted_thinking);
                    try writer.writeAll("\"}");
                }
                if (message.content.len != 0 or (message.tool_calls.len == 0 and !block_comma)) {
                    if (block_comma) try writer.writeByte(',');
                    block_comma = true;
                    try writer.writeAll("{\"type\":\"text\",\"text\":\"");
                    try writeJsonString(writer, message.content);
                    try writer.writeAll("\"}");
                }
                for (message.images) |reference| {
                    if (block_comma) try writer.writeByte(',');
                    block_comma = true;
                    try writeAnthropicImage(writer, reference);
                }
                for (message.tool_calls) |call| {
                    if (block_comma) try writer.writeByte(',');
                    block_comma = true;
                    try writer.writeAll("{\"type\":\"tool_use\",\"id\":\"");
                    try writeJsonString(writer, call.id);
                    try writer.writeAll("\",\"name\":\"");
                    try writeWireToolName(writer, call.name);
                    try writer.writeAll("\",\"input\":");
                    try writeArgumentObject(writer, call.arguments);
                    try writer.writeByte('}');
                }
            }
            try writer.writeAll("]}");
        } else {
            try writer.print("{{\"role\":\"{s}\",\"content\":\"", .{@tagName(message.role)});
            try writeJsonString(writer, message.content);
            try writer.writeByte('"');
            if (message.images.len != 0) {
                try writer.writeAll(",\"images\":[");
                for (message.images, 0..) |reference, image_index| {
                    if (image_index != 0) try writer.writeByte(',');
                    try writer.writeByte('"');
                    try writeBase64(writer, (reference.content() orelse return error.EmptyAttachmentResult).bytes);
                    try writer.writeByte('"');
                }
                try writer.writeByte(']');
            }
            if (message.role == .tool) {
                const call = correlatedCall(request.messages[0..i], message.tool_call_id.?) orelse return error.InvalidToolMessage;
                try writer.writeAll(",\"tool_name\":\"");
                try writeWireToolName(writer, call.name);
                try writer.writeAll("\",\"tool_call_id\":\"");
                try writeJsonString(writer, call.id);
                try writer.writeByte('"');
            }
            if (message.tool_calls.len != 0) {
                try writer.writeAll(",\"tool_calls\":[");
                for (message.tool_calls, 0..) |call, index| {
                    if (index != 0) try writer.writeByte(',');
                    try writer.writeAll("{\"id\":\"");
                    try writeJsonString(writer, call.id);
                    try writer.writeAll("\",\"type\":\"function\",\"function\":{");
                    try writer.print("\"index\":{d},\"name\":\"", .{index});
                    try writeWireToolName(writer, call.name);
                    try writer.writeAll("\",\"arguments\":");
                    try writeArgumentObject(writer, call.arguments);
                    try writer.writeAll("}}");
                }
                try writer.writeByte(']');
            }
            try writer.writeByte('}');
        }
    }
    try writer.writeByte(']');
    if (request.tools.len != 0) {
        try writer.writeAll(",\"tools\":[");
        for (request.tools, 0..) |definition, index| {
            if (index != 0) try writer.writeByte(',');
            try writeToolDefinitionCached(writer, definition, kind, kind == .anthropic and index + 1 == request.tools.len);
        }
        try writer.writeByte(']');
    }
    try writer.writeByte('}');
}

fn correlatedCall(messages: []const provider.Message, id: []const u8) ?provider.ToolCall {
    var i = messages.len;
    while (i != 0) {
        i -= 1;
        for (messages[i].tool_calls) |call| if (std.mem.eql(u8, call.id, id)) return call;
    }
    return null;
}

fn isValidJsonObject(trimmed: []const u8) bool {
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return false;
    var scanner = std.json.Scanner.initCompleteInput(std.heap.c_allocator, trimmed);
    defer scanner.deinit();
    var first = true;
    while (true) {
        const token = scanner.next() catch return false;
        if (first) {
            if (token != .object_begin) return false;
            first = false;
        }
        if (token == .end_of_document) return true;
    }
}

fn writeArgumentObject(writer: *std.Io.Writer, arguments: []const u8) !void {
    const trimmed = std.mem.trim(u8, arguments, " \t\r\n");
    if (isValidJsonObject(trimmed)) {
        try writer.writeAll(trimmed);
        return;
    }
    // Never brick Anthropic/Ollama conversations when a prior round emitted malformed
    // tool JSON (which already returned InvalidToolArguments to let the model recover).
    try writer.writeAll("{\"_invalid_arguments\":\"");
    try writeJsonString(writer, arguments);
    try writer.writeAll("\"}");
}

/// Read top-level structural status/error tokens (and direct `targets[]`
/// entry status/error tokens); other nested records or plain output text
/// containing "failed" must not misclassify a success.
pub fn toolResultIsError(content: []const u8) bool {
    var storage: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var scanner = std.json.Scanner.initCompleteInput(fixed.allocator(), content);
    defer scanner.deinit();
    const Object = struct {
        is_object: bool,
        is_targets_array: bool = false,
        key: bool = true,
        status: bool = false,
        err: bool = false,
        targets: bool = false,
    };
    var stack: [128]Object = undefined;
    var depth: usize = 0;
    var val_non_empty = false;
    while (true) {
        const token = scanner.next() catch return false;
        const in_checked_object = depth == 1 or (depth == 3 and stack[1].is_targets_array);
        switch (token) {
            .end_of_document => return false,
            .object_begin, .array_begin => {
                const target_array = token == .array_begin and depth == 1 and stack[0].is_object and !stack[0].key and stack[0].targets;
                if (in_checked_object and stack[depth - 1].is_object) {
                    if (!stack[depth - 1].key and stack[depth - 1].err) return true;
                    stack[depth - 1].key = true;
                    stack[depth - 1].status = false;
                    stack[depth - 1].err = false;
                    stack[depth - 1].targets = false;
                    val_non_empty = false;
                } else if (depth != 0 and stack[depth - 1].is_object) {
                    stack[depth - 1].key = true;
                }
                if (depth == stack.len) return false;
                stack[depth] = .{ .is_object = token == .object_begin, .is_targets_array = target_array };
                depth += 1;
            },
            .object_end, .array_end => if (depth != 0) {
                depth -= 1;
            },
            .string => |value| {
                if (depth == 0 or !stack[depth - 1].is_object) continue;
                const object = &stack[depth - 1];
                if (object.key) {
                    object.status = in_checked_object and std.mem.eql(u8, value, "status");
                    object.err = in_checked_object and std.mem.eql(u8, value, "error");
                    object.targets = (depth == 1) and std.mem.eql(u8, value, "targets");
                    object.key = false;
                    val_non_empty = false;
                } else {
                    if (in_checked_object) {
                        if (object.err and (value.len != 0 or val_non_empty)) return true;
                        if (object.status and (std.mem.eql(u8, value, "failed") or std.mem.eql(u8, value, "rejected") or std.mem.eql(u8, value, "cancelled") or std.mem.eql(u8, value, "cancelled_unsent") or std.mem.eql(u8, value, "timed_out") or std.mem.eql(u8, value, "unknown") or std.mem.eql(u8, value, "outcome_unknown") or std.mem.eql(u8, value, "skipped"))) return true;
                    }
                    object.key = true;
                    object.status = false;
                    object.err = false;
                    object.targets = false;
                    val_non_empty = false;
                }
            },
            .partial_string => |part| {
                if (in_checked_object and stack[depth - 1].is_object and !stack[depth - 1].key and part.len != 0) {
                    val_non_empty = true;
                }
            },
            .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => {
                if (in_checked_object and stack[depth - 1].is_object and !stack[depth - 1].key) {
                    val_non_empty = true;
                }
            },
            else => if (depth != 0 and stack[depth - 1].is_object) {
                stack[depth - 1].key = true;
                stack[depth - 1].status = false;
                stack[depth - 1].err = false;
                stack[depth - 1].targets = false;
                val_non_empty = false;
            },
        }
    }
}

fn hasToolFields(request: provider.ChatRequest) bool {
    if (request.tools.len != 0) return true;
    for (request.messages) |message| if (message.role == .tool or message.tool_calls.len != 0 or message.tool_call_id != null) return true;
    return false;
}

fn validCallId(value: []const u8) bool {
    return value.len != 0 and value.len <= provider.max_tool_call_id_bytes and std.mem.indexOfScalar(u8, value, 0) == null;
}

pub fn validateToolMessages(request: provider.ChatRequest) !void {
    _ = try provider.catalogTextBytes(request.tools);
    for (request.tools, 0..) |definition, definition_index| {
        if (definition.authority == .session_targets) {
            if (definition.session_ids.len == 0 or (definition.dynamic == null and definition.session_ids.len > @import("tool_scope.zig").max_targets)) return error.InvalidToolDefinition;
        } else {
            if (definition.dynamic == null or definition.session_ids.len != 0) return error.InvalidToolDefinition;
        }
        for (request.tools[0..definition_index]) |previous| if (std.mem.eql(u8, previous.name(), definition.name())) return error.InvalidToolDefinition;
        if (definition.dynamic) |dynamic| {
            if (std.mem.startsWith(u8, dynamic.id, "host.") != (definition.authority != .session_targets)) return error.InvalidToolDefinition;
            var encoded: [64]u8 = undefined;
            if (!std.mem.eql(u8, try @import("plugin_tools.zig").encodeName(&encoded, dynamic.id), dynamic.name)) return error.InvalidToolDefinition;
            try @import("plugin_tools.zig").validateDefinition(.{ .id = dynamic.id, .description = dynamic.description, .schema = dynamic.schema });
        }
        for (definition.session_ids, 0..) |id, index| {
            if (id == 0 or std.mem.indexOfScalar(u64, definition.session_ids[0..index], id) != null) return error.InvalidToolDefinition;
        }
    }
    var pending: []const provider.ToolCall = &.{};
    var results_start: usize = 0;
    var remaining: usize = 0;
    for (request.messages, 0..) |message, message_index| {
        if (message.role != .assistant and message.tool_calls.len != 0) return error.InvalidToolMessage;
        if (message.role == .tool) {
            const id = message.tool_call_id orelse return error.InvalidToolMessage;
            if (!validCallId(id) or remaining == 0) return error.InvalidToolMessage;
            const found = for (pending) |call| {
                if (std.mem.eql(u8, id, call.id)) break true;
            } else false;
            if (!found) return error.InvalidToolMessage;
            for (request.messages[results_start..message_index]) |previous| {
                if (previous.tool_call_id) |received| if (std.mem.eql(u8, received, id)) return error.InvalidToolMessage;
            }
            remaining -= 1;
            continue;
        }
        if (message.tool_call_id != null or remaining != 0) return error.InvalidToolMessage;
        pending = message.tool_calls;
        remaining = pending.len;
        results_start = message_index + 1;
        for (pending, 0..) |call, index| {
            if (!validCallId(call.id) or call.name.len == 0 or call.name.len > provider.max_tool_name_bytes or call.arguments.len > provider.max_tool_arguments_bytes) return error.InvalidToolCall;
            for (call.name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-' and byte != '.') return error.InvalidToolCall;
            for (pending[0..index]) |earlier| if (std.mem.eql(u8, earlier.id, call.id)) return error.InvalidToolCall;
        }
    }
    if (remaining != 0) return error.InvalidToolMessage;
}

/// Measure the complete tool declarations, including schemas and JSON framing.
/// Use one common wire representation for local estimates across adapters.
pub fn toolCatalogBytes(definitions: []const provider.ToolDefinition) !usize {
    if (definitions.len == 0) return 0;
    _ = try provider.catalogTextBytes(definitions);
    var buffer: [128]u8 = undefined;
    var counter: BodyCounter = .{ .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = BodyCounter.drain } } };
    try counter.writer.writeByte('[');
    for (definitions, 0..) |definition, index| {
        if (index != 0) try counter.writer.writeByte(',');
        try writeToolDefinition(&counter.writer, definition, .openai_compat);
    }
    try counter.writer.writeByte(']');
    return counter.count + counter.writer.end;
}

fn writeToolDefinition(writer: *std.Io.Writer, definition: provider.ToolDefinition, kind: registry.Kind) !void {
    return writeToolDefinitionCached(writer, definition, kind, false);
}

fn writeToolDefinitionCached(writer: *std.Io.Writer, definition: provider.ToolDefinition, kind: registry.Kind, cache_control: bool) !void {
    if (definition.dynamic) |dynamic| return writeDynamicToolDefinition(writer, dynamic, kind, cache_control);
    const canonical = @import("legacy_adapter.zig").builtinDefinition(definition.tool);
    // Only the four bounded builtin schemas reach this compatibility branch.
    // Keep requestBodySize allocation-free, including target narrowing.
    var storage: [32 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const schema = try @import("plugin_tools.zig").narrowSessionSchema(fixed.allocator(), canonical.schema, definition.session_ids);
    try writeDynamicToolDefinition(writer, .{ .id = canonical.id, .name = canonical.id, .description = canonical.description, .schema = schema }, kind, cache_control);
}

fn writeDynamicToolDefinition(writer: *std.Io.Writer, dynamic: provider.ToolDefinition.DynamicDefinition, kind: registry.Kind, cache_control: bool) !void {
    try writer.writeAll(if (kind == .anthropic) "{\"name\":\"" else "{\"type\":\"function\",\"function\":{\"name\":\"");
    try writeJsonString(writer, dynamic.name);
    try writer.writeAll("\",\"description\":\"");
    try writeJsonString(writer, dynamic.description);
    try writer.writeAll(if (kind == .anthropic) "\",\"input_schema\":" else "\",\"parameters\":");
    try writer.writeAll(dynamic.schema);
    if (kind == .anthropic and cache_control) try writer.writeAll(",\"cache_control\":{\"type\":\"ephemeral\"}");
    try writer.writeAll(if (kind == .anthropic) "}" else "}}");
}

fn systemAllowed(kind: registry.Kind) bool {
    return kind == .ollama;
}
/// Providers such as Anthropic and OpenAI enforce ^[a-zA-Z0-9_-]{1,64}$ on
/// historical tool_use/tool_calls names. Sanitize dotted hallucinations (already
/// rejected with ToolNotInRequest) so subsequent recovery rounds never HTTP 400.
fn writeWireToolName(writer: *std.Io.Writer, value: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
    for (value) |byte| {
        if (byte == '.') try writer.writeByte('_') else try writer.writeByte(byte);
    }
}
fn writeJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
    for (value) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        else => if (byte < 0x20) try writer.print("\\u{X:0>4}", .{@as(u16, byte)}) else try writer.writeByte(byte),
    };
}

test "request plan requires TLS except explicit loopback gateway" {
    const openai = try plan(provider_config.defaults(.openai_compat));
    try std.testing.expectEqual(AuthStyle.bearer, openai.auth_style);
    try std.testing.expectEqualStrings("", openai.api_key.?);
    const ollama = try plan(provider_config.defaults(.ollama));
    try std.testing.expectEqual(AuthStyle.none, ollama.auth_style);
    var insecure = provider_config.defaults(.openai_compat);
    insecure.endpoint = "http://example.test/v1/chat";
    try std.testing.expectError(error.InsecureEndpoint, plan(insecure));
}

test "request body clamps output and escapes JSON" {
    const messages = [_]provider.Message{.{ .content = "say \"hi\"" }};
    const body = try requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .effort = .high, .system = "sys", .messages = &messages, .max_output = 9000 }, 4096);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\\\"hi\\\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning_effort\":\"high\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"role\":\"system\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\",\"system\":") == null);
    const ollama_body = try requestBody(std.testing.allocator, .ollama, .{ .model = "m", .system = "sys", .messages = &messages }, 4096);
    defer std.testing.allocator.free(ollama_body);
    try std.testing.expect(std.mem.indexOf(u8, ollama_body, "\"role\":\"system\",\"content\":\"sys\"") != null);
}

test "request body omits unspecified effort and encodes explicit high" {
    const allocator = std.testing.allocator;
    const unspecified = try requestBody(allocator, .openai_compat, .{ .model = "quiet", .system = "", .messages = &.{} }, 8192);
    defer allocator.free(unspecified);
    const without_effort = try std.json.parseFromSlice(std.json.Value, allocator, unspecified, .{});
    defer without_effort.deinit();
    try std.testing.expect(without_effort.value.object.get("reasoning_effort") == null);
    try std.testing.expectEqualStrings("quiet", without_effort.value.object.get("model").?.string);
    const explicit = try requestBody(allocator, .openai_compat, .{ .model = "reasoner", .effort = .high, .system = "", .messages = &.{} }, 8192);
    defer allocator.free(explicit);
    const with_effort = try std.json.parseFromSlice(std.json.Value, allocator, explicit, .{});
    defer with_effort.deinit();
    try std.testing.expectEqualStrings("high", with_effort.value.object.get("reasoning_effort").?.string);
    try std.testing.expectEqualStrings("reasoner", with_effort.value.object.get("model").?.string);
}

test "retry-after parses seconds with overflow protection" {
    try std.testing.expectEqual(@as(?u32, 1000), parseRetryAfter(" 1 "));
    try std.testing.expectEqual(@as(?u32, null), parseRetryAfter("invalid"));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), parseRetryAfter("4294967295"));
}

test "response classifies retryable HTTP statuses" {
    try std.testing.expectEqual(ResponseKind.retryable, response(429, 1200).kind);
    try std.testing.expectEqual(@as(?u32, 1200), response(429, 1200).retry_after_ms);
    try std.testing.expectEqual(ResponseKind.provider_error, response(401, null).kind);
}

test "OpenAI tool declarations contain separate bounded capability and argument schemas" {
    const definitions = [_]provider.ToolDefinition{
        .{ .tool = .run_command, .session_ids = &.{101} },
        .{ .tool = .read_terminal, .session_ids = &.{ 101, 102 } },
        .{ .tool = .list_remote_files, .session_ids = &.{102} },
        .{ .tool = .read_remote_file, .session_ids = &.{102} },
    };
    const body = try requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &.{}, .tools = &definitions }, 8192);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), tools.len);
    for (tools, definitions) |tool, definition| {
        try std.testing.expectEqualStrings("function", tool.object.get("type").?.string);
        const function = tool.object.get("function").?.object;
        try std.testing.expectEqualStrings(@tagName(definition.tool), function.get("name").?.string);
        const parameters = function.get("parameters").?.object;
        try std.testing.expectEqualStrings("object", parameters.get("type").?.string);
        try std.testing.expect(!parameters.get("additionalProperties").?.bool);
        const properties = parameters.get("properties").?.object;
        const targets = properties.get("session_ids").?.object;
        try std.testing.expectEqual(@as(i64, 1), targets.get("minItems").?.integer);
        try std.testing.expectEqual(@as(i64, @intCast(definition.session_ids.len)), targets.get("maxItems").?.integer);
        try std.testing.expect(targets.get("uniqueItems").?.bool);
        const ids = targets.get("items").?.object.get("enum").?.array.items;
        try std.testing.expectEqual(definition.session_ids.len, ids.len);
        for (ids, definition.session_ids) |encoded, id| try std.testing.expectEqual(@as(i64, @intCast(id)), encoded.integer);
        const required = parameters.get("required").?.array.items;
        try std.testing.expectEqualStrings("session_ids", required[0].string);
        switch (definition.tool) {
            .run_command => {
                try std.testing.expectEqual(@as(usize, 3), properties.count());
                try std.testing.expectEqual(@as(usize, 2), required.len);
                try std.testing.expectEqualStrings("command", required[1].string);
                try std.testing.expectEqual(@as(i64, 65534), properties.get("command").?.object.get("maxLength").?.integer);
                const timeout = properties.get("timeout_ms").?.object;
                try std.testing.expectEqualStrings("integer", timeout.get("type").?.string);
                try std.testing.expectEqual(@as(i64, 1), timeout.get("minimum").?.integer);
                try std.testing.expectEqual(@as(i64, std.math.maxInt(u32)), timeout.get("maximum").?.integer);
                try std.testing.expectEqual(@as(i64, @import("tool_scope.zig").default_command_timeout_ms), timeout.get("default").?.integer);
                try std.testing.expect(properties.get("path") == null and properties.get("max_bytes") == null);
            },
            .read_terminal => {
                try std.testing.expectEqual(@as(usize, 1), properties.count());
                try std.testing.expectEqual(@as(usize, 1), required.len);
            },
            .list_remote_files, .read_remote_file => {
                try std.testing.expectEqualStrings("path", required[1].string);
                try std.testing.expectEqualStrings("Absolute remote path beginning with /", properties.get("path").?.object.get("description").?.string);
                if (definition.tool == .read_remote_file) {
                    const cap = properties.get("max_bytes").?.object;
                    try std.testing.expectEqual(@as(i64, 4), cap.get("minimum").?.integer);
                    try std.testing.expectEqual(@as(i64, 65536), cap.get("maximum").?.integer);
                    try std.testing.expectEqual(@as(i64, 4096), cap.get("default").?.integer);
                } else try std.testing.expect(properties.get("max_bytes") == null);
            },
        }
    }
}

test "builtin tool declarations share one schema across compatibility dynamic and all provider protocols" {
    const a = std.testing.allocator;
    const tools = @import("plugin_tools.zig");
    const legacy = @import("legacy_adapter.zig");
    const Handler = struct {
        fn invoke(_: *anyopaque, _: tools.Invocation, _: std.mem.Allocator) !tools.ToolResult {
            return error.UnexpectedDispatch;
        }
    };
    const ids = [_]u64{ 101, 102 };
    var context: u8 = 0;
    var bindings: [legacy.builtin_definitions.len]tools.ToolBinding = undefined;
    var static: [legacy.builtin_definitions.len]provider.ToolDefinition = undefined;
    for (legacy.builtin_definitions, &bindings, &static) |definition, *binding, *wire| {
        binding.* = .{ .plugin_id = "fixture", .definition_id = definition.id, .handler = Handler.invoke };
        wire.* = .{ .tool = std.meta.stringToEnum(provider.Tool, definition.id).?, .session_ids = &ids };
    }
    const members = [_]tools.Member{
        .{ .owner = .{ .session_id = @fromBackingInt(ids[0]), .generation = 1 }, .plugin_id = "fixture", .context = &context, .bindings = &bindings },
        .{ .owner = .{ .session_id = @fromBackingInt(ids[1]), .generation = 1 }, .plugin_id = "fixture", .context = &context, .bindings = &bindings },
    };
    var table = try tools.RequestTable.init(a, .{ .owner = .{ .group = 7 }, .members = .{ .ids = ids ++ @as([14]u64, @splat(0)), .len = ids.len } }, &legacy.builtin_definitions, &members);
    defer table.deinit();
    const dynamic = try tools.providerDefinitions(&table, table.arena.allocator());
    for ([_]registry.Kind{ .openai_compat, .anthropic, .ollama }) |kind| {
        const compatibility_body = try requestBody(a, kind, .{ .model = "fixture", .system = "", .messages = &.{}, .tools = &static }, 32768);
        defer a.free(compatibility_body);
        const dynamic_body = try requestBody(a, kind, .{ .model = "fixture", .system = "", .messages = &.{}, .tools = dynamic }, 32768);
        defer a.free(dynamic_body);
        try std.testing.expectEqualStrings(dynamic_body, compatibility_body);
        try std.testing.expectEqual(compatibility_body.len, try requestBodySize(kind, .{ .model = "fixture", .system = "", .messages = &.{}, .tools = &static }, 32768));
    }
}

test "OpenAI assistant calls and correlated tool results round trip exact wire strings" {
    const calls = [_]provider.ToolCall{
        .{ .id = "call-\"1", .name = "run_command", .arguments = "{\"session_ids\":[101],\"command\":\"printf \\\"你好\\\"\"}" },
        .{ .id = "call-2", .name = "read_terminal", .arguments = "{\"session_ids\":[101]}" },
    };
    const output = "stdout:\x00\x1b[31m\"你好\"\n\tstderr:\r\x08\x0c";
    const messages = [_]provider.Message{
        .{ .content = "Read the real result" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = output, .tool_call_id = calls[0].id },
        .{ .role = .tool, .content = "terminal context", .tool_call_id = calls[1].id },
    };
    const body = try requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "scope", .messages = &messages }, 8192);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const encoded = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), encoded.len);
    try std.testing.expectEqualStrings("system", encoded[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("assistant", encoded[2].object.get("role").?.string);
    const tool_calls = encoded[2].object.get("tool_calls").?.array.items;
    for (tool_calls, calls) |actual, original| {
        try std.testing.expectEqualStrings(original.id, actual.object.get("id").?.string);
        try std.testing.expectEqualStrings("function", actual.object.get("type").?.string);
        const function = actual.object.get("function").?.object;
        try std.testing.expectEqualStrings(original.name, function.get("name").?.string);
        try std.testing.expectEqualStrings(original.arguments, function.get("arguments").?.string);
    }
    try std.testing.expectEqualStrings("tool", encoded[3].object.get("role").?.string);
    try std.testing.expectEqualStrings(calls[0].id, encoded[3].object.get("tool_call_id").?.string);
    try std.testing.expectEqualStrings(output, encoded[3].object.get("content").?.string);
    try std.testing.expectEqualStrings(calls[1].id, encoded[4].object.get("tool_call_id").?.string);
}

test "unknown calls and invalid original argument JSON remain data for rejection feedback" {
    const calls = [_]provider.ToolCall{.{ .id = "original-id", .name = "spawn_agent", .arguments = "{broken JSON" }};
    const messages = [_]provider.Message{
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = "{\"error\":\"UnsupportedTool\"}", .tool_call_id = "original-id" },
    };
    const body = try requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &messages }, 8192);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const encoded = parsed.value.object.get("messages").?.array.items;
    const call = encoded[0].object.get("tool_calls").?.array.items[0].object;
    try std.testing.expectEqualStrings("spawn_agent", call.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("{broken JSON", call.get("function").?.object.get("arguments").?.string);
    try std.testing.expectEqualStrings("original-id", encoded[1].object.get("tool_call_id").?.string);
    try std.testing.expect(parsed.value.object.get("tools") == null);
}

test "native tool protocols encode their actual request shapes" {
    const tools = [_]provider.ToolDefinition{.{ .tool = .run_command, .session_ids = &.{101} }};
    const calls = [_]provider.ToolCall{.{ .id = "original", .name = "run_command", .arguments = "{\"session_ids\":[101],\"command\":\"pwd\"}" }};
    const messages = [_]provider.Message{
        .{ .role = .assistant, .content = "checking", .tool_calls = &calls },
        .{ .role = .tool, .content = "{\"error\":\"Denied\"}", .tool_call_id = "original" },
    };
    for ([_]registry.Kind{ .anthropic, .ollama }) |kind| {
        const body = try requestBody(std.testing.allocator, kind, .{ .model = "m", .system = "scope", .messages = &messages, .tools = &tools }, 8192);
        defer std.testing.allocator.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        const encoded = root.get("messages").?.array.items;
        const definition = root.get("tools").?.array.items[0].object;
        if (kind == .anthropic) {
            const sys_blocks = root.get("system").?.array.items;
            try std.testing.expectEqualStrings("scope", sys_blocks[0].object.get("text").?.string);
            try std.testing.expectEqualStrings("ephemeral", sys_blocks[0].object.get("cache_control").?.object.get("type").?.string);
            try std.testing.expect(definition.get("input_schema") != null and definition.get("function") == null);
            try std.testing.expectEqualStrings("ephemeral", definition.get("cache_control").?.object.get("type").?.string);
            const call = encoded[0].object.get("content").?.array.items[1].object;
            try std.testing.expectEqualStrings("tool_use", call.get("type").?.string);
            try std.testing.expectEqualStrings("original", call.get("id").?.string);
            try std.testing.expect(call.get("input").? == .object);
            const result = encoded[1].object.get("content").?.array.items[0].object;
            try std.testing.expectEqualStrings("tool_result", result.get("type").?.string);
            try std.testing.expectEqualStrings("original", result.get("tool_use_id").?.string);
            try std.testing.expect(result.get("is_error").?.bool);
        } else {
            try std.testing.expect(root.get("max_tokens") == null and root.get("system") == null);
            try std.testing.expect(root.get("options").?.object.get("num_predict") == null);
            try std.testing.expectEqualStrings("system", encoded[0].object.get("role").?.string);
            const call = encoded[1].object.get("tool_calls").?.array.items[0].object;
            try std.testing.expectEqualStrings("original", call.get("id").?.string);
            try std.testing.expect(call.get("function").?.object.get("arguments").? == .object);
            try std.testing.expectEqualStrings("run_command", encoded[2].object.get("tool_name").?.string);
        }
    }
}

test "tool declaration validation rejects duplicate empty zero and excessive target scopes" {
    const invalid_ids = [_][]const u64{ &.{}, &.{0}, &.{ 101, 101 }, &@as([17]u64, @splat(101)) };
    for (invalid_ids) |ids| {
        const tools = [_]provider.ToolDefinition{.{ .tool = .run_command, .session_ids = ids }};
        try std.testing.expectError(error.InvalidToolDefinition, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &.{}, .tools = &tools }, 8192));
    }
    const duplicate = [_]provider.ToolDefinition{
        .{ .tool = .run_command, .session_ids = &.{101} },
        .{ .tool = .run_command, .session_ids = &.{102} },
    };
    try std.testing.expectError(error.InvalidToolDefinition, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &.{}, .tools = &duplicate }, 8192));
    const excessive: [5]provider.ToolDefinition = @splat(.{ .tool = .run_command, .session_ids = &.{101} });
    try std.testing.expectError(error.InvalidToolDefinition, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &.{}, .tools = &excessive }, 8192));
}

test "large host and plugin catalogs preserve authority across wire protocols" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var catalog: [96]provider.ToolDefinition = undefined;
    for (catalog[0..64], 0..) |*definition, index| {
        const id = try std.fmt.allocPrint(a, "host.query{d}", .{index});
        var encoded: [64]u8 = undefined;
        definition.* = .{ .session_ids = &.{}, .authority = .conversation_context, .dynamic = .{ .id = id, .name = try a.dupe(u8, try @import("plugin_tools.zig").encodeName(&encoded, id)), .description = "Read authorized context", .schema = "{\"type\":\"object\",\"properties\":{},\"additionalProperties\":false}" } };
    }
    for (catalog[64..96], 0..) |*definition, index| {
        const id = try std.fmt.allocPrint(a, "plugin.read{d}", .{index});
        var encoded: [64]u8 = undefined;
        definition.* = .{ .session_ids = &.{101}, .dynamic = .{ .id = id, .name = try a.dupe(u8, try @import("plugin_tools.zig").encodeName(&encoded, id)), .description = "Read a session", .schema = "{\"type\":\"object\"}" } };
    }
    const request: provider.ChatRequest = .{ .model = "model", .system = "", .messages = &.{}, .tools = catalog[0..96] };
    for ([_]registry.Kind{ .openai_compat, .anthropic, .ollama }) |kind| {
        const body = try requestBody(a, kind, request, 32768);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        const declarations = parsed.value.object.get("tools").?.array.items;
        try std.testing.expectEqual(@as(usize, 96), declarations.len);
        const first = if (kind == .anthropic) declarations[0].object else declarations[0].object.get("function").?.object;
        const parameters = first.get(if (kind == .anthropic) "input_schema" else "parameters").?.object;
        try std.testing.expect(parameters.get("properties").?.object.get("session_ids") == null);
        try std.testing.expect(first.get("authority") == null);
    }
    var forged = catalog[0];
    forged.authority = .session_targets;
    forged.session_ids = &.{101};
    var invalid = request;
    invalid.tools = &.{forged};
    try std.testing.expectError(error.InvalidToolDefinition, validateToolMessages(invalid));
    forged = catalog[0];
    forged.session_ids = &.{101};
    invalid.tools = &.{forged};
    try std.testing.expectError(error.InvalidToolDefinition, validateToolMessages(invalid));
}

test "catalog text uses actual context instead of a fixed cumulative byte quota" {
    const a = std.testing.allocator;
    const description = try a.alloc(u8, 4096);
    defer a.free(description);
    @memset(description, 'x');
    const definition: provider.ToolDefinition = .{ .session_ids = &.{}, .authority = .conversation_context, .dynamic = .{ .id = "host.context", .name = "host__context", .description = description, .schema = "{\"type\":\"object\"}" } };
    var request: provider.ChatRequest = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{definition}, .max_output = 1 };
    const input = try @import("local_text_request.zig").inputTokens(request);
    try std.testing.expectEqual((try toolCatalogBytes(request.tools) + 3) / 4, input);
    try std.testing.expectError(error.ContextFixedOverhead, @import("local_text_request.zig").checkContext(request, 1024));
    const catalog: [24]provider.ToolDefinition = @splat(definition);
    request.tools = &catalog;
    try std.testing.expectError(error.InvalidToolDefinition, validateToolMessages(request));
    try std.testing.expect((try @import("local_text_request.zig").inputTokens(request)) > 24 * 1024);
    try std.testing.expectError(error.ContextFixedOverhead, @import("local_text_request.zig").checkContext(request, 1024));
}

test "tool message correlation rejects orphan duplicate missing and interrupted result slots" {
    const calls = [_]provider.ToolCall{.{ .id = "c", .name = "run_command", .arguments = "{}" }};
    const assistant: provider.Message = .{ .role = .assistant, .content = "", .tool_calls = &calls };
    const result: provider.Message = .{ .role = .tool, .content = "result", .tool_call_id = "c" };
    const invalid = [_][]const provider.Message{
        &.{result},
        &.{assistant},
        &.{ assistant, .{ .content = "interrupt" } },
        &.{ assistant, .{ .role = .tool, .content = "missing ID" } },
        &.{ assistant, .{ .role = .tool, .content = "wrong ID", .tool_call_id = "other" } },
        &.{ assistant, result, result },
        &.{.{ .content = "user call", .tool_calls = &calls }},
        &.{.{ .role = .assistant, .content = "wrong role", .tool_call_id = "c" }},
    };
    for (invalid) |messages| try std.testing.expectError(error.InvalidToolMessage, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = messages }, 8192));
}

test "tool calls enforce identity name argument and count bounds without truncation" {
    const long_id: [provider.max_tool_call_id_bytes + 1]u8 = @splat('i');
    const long_name: [provider.max_tool_name_bytes + 1]u8 = @splat('n');
    const long_args: [provider.max_tool_arguments_bytes + 1]u8 = @splat('a');
    const invalid_calls = [_]provider.ToolCall{
        .{ .id = "", .name = "run_command", .arguments = "{}" },
        .{ .id = "bad\x00id", .name = "run_command", .arguments = "{}" },
        .{ .id = &long_id, .name = "run_command", .arguments = "{}" },
        .{ .id = "c", .name = "", .arguments = "{}" },
        .{ .id = "c", .name = "bad name", .arguments = "{}" },
        .{ .id = "c", .name = &long_name, .arguments = "{}" },
        .{ .id = "c", .name = "run_command", .arguments = &long_args },
    };
    for (invalid_calls) |call| {
        const messages = [_]provider.Message{.{ .role = .assistant, .content = "", .tool_calls = &.{call} }};
        try std.testing.expectError(error.InvalidToolCall, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &messages }, 8192));
    }
    const call: provider.ToolCall = .{ .id = "c", .name = "run_command", .arguments = "{}" };
    for ([_]usize{ 2, 17 }) |count| {
        const calls: [17]provider.ToolCall = @splat(call);
        const messages = [_]provider.Message{.{ .role = .assistant, .content = "", .tool_calls = calls[0..count] }};
        try std.testing.expectError(error.InvalidToolCall, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &messages }, 8192));
    }
}

test "bounded tool body retains a full escaped 64 KiB result and rejects an excessive whole request" {
    const output = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(output);
    @memset(output, 0x1b);
    const calls = [_]provider.ToolCall{.{ .id = "c", .name = "run_command", .arguments = "{}" }};
    const messages = [_]provider.Message{
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .content = output, .tool_call_id = "c" },
    };
    const body = try requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &messages }, 32768);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(output, parsed.value.object.get("messages").?.array.items[1].object.get("content").?.string);
    const huge = try std.testing.allocator.alloc(u8, max_tool_request_bytes);
    defer std.testing.allocator.free(huge);
    @memset(huge, 'x');
    const tools = [_]provider.ToolDefinition{.{ .tool = .run_command, .session_ids = &.{101} }};
    try std.testing.expectError(error.ToolRequestTooLarge, requestBody(std.testing.allocator, .openai_compat, .{ .model = "m", .system = "", .messages = &.{.{ .content = huge }}, .tools = &tools }, 32768));
}

fn hasImages(request: provider.ChatRequest) bool {
    for (request.messages) |message| if (message.images.len != 0) return true;
    return false;
}
fn writeBase64(writer: *std.Io.Writer, bytes: []const u8) !void {
    // Fixed multiples of three preserve base64 grouping across chunks.
    var encoded: [4096]u8 = undefined;
    var remaining = bytes;
    while (remaining.len != 0) {
        const n = @min(remaining.len, 3072);
        try writer.writeAll(std.base64.standard.Encoder.encode(&encoded, remaining[0..n]));
        remaining = remaining[n..];
    }
}

test "loopback HTTP gateway retains its configured protocol and rejects authority prefix tricks" {
    for ([_]registry.Kind{ .anthropic, .openai_compat, .ollama }) |kind| {
        var config = provider_config.defaults(kind);
        for ([_][]const u8{ "http://127.0.0.1:8080/v1/messages", "http://localhost:8080/api/chat", "http://[::1]:8080/chat" }) |endpoint| {
            config.endpoint = endpoint;
            const actual = try plan(config);
            try std.testing.expectEqualStrings(endpoint, actual.endpoint);
            if (kind == .anthropic) try std.testing.expectEqual(AuthStyle.anthropic_key, actual.auth_style);
            if (kind == .ollama) try std.testing.expectEqualStrings("application/x-ndjson", actual.accept);
        }
        for ([_][]const u8{ "http://localhost.evil.test/chat", "http://127.0.0.10/chat", "http://localhost@evil.test/chat", "http://evil.test/chat" }) |endpoint| {
            config.endpoint = endpoint;
            try std.testing.expectError(error.InsecureEndpoint, plan(config));
        }
    }
}

test "native transcript safely wraps invalid JSON objects and reports structural failure status only" {
    const messages = [_]provider.Message{
        .{ .role = .assistant, .content = "", .tool_calls = &.{.{ .id = "bad", .name = "unknown_tool", .arguments = "{partial" }} },
        .{ .role = .tool, .content = "rejected", .tool_call_id = "bad" },
    };
    for ([_]registry.Kind{ .anthropic, .ollama }) |kind| {
        const body = try requestBody(std.testing.allocator, kind, .{ .model = "m", .system = "", .messages = &messages }, 8192);
        defer std.testing.allocator.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"_invalid_arguments\":\"{partial\"") != null);
    }
    try std.testing.expect(toolResultIsError("{\"status\":\"rejected\",\"error_code\":\"Denied\"}"));
    try std.testing.expect(toolResultIsError("{\"status\":\"outcome_unknown\"}"));
    try std.testing.expect(toolResultIsError("{\"status\":\"cancelled_unsent\"}"));
    try std.testing.expect(toolResultIsError("{\"targets\":[{\"stdout\":\"x\",\"status\":\"failed\"}]}"));
    try std.testing.expect(!toolResultIsError("{\"targets\":[{\"stdout\":\"status\",\"stderr\":\"error\",\"status\":\"succeeded\"}]}"));
    try std.testing.expect(!toolResultIsError("{\"targets\":[{\"status\":\"succeeded\",\"stdout\":\"failed\"}]}"));
}

test "native adapters reject effort rather than silently dropping an unsupported setting" {
    for ([_]registry.Kind{ .anthropic, .ollama }) |kind| for (std.enums.values(provider.Effort)) |effort| {
        try std.testing.expectError(error.UnsupportedEffort, requestBodySize(kind, .{ .model = "m", .system = "", .messages = &.{}, .effort = effort }, 8192));
    };
}

test "model reasoning controls serialize exact effort and provider toggle protocols" {
    const a = std.testing.allocator;
    const mi = try requestBody(a, .openai_compat, .{ .model = "mimo-v2.6-pro", .system = "", .messages = &.{}, .thinking = false, .reasoning_wire = .thinking_type }, 8192);
    defer a.free(mi);
    try std.testing.expect(std.mem.indexOf(u8, mi, "\"thinking\":{\"type\":\"disabled\"}") != null);
    const routed = try requestBody(a, .openai_compat, .{ .model = "xiaomi/mimo-v2.6-pro", .system = "", .messages = &.{}, .thinking = true, .reasoning_wire = .openrouter }, 8192);
    defer a.free(routed);
    try std.testing.expect(std.mem.indexOf(u8, routed, "\"reasoning\":{\"enabled\":true}") != null);
    const effort = try requestBody(a, .openai_compat, .{ .model = "m", .system = "", .messages = &.{}, .effort = .max }, 8192);
    defer a.free(effort);
    try std.testing.expect(std.mem.indexOf(u8, effort, "\"reasoning_effort\":\"max\"") != null);
    const local = try requestBody(a, .ollama, .{ .model = "m", .system = "", .messages = &.{}, .native_effort = true, .effort = .medium }, 8192);
    defer a.free(local);
    try std.testing.expect(std.mem.indexOf(u8, local, "\"think\":\"medium\"") != null);
    try std.testing.expectError(error.UnsupportedThinking, requestBody(a, .openai_compat, .{ .model = "m", .system = "", .messages = &.{}, .thinking = false }, 8192));
}

fn writeAnthropicImage(writer: *std.Io.Writer, reference: @import("image_attachments.zig").ContentRef) !void {
    const image = reference.content() orelse return error.EmptyAttachmentResult;
    try writer.print("{{\"type\":\"image\",\"source\":{{\"type\":\"base64\",\"media_type\":\"{s}\",\"data\":\"", .{image.mime.name()});
    try writeBase64(writer, image.bytes);
    try writer.writeAll("\"}}");
}

test "explicit gateway none and ultra effort names survive serialization" {
    const a = std.testing.allocator;
    for ([_]provider.Effort{ .none, .ultra }) |effort| {
        const body = try requestBody(a, .openai_compat, .{ .model = "declared-gateway-model", .system = "", .messages = &.{}, .native_effort = true, .effort = effort }, 8192);
        defer a.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(@tagName(effort), parsed.value.object.get("reasoning_effort").?.string);
    }
}

test "HTTP diagnostic preserves original codes details and text without replacing them" {
    var diagnostic: Diagnostic = .{};
    var buffer: [1400]u8 = undefined;
    for ([_][]const u8{
        "{\"error\":{\"code\":429,\"type\":\"rate_limit\",\"message\":\"too many requests\",\"detail\":\"retry in 10 seconds\"}}",
        "{\"error\":{\"code\":\"quota_exceeded\",\"status\":429}}",
        "{\"status\":429,\"error\":{\"message\":\"quota exceeded\"}}",
        "{\"status\":429,\"error\":\"quota exceeded\"}",
        "upstream capacity exhausted; retry in 10 seconds",
    }) |body| {
        diagnostic.capture(429, body, null);
        try std.testing.expectEqualStrings(body, diagnostic.message[0..diagnostic.len]);
        const formatted = diagnostic.format(&buffer, error.ProviderFailure);
        try std.testing.expect(std.mem.indexOf(u8, formatted, "HTTP 429") != null);
        try std.testing.expect(std.mem.indexOf(u8, formatted, body) != null);
    }
    diagnostic.captureMessage(0, "upstream returned code 429", null);
    try std.testing.expect(std.mem.indexOf(u8, diagnostic.format(&buffer, error.ProviderFailure), "upstream returned code 429") != null);
    diagnostic.capture(429, "request rejected for secret-value", "secret-value");
    try std.testing.expectEqualStrings("request rejected for [已隐藏]", diagnostic.message[0..diagnostic.len]);
    diagnostic.capture(502, "<!DOCTYPE html><html>gateway error</html>", null);
    try std.testing.expectEqual(@as(usize, 0), diagnostic.len);
}

test "anthropic thinking signatures, cache_control, adjacent user/tool merge, and openai o3/reasoning serialization" {
    const a = std.testing.allocator;
    const calls = [_]provider.ToolCall{.{ .id = "call_1", .name = "run_command", .arguments = "{\"command\":\"ls\"}" }};
    const tools = [_]provider.ToolDefinition{.{ .tool = .run_command, .session_ids = &.{1} }};
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = "first" },
        .{
            .role = .assistant,
            .content = "checking",
            .thinking = "step 1",
            .thinking_signature = "sig_abc123",
            .redacted_thinking = "opaque_blob",
            .tool_calls = &calls,
        },
        .{ .role = .tool, .tool_call_id = "call_1", .content = "{\"status\":\"outcome_unknown\"}" },
        .{ .role = .user, .content = "steer follow-up" },
    };
    const ant = try requestBody(a, .anthropic, .{ .model = "claude-sonnet-4-5", .system = "stable system prompt", .messages = &msgs, .tools = &tools }, 32768);
    defer a.free(ant);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"cache_control\":{\"type\":\"ephemeral\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"type\":\"thinking\",\"thinking\":\"step 1\",\"signature\":\"sig_abc123\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"type\":\"redacted_thinking\",\"data\":\"opaque_blob\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ant, "\"is_error\":true") != null);
    // Adjacent tool + user messages merged into a single role:"user" turn!
    const parsed_ant = try std.json.parseFromSlice(std.json.Value, a, ant, .{});
    defer parsed_ant.deinit();
    try std.testing.expectEqual(@as(usize, 3), parsed_ant.value.object.get("messages").?.array.items.len);

    const oai = try requestBody(a, .openai_compat, .{ .model = "o3-mini", .system = "sys", .messages = &msgs, .tools = &tools, .max_output = 2048 }, 32768);
    defer a.free(oai);
    try std.testing.expect(std.mem.indexOf(u8, oai, "\"stream_options\":{\"include_usage\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai, "\"max_completion_tokens\":2048") != null);
    try std.testing.expect(std.mem.indexOf(u8, oai, "\"reasoning_content\":\"step 1\"") != null);
}

test "tool call reliability provider_http allows dotted historical call name and sanitizes wire name" {
    const a = std.testing.allocator;
    const calls = [_]provider.ToolCall{.{ .id = "call_dot", .name = "host.run_in_terminal", .arguments = "{}" }};
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = "run ls" },
        .{ .role = .assistant, .content = "", .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "call_dot", .content = "{\"error_code\":\"ToolNotInRequest\",\"suggested_tool\":\"host__run_uin_uterminal\"}" },
    };
    const req: provider.ChatRequest = .{ .model = "m", .system = "", .messages = &msgs };
    try validateToolMessages(req);
    for ([_]registry.Kind{ .openai_compat, .anthropic, .ollama }) |kind| {
        const body = try requestBody(a, kind, req, 32768);
        defer a.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"host_run_in_terminal\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"name\":\"host.run_in_terminal\"") == null);
    }
}

test "toolResultIsError checks top-level fields only and handles escaped strings" {
    try std.testing.expect(!toolResultIsError("{\"status\":\"succeeded\",\"items\":[{\"status\":\"failed\"}]}"));
    try std.testing.expect(!toolResultIsError("{\"ok\":true,\"nested\":{\"error\":\"not top-level\"}}"));
    try std.testing.expect(toolResultIsError("{\"status\":\"failed\"}"));
    try std.testing.expect(toolResultIsError("{\"error\":\"bad\\n\"}"));
    try std.testing.expect(toolResultIsError("{\"error\":{\"code\":500}}"));
    try std.testing.expect(!toolResultIsError("{\"error\":\"\"}"));
    try std.testing.expect(toolResultIsError("{\"targets\":[{\"error\":\"boom\"}]}"));
    try std.testing.expect(!toolResultIsError("{\"targets\":[{\"status\":\"succeeded\",\"items\":[{\"status\":\"failed\"}]}]}"));
    try std.testing.expect(!toolResultIsError("{\"targets\":{\"nested\":{\"status\":\"failed\"}}}"));
}
