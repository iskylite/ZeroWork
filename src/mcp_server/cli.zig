//! Startup CLI overrides for the external Streamable HTTP MCP server.
//! Intentionally omits --mcp-stdio-bridge, --mcp-host, --mcp-sse, and --mcp-token.
const std = @import("std");

pub const Overrides = struct {
    enable: ?bool = null,
    port: ?u16 = null,
    readonly: bool = false,
    discovery_file: ?[]const u8 = null,
    env_token: ?[]const u8 = null,

    pub fn parseArgs(args: []const []const u8) !Overrides {
        var result: Overrides = .{};
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--mcp-enable")) {
                result.enable = true;
            } else if (std.mem.eql(u8, arg, "--mcp-disable")) {
                result.enable = false;
            } else if (std.mem.eql(u8, arg, "--mcp-readonly")) {
                result.readonly = true;
            } else if (std.mem.eql(u8, arg, "--mcp-port")) {
                i += 1;
                if (i >= args.len) return error.MissingMcpPort;
                result.port = parsePort(args[i]) catch return error.InvalidMcpPort;
            } else if (std.mem.startsWith(u8, arg, "--mcp-port=")) {
                result.port = parsePort(arg["--mcp-port=".len..]) catch return error.InvalidMcpPort;
            } else if (std.mem.eql(u8, arg, "--mcp-discovery-file")) {
                i += 1;
                if (i >= args.len or args[i].len == 0) return error.MissingMcpDiscoveryFile;
                result.discovery_file = args[i];
            } else if (std.mem.startsWith(u8, arg, "--mcp-discovery-file=")) {
                const path = arg["--mcp-discovery-file=".len..];
                if (path.len == 0) return error.MissingMcpDiscoveryFile;
                result.discovery_file = path;
            } else if (std.mem.eql(u8, arg, "--mcp-stdio-bridge") or
                std.mem.eql(u8, arg, "--mcp-host") or
                std.mem.startsWith(u8, arg, "--mcp-host=") or
                std.mem.eql(u8, arg, "--mcp-sse") or
                std.mem.eql(u8, arg, "--mcp-token") or
                std.mem.startsWith(u8, arg, "--mcp-token="))
            {
                return error.UnsupportedMcpFlag;
            }
        }
        return result;
    }

    pub fn loadEnvToken(self: *Overrides) void {
        if (std.c.getenv("ZW_MCP_TOKEN")) |raw| {
            const slice = std.mem.span(raw);
            if (slice.len >= 16) {
                self.env_token = slice;
            }
        }
    }

    pub fn hasAny(self: Overrides) bool {
        return self.enable != null or self.port != null or self.readonly or self.discovery_file != null or self.env_token != null;
    }
};

fn parsePort(raw: []const u8) !u16 {
    if (raw.len == 0) return error.InvalidPort;
    return std.fmt.parseInt(u16, raw, 10);
}
