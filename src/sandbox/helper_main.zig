//! Entitled macOS App Sandbox helper (`ZeroWorkSandboxRunner`).
//! Supports `--probe` to verify kernel App Sandbox & outbound-network denial,
//! and `--exec <program> -- <args...>` to execute a target strictly inside the sandbox.
const std = @import("std");

const SANDBOX_FILTER_NONE: c_int = 0;
extern "c" fn sandbox_check(pid: std.c.pid_t, operation: ?[*:0]const u8, filter_type: c_int) c_int;
extern "c" fn getpid() std.c.pid_t;
extern "c" fn chdir(path: [*:0]const u8) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" var environ: [*:null]?[*:0]u8;

fn isSandboxed() bool {
    const container = std.c.getenv("APP_SANDBOX_CONTAINER_ID") orelse return false;
    return std.mem.span(container).len > 0;
}

fn isNetworkDenied() bool {
    return sandbox_check(getpid(), "network-outbound", SANDBOX_FILTER_NONE) > 0;
}

fn writeStdout(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(std.c.STDOUT_FILENO, bytes.ptr + written, bytes.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

fn writeStderr(bytes: []const u8) void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(std.c.STDERR_FILENO, bytes.ptr + written, bytes.len - written);
        if (n <= 0) break;
        written += @intCast(n);
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--probe")) {
        const sandboxed = isSandboxed();
        const network_denied = if (sandboxed) isNetworkDenied() else false;
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "{{\"sandboxed\":{s},\"network_denied\":{s}}}\n",
            .{ if (sandboxed) "true" else "false", if (network_denied) "true" else "false" },
        ) catch return error.Unexpected;
        writeStdout(msg);
        return;
    }

    if (args.len >= 4 and std.mem.eql(u8, args[1], "--exec")) {
        if (!isSandboxed() or !isNetworkDenied()) {
            writeStderr("ZeroWorkSandboxRunner: refusing to execute outside a verified App Sandbox\n");
            std.process.exit(126);
        }
        const program = args[2];
        var sep_index: usize = 3;
        if (std.mem.eql(u8, args[3], "--")) {
            sep_index = 4;
        }
        const child_args = args[sep_index..];
        const argv = try allocator.allocSentinel(?[*:0]const u8, child_args.len + 1, null);
        defer allocator.free(argv);
        const program_z = try allocator.dupeSentinel(u8, program, 0);
        argv[0] = program_z.ptr;
        for (child_args, 1..) |arg, i| {
            argv[i] = (try allocator.dupeSentinel(u8, arg, 0)).ptr;
        }

        const tmp_dir: [*:0]const u8 = if (std.c.getenv("TMPDIR")) |t| t else "/tmp";
        _ = chdir(tmp_dir);

        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(environ);
        _ = execve(program_z.ptr, argv.ptr, envp);
        writeStderr("ZeroWorkSandboxRunner: execve failed\n");
        std.process.exit(127);
    }

    writeStderr("usage: ZeroWorkSandboxRunner --probe | --exec <program> -- <args...>\n");
    std.process.exit(64);
}
