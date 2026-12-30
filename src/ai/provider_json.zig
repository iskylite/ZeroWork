const std = @import("std");
const provider = @import("provider.zig");
const sse = @import("provider_sse.zig");

pub const JsonDeltaSink = *const fn (*anyopaque, provider.Delta) void;
pub const StreamKind = enum { openai_compat, anthropic, ollama };

/// 将常见 OpenAI-compatible SSE JSON 帧转换为统一 Provider.Delta。
pub const Adapter = struct {
    allocator: std.mem.Allocator,
    sink: JsonDeltaSink,
    sink_ctx: *anyopaque,
    stats: ?*provider.ChatStats = null,
    usage_seen: bool = false,
    input_usage_seen: bool = false,
    output_usage_seen: bool = false,
    failed: bool = false,
    terminal: bool = false,
    openai_text_deltas: usize = 0,
    openai_tool_call_deltas: usize = 0,
    openai_tool_plan_deltas: usize = 0,
    openai_next_index: u32 = 0,
    openai_last_index: u32 = 0,
    openai_has_tool: bool = false,
    openai_tool_ids: std.ArrayList(OpenAiToolSlot) = .empty,
    anthropic_stop: bool = false,
    anthropic_input: u32 = 0,
    anthropic_cache_read: u32 = 0,
    anthropic_cache_write: u32 = 0,
    anthropic_tools: std.ArrayList(AnthropicTool) = .empty,
    const OpenAiToolSlot = struct { id: []u8, index: u32 };
    const AnthropicUsage = struct {
        input_tokens: ?u32 = null,
        output_tokens: ?u32 = null,
        cache_read_input_tokens: ?u32 = null,
        cache_creation_input_tokens: ?u32 = null,
    };
    fn receiveAnthropicUsage(self: *Adapter, value: AnthropicUsage) void {
        const stats = self.stats orelse return;
        if (value.input_tokens) |n| {
            self.anthropic_input = n;
            self.input_usage_seen = true;
        }
        if (value.cache_read_input_tokens) |n| self.anthropic_cache_read = n;
        if (value.cache_creation_input_tokens) |n| self.anthropic_cache_write = n;
        // Anthropic splits total prompt input into three disjoint components.
        stats.input_tokens = self.anthropic_input +| self.anthropic_cache_read +| self.anthropic_cache_write;
        if (value.output_tokens) |n| {
            stats.output_tokens = n;
            self.output_usage_seen = true;
        }
        self.usage_seen = self.input_usage_seen and self.output_usage_seen;
    }
    const AnthropicTool = struct { block_index: u32 = 0, active: bool = false, arguments_seen: bool = false };

    const ProviderError = struct {
        message: ?[]const u8 = null,
        code: ?std.json.Value = null,
        status: ?std.json.Value = null,
        type: ?[]const u8 = null,
        detail: ?std.json.Value = null,
    };

    fn writeErrorValue(writer: *std.Io.Writer, value: std.json.Value) !void {
        switch (value) {
            .string, .number_string => |text| try writer.writeAll(text),
            else => try std.json.Stringify.value(value, .{}, writer),
        }
    }

    fn failProvider(self: *Adapter, failure: ProviderError) void {
        if (failure.code == null and failure.status == null and failure.type == null and failure.detail == null)
            return self.fail(failure.message orelse "provider error");
        var buffer: [4096]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.writeAll("服务端错误") catch {};
        if (failure.code) |value| {
            writer.writeAll(" ") catch {};
            writeErrorValue(&writer, value) catch {};
        }
        if (failure.status) |value| {
            writer.writeAll(" · status ") catch {};
            writeErrorValue(&writer, value) catch {};
        }
        if (failure.type) |value| writer.print(" · {s}", .{value}) catch {};
        if (failure.message) |value| writer.print(" · {s}", .{value}) catch {};
        if (failure.detail) |value| {
            writer.writeAll("\n") catch {};
            writeErrorValue(&writer, value) catch {};
        }
        self.fail(writer.buffered());
    }

    fn complete(self: *Adapter) void {
        if (self.failed or self.terminal) return;
        self.terminal = true;
        self.sink(self.sink_ctx, .done);
    }

    fn fail(self: *Adapter, message: []const u8) void {
        if (self.failed) return;
        self.failed = true;
        self.sink(self.sink_ctx, .{ .err = message });
    }

    pub fn init(allocator: std.mem.Allocator, sink: JsonDeltaSink, sink_ctx: *anyopaque) Adapter {
        return .{ .allocator = allocator, .sink = sink, .sink_ctx = sink_ctx };
    }

    pub fn deinit(self: *Adapter) void {
        self.anthropic_tools.deinit(self.allocator);
        for (self.openai_tool_ids.items) |slot| self.allocator.free(slot.id);
        self.openai_tool_ids.deinit(self.allocator);
    }

    pub fn receiveFrame(ctx: *anyopaque, frame: sse.Frame) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.receive(frame.data) catch |err| {
            std.log.warn("[ai-json] frame parse failed: {s}", .{@errorName(err)});
            self.emitError(err);
        };
    }

    pub fn receive(self: *Adapter, data: []const u8) !void {
        if (self.failed) return;
        if (std.mem.eql(u8, data, "[DONE]")) {
            if (!self.terminal) {
                @import("tool_trace.zig").emit(.{ .event = "provider_response_done", .protocol = "openai_compat", .text_deltas = self.openai_text_deltas, .tool_call_deltas = self.openai_tool_call_deltas, .tool_plan_deltas = self.openai_tool_plan_deltas });
                self.complete();
            }
            return;
        }
        const Payload = struct {
            choices: ?[]const struct {
                delta: ?struct {
                    content: ?[]const u8 = null,
                    reasoning_content: ?[]const u8 = null,
                    reasoning: ?[]const u8 = null,
                    tool_calls: ?[]const struct { id: ?[]const u8 = null, index: ?u32 = null, function: ?struct { name: ?[]const u8 = null, arguments: ?std.json.Value = null } = null } = null,
                } = null,
                finish_reason: ?[]const u8 = null,
            } = null,
            @"error": ?ProviderError = null,
            usage: ?struct { prompt_tokens: ?u32 = null, completion_tokens: ?u32 = null } = null,
        };
        var parsed = std.json.parseFromSlice(Payload, self.allocator, data, .{ .ignore_unknown_fields = true }) catch |err| {
            @import("tool_trace.zig").emit(.{ .event = "provider_parse_error", .protocol = "openai_compat", .reason = @errorName(err) });
            return err;
        };
        defer parsed.deinit();
        if (parsed.value.usage) |u| if (self.stats) |stats| {
            if (u.prompt_tokens) |v| {
                stats.input_tokens = v;
                self.input_usage_seen = true;
            }
            if (u.completion_tokens) |v| {
                stats.output_tokens = v;
                self.output_usage_seen = true;
            }
            self.usage_seen = self.input_usage_seen and self.output_usage_seen;
        };
        if (self.terminal) return;
        if (parsed.value.@"error") |failure| {
            self.failProvider(failure);
            return;
        }
        const choices = parsed.value.choices orelse return;
        if (choices.len == 0) return;
        const item = choices[0];
        if (item.delta) |delta| {
            if (delta.content) |text| {
                if (text.len != 0) self.openai_text_deltas += 1;
                self.sink(self.sink_ctx, .{ .text = text });
            }
            if (delta.reasoning_content orelse delta.reasoning) |thinking| self.sink(self.sink_ctx, .{ .thinking = thinking });
            if (delta.tool_calls) |calls| {
                self.openai_tool_call_deltas += calls.len;
                for (calls) |call| {
                    const call_id: ?[]const u8 = if (call.id) |id| (if (id.len != 0) id else null) else null;
                    const idx: u32 = if (call.index) |explicit| blk: {
                        self.openai_next_index = @max(self.openai_next_index, explicit +| 1);
                        self.openai_last_index = explicit;
                        self.openai_has_tool = true;
                        if (call_id) |cid| {
                            var exists = false;
                            for (self.openai_tool_ids.items) |slot| {
                                if (std.mem.eql(u8, slot.id, cid)) {
                                    exists = true;
                                    break;
                                }
                            }
                            if (!exists) {
                                const owned_id = try self.allocator.dupe(u8, cid);
                                errdefer self.allocator.free(owned_id);
                                try self.openai_tool_ids.append(self.allocator, .{ .id = owned_id, .index = explicit });
                            }
                        }
                        break :blk explicit;
                    } else if (call_id) |cid| blk: {
                        for (self.openai_tool_ids.items) |slot| {
                            if (std.mem.eql(u8, slot.id, cid)) {
                                self.openai_last_index = slot.index;
                                break :blk slot.index;
                            }
                        }
                        const assigned = self.openai_next_index;
                        self.openai_next_index +|= 1;
                        self.openai_last_index = assigned;
                        self.openai_has_tool = true;
                        const owned_id = try self.allocator.dupe(u8, cid);
                        errdefer self.allocator.free(owned_id);
                        try self.openai_tool_ids.append(self.allocator, .{ .id = owned_id, .index = assigned });
                        break :blk assigned;
                    } else if (self.openai_has_tool) self.openai_last_index else blk: {
                        self.openai_next_index = 1;
                        self.openai_last_index = 0;
                        self.openai_has_tool = true;
                        break :blk 0;
                    };
                    if (call.function) |function| {
                        const func_name: ?[]const u8 = if (function.name) |n| (if (n.len != 0) n else null) else null;
                        var owned_args: ?[]u8 = null;
                        defer if (owned_args) |buf| self.allocator.free(buf);
                        const arguments: []const u8 = if (function.arguments) |arg_val| switch (arg_val) {
                            .null => "",
                            .string => |s| s,
                            else => blk: {
                                owned_args = try std.json.Stringify.valueAlloc(self.allocator, arg_val, .{});
                                break :blk owned_args.?;
                            },
                        } else "";
                        self.openai_tool_plan_deltas += 1;
                        self.sink(self.sink_ctx, .{ .tool_plan = .{ .call_id = call_id, .index = idx, .name = func_name, .arguments = arguments } });
                    } else if (call_id != null) {
                        // Some gateways emit an initial frame carrying only id/type before function arrives.
                        self.openai_tool_plan_deltas += 1;
                        self.sink(self.sink_ctx, .{ .tool_plan = .{ .call_id = call_id, .index = idx, .name = null, .arguments = "" } });
                    }
                }
            }
        }
        if (item.finish_reason) |reason| {
            const known = std.mem.eql(u8, reason, "stop") or std.mem.eql(u8, reason, "tool_calls") or std.mem.eql(u8, reason, "function_call") or std.mem.eql(u8, reason, "length") or std.mem.eql(u8, reason, "content_filter");
            @import("tool_trace.zig").emit(.{ .event = "provider_response_finish", .protocol = "openai_compat", .finish_reason = if (known) reason else "other", .text_deltas = self.openai_text_deltas, .tool_call_deltas = self.openai_tool_call_deltas, .tool_plan_deltas = self.openai_tool_plan_deltas });
            if (std.mem.eql(u8, reason, "stop") or std.mem.eql(u8, reason, "tool_calls") or std.mem.eql(u8, reason, "function_call"))
                self.complete()
            else
                self.fail("provider stopped before a complete response");
        }
    }

    pub fn receiveAnthropic(self: *Adapter, data: []const u8) !void {
        if (self.failed or self.terminal) return;
        const Payload = struct {
            type: ?[]const u8 = null,
            index: u32 = 0,
            content_block: ?struct { type: ?[]const u8 = null, id: ?[]const u8 = null, name: ?[]const u8 = null, input: ?std.json.Value = null, text: ?[]const u8 = null, thinking: ?[]const u8 = null, signature: ?[]const u8 = null, data: ?[]const u8 = null } = null,
            delta: ?struct { type: ?[]const u8 = null, text: ?[]const u8 = null, thinking: ?[]const u8 = null, signature: ?[]const u8 = null, partial_json: ?[]const u8 = null, stop_reason: ?[]const u8 = null } = null,
            @"error": ?ProviderError = null,
            usage: ?AnthropicUsage = null,
            message: ?struct { usage: ?AnthropicUsage = null } = null,
        };
        var parsed = try std.json.parseFromSlice(Payload, self.allocator, data, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const value = parsed.value;
        if (value.message) |message| if (message.usage) |value_usage| self.receiveAnthropicUsage(value_usage);
        if (value.usage) |value_usage| self.receiveAnthropicUsage(value_usage);
        if (value.@"error") |failure| return self.failProvider(failure);
        const event = value.type orelse return error.MissingEventType;
        if (std.mem.eql(u8, event, "content_block_start")) {
            const block = value.content_block orelse return error.MissingContentBlock;
            const block_type = block.type orelse "";
            if (std.mem.eql(u8, block_type, "tool_use")) {
                for (self.anthropic_tools.items) |previous| if (previous.block_index == value.index) return error.DuplicateToolBlock;
                const slot = self.anthropic_tools.items.len;
                try self.anthropic_tools.append(self.allocator, .{ .block_index = value.index, .active = true });
                const id = block.id orelse return error.MissingToolCallId;
                const name = block.name orelse return error.MissingToolName;
                self.sink(self.sink_ctx, .{ .tool_plan = .{ .call_id = id, .name = name, .index = @intCast(slot), .arguments = "" } });
                if (block.input) |input| {
                    if (input != .object) return error.InvalidToolArguments;
                    if (input.object.count() != 0) {
                        const encoded = try std.json.Stringify.valueAlloc(self.allocator, input, .{});
                        defer self.allocator.free(encoded);
                        self.anthropic_tools.items[slot].arguments_seen = true;
                        self.sink(self.sink_ctx, .{ .tool_plan = .{ .call_id = null, .index = @intCast(slot), .arguments = encoded } });
                    }
                }
            } else if (std.mem.eql(u8, block_type, "thinking")) {
                if (block.thinking) |thinking| if (thinking.len != 0) self.sink(self.sink_ctx, .{ .thinking = thinking });
                if (block.signature) |sig| if (sig.len != 0) self.sink(self.sink_ctx, .{ .thinking_signature = sig });
            } else if (std.mem.eql(u8, block_type, "redacted_thinking")) {
                if (block.data) |redacted| if (redacted.len != 0) self.sink(self.sink_ctx, .{ .redacted_thinking = redacted });
            } else if (block.text) |text| if (text.len != 0) {
                self.openai_text_deltas += 1;
                self.sink(self.sink_ctx, .{ .text = text });
            };
        } else if (std.mem.eql(u8, event, "content_block_delta")) {
            if (value.delta) |delta| {
                if (delta.text) |text| {
                    if (text.len != 0) self.openai_text_deltas += 1;
                    self.sink(self.sink_ctx, .{ .text = text });
                }
                if (delta.thinking) |thinking| self.sink(self.sink_ctx, .{ .thinking = thinking });
                if (delta.signature) |sig| if (sig.len != 0) self.sink(self.sink_ctx, .{ .thinking_signature = sig });
                if (delta.partial_json) |partial| {
                    var found = false;
                    for (self.anthropic_tools.items, 0..) |*tool, index| {
                        if (tool.block_index != value.index or !tool.active) continue;
                        if (partial.len != 0) {
                            tool.arguments_seen = true;
                            self.sink(self.sink_ctx, .{ .tool_plan = .{ .call_id = null, .index = @intCast(index), .arguments = partial } });
                        }
                        found = true;
                        break;
                    }
                    if (!found) return error.OrphanToolArguments;
                }
            }
        } else if (std.mem.eql(u8, event, "content_block_stop")) {
            for (self.anthropic_tools.items, 0..) |*tool, index| {
                if (tool.block_index != value.index) continue;
                if (!tool.active) return error.DuplicateToolBlockStop;
                tool.active = false;
                if (!tool.arguments_seen) self.sink(self.sink_ctx, .{ .tool_plan = .{ .call_id = null, .index = @intCast(index), .arguments = "{}" } });
                break;
            }
        } else if (std.mem.eql(u8, event, "message_delta")) {
            if (value.delta) |delta| if (delta.stop_reason) |reason| {
                if (std.mem.eql(u8, reason, "end_turn") or std.mem.eql(u8, reason, "tool_use") or std.mem.eql(u8, reason, "stop_sequence") or
                    (std.mem.eql(u8, reason, "max_tokens") and self.anthropic_tools.items.len == 0 and self.openai_text_deltas != 0))
                {
                    self.anthropic_stop = true;
                } else self.fail("anthropic stopped before a complete response");
            };
        } else if (std.mem.eql(u8, event, "message_stop")) {
            for (self.anthropic_tools.items) |tool| if (tool.active) return error.IncompleteToolBlock;
            if (!self.anthropic_stop) return error.MissingStopReason;
            self.complete();
        }
    }

    fn emitError(self: *Adapter, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        self.fail(std.fmt.bufPrint(&buffer, "invalid provider JSON · {s}", .{@errorName(err)}) catch @errorName(err));
    }
};

/// 组合 SSE 分帧与 JSON delta 解码，供 HTTP body reader 逐块喂入。
pub const Stream = struct {
    decoder: sse.Decoder,
    adapter: Adapter,
    kind: StreamKind = .openai_compat,
    line_buffer: std.ArrayListUnmanaged(u8),
    ollama_done: bool = false,
    stats: provider.ChatStats = .{},
    ollama_call_count: u32 = 0,
    ollama_request_id: u64 = 0,
    var next_ollama_request: std.atomic.Value(u64) = .init(1);

    pub fn init(allocator: std.mem.Allocator, sink: JsonDeltaSink, sink_ctx: *anyopaque) Stream {
        return initWithKind(allocator, .openai_compat, sink, sink_ctx);
    }

    pub fn initWithKind(allocator: std.mem.Allocator, kind: StreamKind, sink: JsonDeltaSink, sink_ctx: *anyopaque) Stream {
        var stream: Stream = undefined;
        stream.decoder = sse.Decoder.init(allocator);
        stream.adapter = Adapter.init(allocator, sink, sink_ctx);
        stream.kind = kind;
        stream.line_buffer = .empty;
        stream.stats = .{};
        stream.ollama_done = false;
        stream.ollama_call_count = 0;
        stream.ollama_request_id = next_ollama_request.fetchAdd(1, .monotonic);
        return stream;
    }

    pub fn deinit(self: *Stream) void {
        self.decoder.deinit();
        self.adapter.deinit();
        self.line_buffer.deinit(self.adapter.allocator);
        self.* = undefined;
    }

    pub fn feed(self: *Stream, bytes: []const u8) !void {
        if (self.kind == .ollama) return self.feedOllama(bytes);
        self.adapter.stats = &self.stats;
        try self.decoder.feed(bytes, Stream.receiveFrame, self);
    }

    pub fn finish(self: *Stream) !void {
        if (self.kind == .ollama) {
            if (self.line_buffer.items.len != 0) try self.receiveOllama(self.line_buffer.items);
            self.line_buffer.clearRetainingCapacity();
            if (!self.ollama_done and !self.adapter.failed) self.adapter.fail("ollama stream ended without done");
            return;
        }
        self.adapter.stats = &self.stats;
        try self.decoder.finish(Stream.receiveFrame, self);
        if (!self.adapter.terminal and !self.adapter.failed) self.adapter.fail("provider stream ended without completion");
    }

    fn feedOllama(self: *Stream, bytes: []const u8) !void {
        var remaining = bytes;
        while (remaining.len != 0) {
            const index = std.mem.indexOfScalar(u8, remaining, '\n');
            const count = index orelse remaining.len;
            if (self.line_buffer.items.len + count > 1024 * 1024) return error.ProviderLineTooLarge;
            try self.line_buffer.appendSlice(self.adapter.allocator, remaining[0..count]);
            if (index == null) break;
            const trimmed = std.mem.trim(u8, self.line_buffer.items, " \t\r");
            if (trimmed.len != 0) try self.receiveOllama(trimmed);
            self.line_buffer.clearRetainingCapacity();
            remaining = remaining[count + 1 ..];
        }
    }

    fn receiveOllama(self: *Stream, data: []const u8) !void {
        if (self.adapter.failed or self.adapter.terminal) return;
        const Payload = struct {
            message: ?struct {
                content: ?[]const u8 = null,
                thinking: ?[]const u8 = null,
                tool_calls: ?[]const struct { id: ?[]const u8 = null, function: struct { index: ?u32 = null, name: []const u8, arguments: std.json.Value } } = null,
            } = null,
            done_reason: ?[]const u8 = null,
            done: bool = false,
            error_message: ?[]const u8 = null,
            @"error": ?[]const u8 = null,
            eval_count: ?u32 = null,
            prompt_eval_count: ?u32 = null,
        };
        var parsed = std.json.parseFromSlice(Payload, self.adapter.allocator, data, .{ .ignore_unknown_fields = true }) catch |err| {
            self.ollama_done = true;
            self.adapter.emitError(err);
            return;
        };
        defer parsed.deinit();
        if (parsed.value.prompt_eval_count) |v| {
            self.stats.input_tokens = v;
            self.adapter.input_usage_seen = true;
        }
        if (parsed.value.eval_count) |v| {
            self.stats.output_tokens = v;
            self.adapter.output_usage_seen = true;
        }
        self.adapter.usage_seen = self.adapter.input_usage_seen and self.adapter.output_usage_seen;
        if (parsed.value.@"error" orelse parsed.value.error_message) |message| {
            self.ollama_done = true;
            self.adapter.fail(message);
            return;
        }
        if (parsed.value.message) |message| {
            if (message.content) |text| if (text.len != 0) self.adapter.sink(self.adapter.sink_ctx, .{ .text = text });
            if (message.thinking) |thinking| if (thinking.len != 0) self.adapter.sink(self.adapter.sink_ctx, .{ .thinking = thinking });
            if (message.tool_calls) |calls| for (calls) |call| {
                if (call.function.arguments != .object) {
                    self.ollama_done = true;
                    self.adapter.emitError(error.InvalidToolArguments);
                    return;
                }
                const index = call.function.index orelse self.ollama_call_count;
                var id_buffer: [96]u8 = undefined;
                // Native Ollama usually has no ID. Use a monotonic per-request
                // host correlation ID so duplicate function.index=0 calls never collide.
                const id = call.id orelse try std.fmt.bufPrint(&id_buffer, "ollama-{d}-{d}", .{ self.ollama_request_id, self.ollama_call_count });
                const arguments = try std.json.Stringify.valueAlloc(self.adapter.allocator, call.function.arguments, .{});
                defer self.adapter.allocator.free(arguments);
                self.adapter.sink(self.adapter.sink_ctx, .{ .tool_plan = .{ .call_id = id, .name = call.function.name, .index = index, .arguments = arguments } });
                self.ollama_call_count +|= 1;
            };
        }
        if (parsed.value.done and !self.ollama_done) {
            self.ollama_done = true;
            if (parsed.value.done_reason) |reason| {
                if (!std.mem.eql(u8, reason, "stop"))
                    return self.adapter.fail("ollama stopped before a complete response");
            }
            self.adapter.complete();
        }
    }

    fn receiveFrame(ctx: *anyopaque, frame: sse.Frame) void {
        const self: *Stream = @ptrCast(@alignCast(ctx));
        if (self.kind == .anthropic) {
            self.adapter.receiveAnthropic(frame.data) catch |err| self.adapter.emitError(err);
        } else {
            self.adapter.receive(frame.data) catch |err| self.adapter.emitError(err);
        }
    }
};

test "json delta adapter parses real mimo stream frames" {
    // Regression fixture: frames captured verbatim from the mimo-v2.6-flash
    // live stream (round-6 diagnostics). If one of these fails to parse,
    // the AI turn fails with StreamCallbackFailed("invalid provider JSON").
    const Capture = struct {
        text: usize = 0,
        thinking: usize = 0,
        done: bool = false,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .text => self.text += 1,
                .thinking => self.thinking += 1,
                .done => self.done = true,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
    defer adapter.deinit();
    // First frame: empty content, role set, everything null.
    try adapter.receive("{\"id\":\"9ec57133-0712\",\"choices\":[{\"delta\":{\"content\":\"\",\"role\":\"assistant\",\"tool_calls\":null,\"reasoning_content\":null},\"finish_reason\":null,\"index\":0}],\"created\":1791744564,\"model\":\"mimo-v2.6-flash\",\"object\":\"chat.completion.chunk\"}");
    // Reasoning frame: content null, reasoning_content set.
    try adapter.receive("{\"id\":\"9ec57133\",\"choices\":[{\"delta\":{\"content\":null,\"role\":null,\"tool_calls\":null,\"reasoning_content\":\",\"},\"finish_reason\":null,\"index\":0}],\"created\":1791744564,\"model\":\"mimo-v2.6-flash\",\"object\":\"chat.completion.chunk\"}");
    // Content frame.
    try adapter.receive("{\"id\":\"9ec57133\",\"choices\":[{\"delta\":{\"content\":\"Hello!\",\"role\":null,\"tool_calls\":null,\"reasoning_content\":null},\"finish_reason\":null,\"index\":0}],\"created\":1791744564,\"model\":\"mimo-v2.6-flash\",\"object\":\"chat.completion.chunk\"}");
    // Stop frame with usage null.
    try adapter.receive("{\"id\":\"9ec57133\",\"choices\":[{\"delta\":{\"content\":null,\"role\":null,\"tool_calls\":null,\"reasoning_content\":null},\"finish_reason\":\"stop\",\"index\":0}],\"created\":1791744677,\"model\":\"mimo-v2.6-flash\",\"object\":\"chat.completion.chunk\",\"usage\":null}");
    // Usage frame with nested objects and empty choices.
    try adapter.receive("{\"id\":\"9ec57133\",\"choices\":[],\"created\":1791744677,\"model\":\"mimo-v2.6-flash\",\"object\":\"chat.completion.chunk\",\"usage\":{\"completion_tokens\":202,\"prompt_tokens\":8,\"total_tokens\":210,\"completion_tokens_details\":{\"reasoning_tokens\":167},\"prompt_tokens_details\":{\"cached_tokens\":0}}}");
    try adapter.receive("[DONE]");
    try std.testing.expect(capture.done);
    try std.testing.expect(capture.text >= 1);
    try std.testing.expect(capture.thinking >= 1);
}

test "json delta adapter maps content and finish" {
    const Capture = struct {
        count: usize = 0,
        done: bool = false,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .text => self.count += 1,
                .done => self.done = true,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
    defer adapter.deinit();
    try adapter.receive("{\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}");
    try adapter.receive("{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}");
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expect(capture.done);
}

test "anthropic delta adapter maps message stream" {
    const Capture = struct {
        text_count: usize = 0,
        done: bool = false,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .text => self.text_count += 1,
                .done => self.done = true,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
    defer adapter.deinit();
    try adapter.receiveAnthropic("{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"hi\"}}");
    try adapter.receiveAnthropic("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}");
    try adapter.receiveAnthropic("{\"type\":\"message_stop\"}");
    try std.testing.expectEqual(@as(usize, 1), capture.text_count);
    try std.testing.expect(capture.done);
}

test "anthropic stream routes SSE frames to Anthropic decoder" {
    const Capture = struct {
        text_count: usize = 0,
        done: bool = false,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .text => self.text_count += 1,
                .done => self.done = true,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var stream = Stream.initWithKind(std.testing.allocator, .anthropic, Capture.receive, &capture);
    defer stream.deinit();
    try stream.feed("data: {\"type\":\"content_block_delta\",\"delta\":{\"text\":\"hi\"}}\n\n");
    try stream.feed("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n");
    try stream.feed("data: {\"type\":\"message_stop\"}\n\n");
    try std.testing.expectEqual(@as(usize, 1), capture.text_count);
    try std.testing.expect(capture.done);
}

test "json stream combines fragmented SSE frames" {
    const Capture = struct {
        text_count: usize = 0,
        done: bool = false,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .text => self.text_count += 1,
                .done => self.done = true,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var stream = Stream.init(std.testing.allocator, Capture.receive, &capture);
    defer stream.deinit();
    try stream.feed("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n");
    try stream.feed("data: [DONE]\n\n");
    try stream.finish();
    try std.testing.expectEqual(@as(usize, 1), capture.text_count);
    try std.testing.expect(capture.done);
}

test "ollama NDJSON handles fragmented utf8, thinking, usage and one finish" {
    const Capture = struct {
        text: usize = 0,
        thinking: usize = 0,
        done: usize = 0,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (delta) {
                .text => self.text += 1,
                .thinking => self.thinking += 1,
                .done => self.done += 1,
                else => {},
            }
        }
    };
    var capture: Capture = .{};
    var stream = Stream.initWithKind(std.testing.allocator, .ollama, Capture.receive, &capture);
    defer stream.deinit();
    const payload = "{\"message\":{\"content\":\"世界\",\"thinking\":\"考\"},\"done\":false}\n{\"done\":true,\"eval_count\":3,\"prompt_eval_count\":2}\n";
    for (payload) |byte| try stream.feed(&.{byte});
    try stream.finish();
    try std.testing.expectEqual(@as(usize, 1), capture.text);
    try std.testing.expectEqual(@as(u32, 2), stream.stats.input_tokens);
    try std.testing.expectEqual(@as(u32, 3), stream.stats.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), capture.thinking);
    try std.testing.expectEqual(@as(usize, 1), capture.done);
}

test "ollama NDJSON exposes provider error and missing done" {
    const Capture = struct {
        errors: usize = 0,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (delta == .err) self.errors += 1;
        }
    };
    var capture: Capture = .{};
    var stream = Stream.initWithKind(std.testing.allocator, .ollama, Capture.receive, &capture);
    defer stream.deinit();
    try stream.feed("{\"error\":\"bad model\"}\n");
    try stream.finish();
    try std.testing.expectEqual(@as(usize, 1), capture.errors);
}

test "SSE usage preserves OpenAI and Anthropic actual token counts" {
    const Sink = struct {
        fn receive(_: *anyopaque, _: provider.Delta) void {}
    };
    var openai = Stream.initWithKind(std.testing.allocator, .openai_compat, Sink.receive, undefined);
    defer openai.deinit();
    try openai.feed("data: {\"choices\":[],\"usage\":{\"prompt_tokens\":2,\"completion_tokens\":3}}\n\n");
    try std.testing.expectEqual(@as(u32, 2), openai.stats.input_tokens);
    try std.testing.expectEqual(@as(u32, 3), openai.stats.output_tokens);
    var anthropic = Stream.initWithKind(std.testing.allocator, .anthropic, Sink.receive, undefined);
    defer anthropic.deinit();
    try anthropic.feed("data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":2,\"output_tokens\":0}}}\n\n");
    try anthropic.feed("data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":3}}\n\n");
    try std.testing.expectEqual(@as(u32, 2), anthropic.stats.input_tokens);
    try std.testing.expectEqual(@as(u32, 3), anthropic.stats.output_tokens);
}

test "stream usage requires both token fields and preserves partial reports across frames" {
    const Sink = struct {
        fn receive(_: *anyopaque, _: provider.Delta) void {}
    };
    const cases = [_]struct { kind: StreamKind, empty: []const u8, input: []const u8, output: []const u8 }{
        .{ .kind = .openai_compat, .empty = "data: {\"usage\":{}}\n\n", .input = "data: {\"usage\":{\"prompt_tokens\":7}}\n\n", .output = "data: {\"usage\":{\"completion_tokens\":0}}\n\n" },
        .{ .kind = .anthropic, .empty = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{}}}\n\n", .input = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":7}}}\n\n", .output = "data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":0}}\n\n" },
        .{ .kind = .ollama, .empty = "{}\n", .input = "{\"prompt_eval_count\":7}\n", .output = "{\"eval_count\":0}\n" },
    };
    for (cases) |case| {
        var stream = Stream.initWithKind(std.testing.allocator, case.kind, Sink.receive, undefined);
        defer stream.deinit();
        try stream.feed(case.empty);
        try std.testing.expect(!stream.adapter.usage_seen);
        try stream.feed(case.input);
        try std.testing.expect(!stream.adapter.usage_seen);
        try stream.feed(case.output);
        try std.testing.expect(stream.adapter.usage_seen);
        try std.testing.expectEqual(@as(u32, 7), stream.stats.input_tokens);
        try std.testing.expectEqual(@as(u32, 0), stream.stats.output_tokens);

        var output_only = Stream.initWithKind(std.testing.allocator, case.kind, Sink.receive, undefined);
        defer output_only.deinit();
        try output_only.feed(case.output);
        try std.testing.expect(!output_only.adapter.usage_seen);
    }
}

test "Ollama missing termination and bounded lines" {
    const Sink = struct {
        errors: usize = 0,
        fn receive(ctx: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (delta == .err) self.errors += 1;
        }
    };
    var sink: Sink = .{};
    var stream = Stream.initWithKind(std.testing.allocator, .ollama, Sink.receive, &sink);
    defer stream.deinit();
    try stream.feed("{\"message\":{\"content\":\"ok\"}}\n");
    try stream.finish();
    try std.testing.expectEqual(@as(usize, 1), sink.errors);
    const oversized = try std.testing.allocator.alloc(u8, 1024 * 1024 + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(error.ProviderLineTooLarge, stream.feed(oversized));
}

const NativeToolCapture = struct {
    id: [256]u8 = undefined,
    id_len: usize = 0,
    name: [64]u8 = undefined,
    name_len: usize = 0,
    arguments: [2048]u8 = undefined,
    argument_len: usize = 0,
    tool_events: usize = 0,
    index: u32 = 999,
    done: usize = 0,
    errors: usize = 0,
    fn receive(raw: *anyopaque, delta: provider.Delta) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (delta) {
            .tool_plan => |call| {
                self.tool_events += 1;
                self.index = call.index;
                if (call.call_id) |id| {
                    self.id_len = id.len;
                    @memcpy(self.id[0..id.len], id);
                }
                if (call.name) |name| {
                    self.name_len = name.len;
                    @memcpy(self.name[0..name.len], name);
                }
                @memcpy(self.arguments[self.argument_len..][0..call.arguments.len], call.arguments);
                self.argument_len += call.arguments.len;
            },
            .done => self.done += 1,
            .err => self.errors += 1,
            else => {},
        }
    }
};

test "Anthropic fragmented tool stream preserves original identity and waits for message_stop" {
    var capture: NativeToolCapture = .{};
    var stream = Stream.initWithKind(std.testing.allocator, .anthropic, NativeToolCapture.receive, &capture);
    defer stream.deinit();
    const start = "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":42,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_original\",\"name\":\"unknown_tool\",\"input\":{}}}\n\n";
    for (start) |byte| try stream.feed(&.{byte});
    try stream.feed("data: {\"type\":\"content_block_delta\",\"index\":42,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"session_ids\\\":[101],\"}}\n\n");
    try stream.feed("data: {\"type\":\"content_block_delta\",\"index\":42,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"command\\\":\\\"pwd\\\"}\"}}\n\n");
    try stream.feed("data: {\"type\":\"content_block_stop\",\"index\":42}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n");
    try std.testing.expectEqual(@as(usize, 0), capture.done);
    try stream.feed("data: {\"type\":\"message_stop\"}\n\n");
    try stream.finish();
    try std.testing.expectEqualStrings("toolu_original", capture.id[0..capture.id_len]);
    try std.testing.expectEqualStrings("unknown_tool", capture.name[0..capture.name_len]);
    try std.testing.expectEqualStrings("{\"session_ids\":[101],\"command\":\"pwd\"}", capture.arguments[0..capture.argument_len]);
    try std.testing.expectEqual(@as(u32, 0), capture.index);
    try std.testing.expectEqual(@as(usize, 1), capture.done);
    try std.testing.expectEqual(@as(usize, 0), capture.errors);
}

test "native incomplete tool responses fail without a completion event" {
    const cases = [_]struct { kind: StreamKind, wire: []const u8 }{
        .{ .kind = .anthropic, .wire = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"call\",\"name\":\"run_command\",\"input\":{}}}\n\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"partial_json\":\"{partial\"}}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n" },
        .{ .kind = .anthropic, .wire = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" },
        .{ .kind = .ollama, .wire = "{\"message\":{\"tool_calls\":[{\"function\":{\"name\":\"run_command\",\"arguments\":{}}}]},\"done\":false}\n" },
        .{ .kind = .ollama, .wire = "{\"message\":{\"content\":\"partial\"},\"done\":true,\"done_reason\":\"length\"}\n" },
    };
    for (cases) |case| {
        var capture: NativeToolCapture = .{};
        var stream = Stream.initWithKind(std.testing.allocator, case.kind, NativeToolCapture.receive, &capture);
        defer stream.deinit();
        try stream.feed(case.wire);
        try stream.finish();
        try std.testing.expectEqual(@as(usize, 0), capture.done);
        try std.testing.expectEqual(@as(usize, 1), capture.errors);
    }
}

test "Ollama native object tools preserve supplied ID and use unique host IDs when absent" {
    var first: NativeToolCapture = .{};
    var second: NativeToolCapture = .{};
    for ([_]*NativeToolCapture{ &first, &second }) |capture| {
        var stream = Stream.initWithKind(std.testing.allocator, .ollama, NativeToolCapture.receive, capture);
        defer stream.deinit();
        const wire = "{\"message\":{\"tool_calls\":[{\"function\":{\"index\":0,\"name\":\"unknown_tool\",\"arguments\":{\"session_ids\":[101]}}}]},\"done\":false}\n{\"done\":true,\"done_reason\":\"stop\"}\n";
        for (wire) |byte| try stream.feed(&.{byte});
        try stream.finish();
        try std.testing.expectEqualStrings("{\"session_ids\":[101]}", capture.arguments[0..capture.argument_len]);
        try std.testing.expectEqualStrings("unknown_tool", capture.name[0..capture.name_len]);
        try std.testing.expectEqual(@as(usize, 1), capture.done);
        try std.testing.expectEqual(@as(usize, 0), capture.errors);
    }
    try std.testing.expect(!std.mem.eql(u8, first.id[0..first.id_len], second.id[0..second.id_len]));
    var actual: NativeToolCapture = .{};
    var stream = Stream.initWithKind(std.testing.allocator, .ollama, NativeToolCapture.receive, &actual);
    defer stream.deinit();
    try stream.feed("{\"message\":{\"tool_calls\":[{\"id\":\"provider-original\",\"function\":{\"name\":\"read_terminal\",\"arguments\":{}}}]},\"done\":true}\n");
    try stream.finish();
    try std.testing.expectEqualStrings("provider-original", actual.id[0..actual.id_len]);
}

test "json delta adapter response metadata counts text and original tool deltas" {
    const Sink = struct {
        fn receive(_: *anyopaque, _: provider.Delta) void {}
    };
    var adapter = Adapter.init(std.testing.allocator, Sink.receive, undefined);
    defer adapter.deinit();
    try adapter.receive("{\"choices\":[{\"delta\":{\"content\":\"checking\"}}]}");
    try adapter.receive("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"original\",\"function\":{\"name\":\"read_terminal\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}");
    try std.testing.expectEqual(@as(usize, 1), adapter.openai_text_deltas);
    try std.testing.expectEqual(@as(usize, 1), adapter.openai_tool_call_deltas);
    try std.testing.expectEqual(@as(usize, 1), adapter.openai_tool_plan_deltas);
    try std.testing.expect(adapter.terminal);
}

test "context usage Anthropic cached input is normalized once across partial and repeated frames" {
    const Sink = struct {
        fn receive(_: *anyopaque, _: provider.Delta) void {}
    };
    var stream = Stream.initWithKind(std.testing.allocator, .anthropic, Sink.receive, undefined);
    defer stream.deinit();
    const start = "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":2,\"cache_read_input_tokens\":10000,\"cache_creation_input_tokens\":2000,\"output_tokens\":0}}}\n\n";
    try stream.feed(start);
    try stream.feed(start);
    try stream.feed("data: {\"type\":\"message_delta\",\"usage\":{\"output_tokens\":3}}\n\n");
    try std.testing.expectEqual(@as(u32, 12002), stream.stats.input_tokens);
    try std.testing.expectEqual(@as(u32, 3), stream.stats.output_tokens);
}

test "all streaming protocols accept more than sixteen calls in one response" {
    const a = std.testing.allocator;
    const Capture = struct {
        calls: usize = 0,
        done: bool = false,
        fn receive(raw: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (delta) {
                .tool_plan => |call| if (call.call_id != null) {
                    self.calls += 1;
                },
                .done => self.done = true,
                else => {},
            }
        }
    };
    for ([_]StreamKind{ .openai_compat, .anthropic, .ollama }) |kind| {
        var capture: Capture = .{};
        var stream = Stream.initWithKind(a, kind, Capture.receive, &capture);
        defer stream.deinit();
        for (0..20) |index| {
            const id = try std.fmt.allocPrint(a, "call-{d}", .{index});
            defer a.free(id);
            const payload = switch (kind) {
                .openai_compat => try std.json.Stringify.valueAlloc(a, .{ .choices = .{.{ .delta = .{ .tool_calls = .{.{ .index = index, .id = id, .function = .{ .name = "read_terminal", .arguments = "{}" } }} } }} }, .{}),
                .anthropic => try std.json.Stringify.valueAlloc(a, .{ .type = "content_block_start", .index = index, .content_block = .{ .type = "tool_use", .id = id, .name = "read_terminal" } }, .{}),
                .ollama => try std.json.Stringify.valueAlloc(a, .{ .message = .{ .tool_calls = .{.{ .function = .{ .name = "read_terminal", .arguments = struct {}{} } }} }, .done = false }, .{}),
            };
            defer a.free(payload);
            const frame = if (kind == .ollama) try std.fmt.allocPrint(a, "{s}\n", .{payload}) else try std.fmt.allocPrint(a, "data: {s}\n\n", .{payload});
            defer a.free(frame);
            try stream.feed(frame);
            if (kind == .anthropic) {
                const stop = try std.fmt.allocPrint(a, "data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
                defer a.free(stop);
                try stream.feed(stop);
            }
        }
        try stream.feed(switch (kind) {
            .openai_compat => "data: [DONE]\n\n",
            .anthropic => "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n",
            .ollama => "{\"done\":true,\"done_reason\":\"stop\"}\n",
        });
        try stream.finish();
        try std.testing.expectEqual(@as(usize, 20), capture.calls);
        try std.testing.expect(capture.done and !stream.adapter.failed);
    }
}

test "stream provider errors retain numeric and string codes and messages" {
    const Capture = struct {
        buffer: [4096]u8 = undefined,
        len: usize = 0,
        fn receive(raw: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (delta == .err) {
                self.len = @min(delta.err.len, self.buffer.len);
                @memcpy(self.buffer[0..self.len], delta.err[0..self.len]);
            }
        }
    };
    for ([_][]const u8{
        "{\"error\":{\"code\":429,\"message\":\"quota exceeded\"}}",
        "{\"error\":{\"code\":\"429\",\"message\":\"quota exceeded\"}}",
    }) |frame| {
        var capture: Capture = .{};
        var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
        defer adapter.deinit();
        try adapter.receive(frame);
        try std.testing.expectEqualStrings("服务端错误 429 · quota exceeded", capture.buffer[0..capture.len]);
    }
    var capture: Capture = .{};
    var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
    defer adapter.deinit();
    try adapter.receiveAnthropic("{\"type\":\"error\",\"error\":{\"message\":\"busy\"}}");
    try std.testing.expectEqualStrings("busy", capture.buffer[0..capture.len]);
}

test "stream provider errors preserve all details and the first failure" {
    const Capture = struct {
        buffer: [4096]u8 = undefined,
        len: usize = 0,
        deltas: usize = 0,
        fn receive(raw: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.deltas += 1;
            if (delta == .err) {
                self.len = @min(delta.err.len, self.buffer.len);
                @memcpy(self.buffer[0..self.len], delta.err[0..self.len]);
            }
        }
    };
    for ([_][]const u8{
        "{\"error\":{\"code\":\"quota\",\"status\":429,\"type\":\"rate_limit\",\"message\":\"capacity exhausted\",\"detail\":\"retry later\"}}",
        "{\"error\":{\"code\":\"quota\",\"status\":\"429\",\"type\":\"rate_limit\",\"message\":\"capacity exhausted\",\"detail\":{\"retry_after\":30}}}",
    }, 0..) |frame, index| {
        var capture: Capture = .{};
        var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
        defer adapter.deinit();
        if (index == 0) try adapter.receive(frame) else try adapter.receiveAnthropic(frame);
        const message = capture.buffer[0..capture.len];
        try std.testing.expect(std.mem.indexOf(u8, message, "quota · status 429 · rate_limit · capacity exhausted") != null);
        try std.testing.expect(std.mem.indexOf(u8, message, if (index == 0) "retry later" else "\"retry_after\":30") != null);
        try adapter.receive("{\"choices\":[{\"delta\":{\"content\":\"late content\"}}]}");
        try adapter.receive("[DONE]");
        try std.testing.expectEqual(@as(usize, 1), capture.deltas);
    }
    var capture: Capture = .{};
    var adapter = Adapter.init(std.testing.allocator, Capture.receive, &capture);
    defer adapter.deinit();
    try adapter.receive("{\"error\":{\"code\":429,\"detail\":\"quota exhausted\"}}");
    try std.testing.expectEqualStrings("服务端错误 429\nquota exhausted", capture.buffer[0..capture.len]);
    var parser_capture: Capture = .{};
    var parser = Adapter.init(std.testing.allocator, Capture.receive, &parser_capture);
    defer parser.deinit();
    parser.emitError(error.UnexpectedToken);
    try std.testing.expectEqualStrings("invalid provider JSON · UnexpectedToken", parser_capture.buffer[0..parser_capture.len]);
}

test "tool call reliability stream handles empty id name continuation omitted index object args and empty Anthropic partial_json" {
    const a = std.testing.allocator;
    const Event = struct {
        index: u32,
        call_id: ?[]const u8 = null,
        name: ?[]const u8 = null,
        arguments: []const u8 = "",
    };
    const Capture = struct {
        arena: std.heap.ArenaAllocator,
        events: std.ArrayList(Event) = .empty,
        done: usize = 0,
        errors: usize = 0,
        fn receive(raw: *anyopaque, delta: provider.Delta) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const alloc = self.arena.allocator();
            switch (delta) {
                .tool_plan => |call| {
                    self.events.append(alloc, .{
                        .index = call.index,
                        .call_id = if (call.call_id) |cid| alloc.dupe(u8, cid) catch null else null,
                        .name = if (call.name) |n| alloc.dupe(u8, n) catch null else null,
                        .arguments = alloc.dupe(u8, call.arguments) catch "",
                    }) catch {};
                },
                .done => self.done += 1,
                .err => self.errors += 1,
                else => {},
            }
        }
    };
    // 1. OpenAI-compat: empty id/name on continuation chunks normalized to null,
    //    omitted index on concurrent calls allocated distinct indices, function:null initial frame,
    //    and non-standard JSON object arguments stringified cleanly.
    {
        var capture: Capture = .{ .arena = std.heap.ArenaAllocator.init(a) };
        defer capture.arena.deinit();
        var stream = Stream.initWithKind(a, .openai_compat, Capture.receive, &capture);
        defer stream.deinit();
        try stream.feed(
            "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_a\",\"function\":null}]}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"\",\"function\":{\"name\":\"read_terminal\",\"arguments\":\"\"}}]}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"\",\"function\":{\"name\":\"\",\"arguments\":{\"session_ids\":[101]}}}]}}]}\n\n" ++
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"call_b\",\"function\":{\"name\":\"read_terminal\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
                "data: [DONE]\n\n",
        );
        try stream.finish();
        try std.testing.expectEqual(@as(usize, 0), capture.errors);
        try std.testing.expectEqual(@as(usize, 1), capture.done);
        try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
        try std.testing.expectEqual(@as(u32, 0), capture.events.items[0].index);
        try std.testing.expectEqualStrings("call_a", capture.events.items[0].call_id.?);
        try std.testing.expect(capture.events.items[0].name == null);
        try std.testing.expectEqual(@as(u32, 0), capture.events.items[1].index);
        try std.testing.expect(capture.events.items[1].call_id == null);
        try std.testing.expectEqualStrings("read_terminal", capture.events.items[1].name.?);
        try std.testing.expectEqual(@as(u32, 0), capture.events.items[2].index);
        try std.testing.expect(capture.events.items[2].call_id == null);
        try std.testing.expect(capture.events.items[2].name == null);
        try std.testing.expectEqualStrings("{\"session_ids\":[101]}", capture.events.items[2].arguments);
        try std.testing.expectEqual(@as(u32, 1), capture.events.items[3].index);
        try std.testing.expectEqualStrings("call_b", capture.events.items[3].call_id.?);
    }
    // 2. Anthropic: empty partial_json: "" delta does not suppress "{}" fallback on content_block_stop.
    {
        var capture: Capture = .{ .arena = std.heap.ArenaAllocator.init(a) };
        defer capture.arena.deinit();
        var stream = Stream.initWithKind(a, .anthropic, Capture.receive, &capture);
        defer stream.deinit();
        try stream.feed(
            "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"host__get_ucurrent_ucontext\",\"input\":{}}}\n\n" ++
                "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\"}}\n\n" ++
                "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
                "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n" ++
                "data: {\"type\":\"message_stop\"}\n\n",
        );
        try stream.finish();
        try std.testing.expectEqual(@as(usize, 0), capture.errors);
        try std.testing.expectEqual(@as(usize, 1), capture.done);
        var saw_empty_obj = false;
        for (capture.events.items) |ev| {
            if (std.mem.eql(u8, ev.arguments, "{}")) saw_empty_obj = true;
        }
        try std.testing.expect(saw_empty_obj);
    }
}
