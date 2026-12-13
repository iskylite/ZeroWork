//! Single-owner ZW1 file transfer. Each frame from the peer solicits at most
//! one reply. No paths or file data are interpolated into shell source.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const codec = std.base64.url_safe_no_pad;
const chunk = 32768;
const max_line = 49152;
const peer = @embedFile("pty_peer.py");

// A single line works in both bash and zsh. Only this fixed bootstrap and its
// random tag and digest pass through the line editor. The script itself is
// accepted only in raw mode and only after checking the embedded digest.
const boot =
    \\import sys,tty,termios as t,signal as s,base64,hashlib
    \\tag,sha=sys.argv[1:]
    \\def reply(v): print(chr(30)+tag+v,flush=True)
    \\def timeout(*a): raise TimeoutError()
    \\def read_frame():
    \\ s.alarm(15)
    \\ v=sys.stdin.buffer.readline(49152)
    \\ if not v.startswith(tag.encode()) or v[-1:]!=bytes([10]): raise ValueError()
    \\ return v[len(tag):-1]
    \\old=t.tcgetattr(0)
    \\for sig in [s.SIGALRM,s.SIGHUP,s.SIGTERM]: s.signal(sig,timeout)
    \\result="XProtocolError"
    \\try:
    \\ tty.setraw(0)
    \\ reply("B")
    \\ v=read_frame()
    \\ if v==b"C": result="XCancelled"
    \\ else:
    \\  code=base64.urlsafe_b64decode(v+b"="*(-len(v)%4))
    \\  if hashlib.sha256(code).hexdigest()==sha: exec(code)
    \\except TimeoutError: result="XPeerTimeout"
    \\except Exception: pass
    \\finally:
    \\ s.alarm(0)
    \\ t.tcsetattr(0,t.TCSAFLUSH,old)
    \\reply(result)
;

const Buffers = struct {
    tx: [max_line]u8 = undefined,
    rx: [max_line]u8 = undefined,
    block: [chunk]u8 = undefined,
    target: [8192]u8 = undefined,
};

const Phase = enum { boot, peer, start, upload, download, commit, cancelling };

pub const Session = struct {
    ready: bool = false,
    done: bool = false,
    cancelled: bool = false,
    failure: ?[]const u8 = null,
    transferred: u64 = 0,
    total: u64 = 0,
    target: []const u8 = "",

    allocator: Allocator,
    io: Io,
    buf: *Buffers,
    tag: [36]u8,
    local: [:0]const u8,
    remote: []const u8,
    source: ?Io.File = null,
    mtime: i96 = 0,
    dest: ?Io.File.Atomic = null,
    hash: Sha256 = .init(.{}),
    phase: Phase = .boot,
    tx_pos: usize = 0,
    tx_len: usize = 0,
    rx_len: usize = 0,
    in_frame: bool = false,
    cancel_requested: bool = false,
    proposed: u64 = 0,

    pub fn init(a: Allocator, io: Io, upload: bool, local_path: []const u8, remote_path: []const u8) !Session {
        if (!std.fs.path.isAbsolute(local_path) or !validPath(local_path) or !validPath(remote_path) or
            (upload and std.mem.indexOfScalar(u8, remote_path, '/') != null)) return error.InvalidPath;
        const local = try a.dupeSentinel(u8, local_path, 0);
        errdefer a.free(local);
        const remote = try a.dupe(u8, remote_path);
        errdefer a.free(remote);
        const buf = try a.create(Buffers);
        errdefer a.destroy(buf);
        var random: [16]u8 = undefined;
        io.random(&random);
        var self: Session = .{
            .allocator = a,
            .io = io,
            .buf = buf,
            .local = local,
            .remote = remote,
            .tag = "ZW1".* ++ std.fmt.bytesToHex(random, .lower) ++ ":".*,
        };
        try self.bootstrap();
        if (upload) {
            // A FIFO must not block the worker before fstat can reject it.
            const fd = std.c.openat(std.c.AT.FDCWD, local.ptr, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true });
            switch (std.c.errno(fd)) {
                .SUCCESS => {},
                .NOENT => return error.FileNotFound,
                .LOOP => return error.NotRegularFile,
                else => return error.AccessDenied,
            }
            const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
            errdefer file.close(io);
            const info = try file.stat(io);
            if (info.kind != .file) return error.NotRegularFile;
            self.source = file;
            self.total = info.size;
            self.mtime = info.mtime.nanoseconds;
        } else {
            if (Io.Dir.cwd().statFile(io, local, .{ .follow_symlinks = false })) |_| {
                return error.PathAlreadyExists;
            } else |err| if (err != error.FileNotFound) return err;
            self.dest = try Io.Dir.cwd().createFileAtomic(io, local, .{ .permissions = @fromBackingInt(0o600), .replace = false });
        }
        return self;
    }

    pub fn deinit(self: *Session) void {
        if (self.source) |file| file.close(self.io);
        if (self.dest) |*file| file.deinit(self.io);
        self.allocator.free(self.local);
        self.allocator.free(self.remote);
        self.allocator.destroy(self.buf);
        self.* = undefined;
    }

    fn bootstrap(self: *Session) !void {
        var hash: [32]u8 = undefined;
        Sha256.hash(peer, &hash, .{});
        var out: Io.Writer = .fixed(&self.buf.tx);
        try out.writeAll(" python3 -IS -c 'exec(\"");
        for (boot) |c| switch (c) {
            '\n' => try out.writeAll("\\n"),
            '"' => try out.writeAll("\\\""),
            '\'', '\\' => unreachable,
            else => try out.writeByte(c),
        };
        try out.print("\")' {s} {s} || printf '\\036{s}XPythonUnavailable\\n'\r", .{ self.tag, std.fmt.bytesToHex(hash, .lower), self.tag });
        self.tx_len = out.buffered().len;
    }

    pub fn output(self: *Session) []const u8 {
        return self.buf.tx[self.tx_pos..self.tx_len];
    }

    pub fn sent(self: *Session, n: usize) void {
        std.debug.assert(n <= self.tx_len - self.tx_pos);
        self.tx_pos += n;
    }

    pub fn cancel(self: *Session) void {
        // Once the hash is on the wire the peer can already have published
        // the file. Only its final receipt can determine the result.
        if (self.done or (self.phase == .commit and self.tx_pos != 0) or self.phase == .cancelling) return;
        self.cancel_requested = true;
        // Never interleave a cancel with a partial frame. Wait for the peer
        // to acknowledge it, then answer with C instead of the next block.
        if (self.tx_pos == 0 and self.tx_len > 0) {
            if (self.phase == .boot) {
                self.tx_len = 0;
                self.cancelled = true;
                self.done = true;
            } else self.abort();
        }
    }

    fn abort(self: *Session) void {
        self.phase = .cancelling;
        self.queue("C", "");
    }

    fn queue(self: *Session, header: []const u8, payload: []const u8) void {
        const out = &self.buf.tx;
        @memcpy(out[0..self.tag.len], &self.tag);
        @memcpy(out[self.tag.len..][0..header.len], header);
        const offset = self.tag.len + header.len;
        const data = codec.Encoder.encode(out[offset..], payload);
        out[offset + data.len] = '\n';
        self.tx_pos = 0;
        self.tx_len = offset + data.len + 1;
    }

    /// Consumes startup echoes and private frames. Never consumes the prompt
    /// following the terminal frame, even if both arrive in one read.
    pub fn feed(self: *Session, bytes: []const u8) !usize {
        if (self.done) return 0;
        for (bytes, 0..) |c, i| {
            if (c == 30) {
                self.in_frame = true;
                self.rx_len = 0;
            } else if (self.in_frame and c == '\n') {
                self.in_frame = false;
                const line = std.mem.trimEnd(u8, self.buf.rx[0..self.rx_len], "\r");
                if (!std.mem.startsWith(u8, line, &self.tag)) continue;
                const body = line[self.tag.len..];
                self.handle(body) catch |err| {
                    if (self.failure == null) self.failure = @errorName(err);
                    if (self.done) return i + 1;
                    if (self.output().len != 0) return error.ProtocolError;
                    self.abort();
                };
                if (self.done) return i + 1;
            } else if (self.in_frame) {
                if (self.rx_len == max_line) return error.ProtocolError;
                self.buf.rx[self.rx_len] = c;
                self.rx_len += 1;
            }
        }
        return bytes.len;
    }

    fn handle(self: *Session, body: []const u8) !void {
        if (body.len == 0) return error.ProtocolError;
        if (body[0] == 'X') {
            self.done = true;
            self.tx_len = 0;
            self.tx_pos = 0;
            if (self.failure == null) {
                if (self.cancel_requested and std.mem.eql(u8, body[1..], "Cancelled")) {
                    self.cancelled = true;
                } else self.failure = peerError(body[1..]);
            }
            return;
        }
        if (self.output().len != 0) return error.ProtocolError;
        if (self.phase == .commit and std.mem.eql(u8, body, "OK")) {
            self.done = true;
            return;
        }
        if (self.phase == .download and body[0] == 'H') {
            self.done = true;
            if (self.cancel_requested) {
                self.cancelled = true;
                return;
            }
            if (self.total != self.transferred or !std.mem.eql(u8, body[1..], &self.digest())) return error.ChecksumMismatch;
            try self.dest.?.file.sync(self.io);
            try self.dest.?.link(self.io);
            return;
        }
        if (self.phase == .cancelling) return error.ProtocolError;
        if (self.cancel_requested) return self.abort();
        var tmp: [80]u8 = undefined;
        switch (self.phase) {
            .boot => {
                if (!std.mem.eql(u8, body, "B")) return error.ProtocolError;
                self.ready = true;
                self.queue("", peer);
                self.phase = .peer;
            },
            .peer => {
                if (body[0] != 'P') return error.ProtocolError;
                const target = try decode(body[1..], &self.buf.target);
                if (target.len == 0 or !std.unicode.utf8ValidateSlice(target)) return error.InvalidPath;
                for (target) |c| if (c < 32 or c == 127) return error.InvalidPath;
                self.target = target;
                self.queue(if (self.source != null) try std.fmt.bufPrint(&tmp, "U{d}:", .{self.total}) else "D:", self.remote);
                self.phase = .start;
            },
            .start, .upload, .download => if (self.source) |file| {
                if (body[0] != 'A' or try number(body[1..]) != self.proposed) return error.ProtocolError;
                self.transferred = self.proposed;
                if (self.transferred == self.total) {
                    const info = try file.stat(self.io);
                    if (info.size != self.total or info.mtime.nanoseconds != self.mtime) return error.FileChanged;
                    self.queue(try std.fmt.bufPrint(&tmp, "H{s}", .{self.digest()}), "");
                    self.phase = .commit;
                } else {
                    const block = self.buf.block[0..@min(chunk, self.total - self.transferred)];
                    if (try file.readPositionalAll(self.io, block, self.transferred) != block.len) return error.FileChanged;
                    self.hash.update(block);
                    self.queue("D", block);
                    self.proposed += block.len;
                    self.phase = .upload;
                }
            } else {
                if (self.phase == .start) {
                    if (body[0] != 'L') return error.ProtocolError;
                    self.total = try number(body[1..]);
                    self.phase = .download;
                } else {
                    if (body[0] != 'D') return error.ProtocolError;
                    const block = try decode(body[1..], &self.buf.block);
                    if (block.len == 0 or block.len > self.total - self.transferred) return error.ProtocolError;
                    try self.dest.?.file.writeStreamingAll(self.io, block);
                    self.hash.update(block);
                    self.transferred += block.len;
                }
                self.queue("N", "");
            },
            .commit, .cancelling => return error.ProtocolError,
        }
    }

    fn digest(self: *Session) [64]u8 {
        var hash: [32]u8 = undefined;
        self.hash.final(&hash);
        return std.fmt.bytesToHex(hash, .lower);
    }
};

fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 4096 or path[path.len - 1] == '/') return false;
    for (path) |c| if (c < 32 or c == 127) return false;
    const name = std.fs.path.basename(path);
    return name.len != 0 and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

fn number(value: []const u8) !u64 {
    if (value.len == 0) return error.ProtocolError;
    for (value) |c| if (!std.ascii.isDigit(c)) return error.ProtocolError;
    return std.fmt.parseInt(u64, value, 10) catch error.ProtocolError;
}

fn decode(text: []const u8, buf: []u8) ![]const u8 {
    const len = codec.Decoder.calcSizeForSlice(text) catch return error.ProtocolError;
    if (len > buf.len) return error.ProtocolError;
    codec.Decoder.decode(buf[0..len], text) catch return error.ProtocolError;
    return buf[0..len];
}

fn peerError(code: []const u8) []const u8 {
    inline for (.{ "PathAlreadyExists", "FileNotFound", "AccessDenied", "NoSpaceLeft", "InvalidPath", "NotRegularFile", "FileChanged", "ChecksumMismatch", "PythonUnavailable", "PeerTimeout", "RemoteIoError" }) |name| {
        if (std.mem.eql(u8, name, code)) return name;
    }
    return "ProtocolError";
}

test "ZW1 rejects unsafe targets before starting a helper" {
    const io = std.testing.io;
    for ([_][]const u8{ "", ".", "..", "/tmp/file", "a/b", "file\n", "name\x00" }) |bad| {
        try std.testing.expectError(error.InvalidPath, Session.init(std.testing.allocator, io, true, "/tmp/unused", bad));
    }
}
