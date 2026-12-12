//! Client of the index service's named pipe (Rust `service_ipc.rs::send_request`):
//! one JSON line out, one back, overlapped I/O with a hard deadline
//! (6 s for `search`, 2.5 s otherwise) so a wedged service never blocks a
//! worker for long. Connect retries: 3 attempts (12 once the service was
//! seen online), `WaitNamedPipeW(120 ms)`, backoff 1/3/5/8 ms on
//! ERROR_PIPE_BUSY and ERROR_FILE_NOT_FOUND. Windows only.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const p = @import("../../platform/win32/pipe.zig");
const protocol = @import("protocol.zig");
const consts = @import("consts.zig");

pub const Error = error{ Unsupported, NotReachable, Timeout, PipeClosed, Malformed, TooLarge, OutOfMemory };

var seen_online: std.atomic.Value(bool) = .init(false);

pub fn timeoutMs(req: protocol.Request) u32 {
    return if (req == .search) 6000 else 2500;
}

/// Sends `req` and returns the reply; strings live in `arena`.
pub fn send(arena: Allocator, req: protocol.Request) Error!protocol.Response {
    return sendTo(arena, consts.pipe_name, req);
}

pub fn sendTo(arena: Allocator, pipe_name: []const u8, req: protocol.Request) Error!protocol.Response {
    if (builtin.os.tag != .windows) return error.Unsupported;
    const line = try exchange(arena, pipe_name, req);
    return protocol.decodeResponse(arena, line) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed => error.Malformed,
    };
}

fn connect(name_w: [*:0]const u16) Error!p.HANDLE {
    const online = seen_online.load(.acquire);
    const attempts: usize = if (online) 12 else 3;
    for (0..attempts) |attempt| {
        _ = p.WaitNamedPipeW(name_w, 120);
        if (p.handle(p.CreateFileW(name_w, p.GENERIC_READ | p.GENERIC_WRITE, 0, null, p.OPEN_EXISTING, p.FILE_FLAG_OVERLAPPED, null))) |h| {
            seen_online.store(true, .release);
            return h;
        }
        const code = p.GetLastError();
        const retry = code == p.ERROR_PIPE_BUSY or code == p.ERROR_FILE_NOT_FOUND;
        if (!retry or attempt + 1 >= attempts) {
            if (code == p.ERROR_FILE_NOT_FOUND) seen_online.store(false, .release);
            return error.NotReachable;
        }
        p.Sleep(switch (attempt) {
            0 => 1,
            1 => 3,
            2 => 5,
            else => 8,
        });
    }
    return error.NotReachable;
}

const Io = struct {
    pipe: p.HANDLE,
    ev: p.HANDLE,
    deadline: u64,

    /// Completes one overlapped read or write, cancelling it at the deadline.
    fn finish(io: *Io, ov: *p.OVERLAPPED, ok: p.BOOL, n: u32) Error!u32 {
        if (ok != 0) return n;
        const code = p.GetLastError();
        if (code == p.ERROR_BROKEN_PIPE) return 0;
        if (code != p.ERROR_IO_PENDING) return error.PipeClosed;
        const now = p.GetTickCount64();
        if (now >= io.deadline) return io.cancel(ov);
        if (p.WaitForSingleObject(io.ev, @intCast(@max(1, @min(io.deadline - now, std.math.maxInt(u32))))) != p.WAIT_OBJECT_0) return io.cancel(ov);
        var got: u32 = 0;
        if (p.GetOverlappedResult(io.pipe, ov, &got, 0) == 0) {
            return if (p.GetLastError() == p.ERROR_BROKEN_PIPE) 0 else error.PipeClosed;
        }
        return got;
    }

    fn cancel(io: *Io, ov: *p.OVERLAPPED) Error!u32 {
        var got: u32 = 0;
        _ = p.CancelIoEx(io.pipe, ov);
        _ = p.GetOverlappedResult(io.pipe, ov, &got, 1);
        return error.Timeout;
    }
};

fn exchange(arena: Allocator, pipe_name: []const u8, req: protocol.Request) Error![]const u8 {
    var name_buf: [256]u16 = undefined;
    const n = std.unicode.wtf8ToWtf16Le(name_buf[0 .. name_buf.len - 1], pipe_name) catch return error.NotReachable;
    name_buf[n] = 0;
    const pipe = try connect(@ptrCast(&name_buf));
    defer _ = p.CloseHandle(pipe);
    const ev = p.CreateEventW(null, 1, 0, null) orelse return error.NotReachable;
    defer _ = p.CloseHandle(ev);
    var io: Io = .{ .pipe = pipe, .ev = ev, .deadline = p.GetTickCount64() + timeoutMs(req) };

    const payload = try protocol.encodeRequest(arena, req);
    var written: usize = 0;
    while (written < payload.len) {
        _ = p.ResetEvent(ev);
        var ov: p.OVERLAPPED = .{ .hEvent = ev };
        var w: u32 = 0;
        const chunk: u32 = @intCast(@min(payload.len - written, 1 << 20));
        const step = try io.finish(&ov, p.WriteFile(pipe, payload[written..].ptr, chunk, &w, &ov), w);
        if (step == 0) return error.PipeClosed;
        written += step;
    }

    var out: std.ArrayList(u8) = .empty;
    var chunk: [8192]u8 = undefined;
    while (true) {
        _ = p.ResetEvent(ev);
        var ov: p.OVERLAPPED = .{ .hEvent = ev };
        var r: u32 = 0;
        const got = try io.finish(&ov, p.ReadFile(pipe, &chunk, chunk.len, &r, &ov), r);
        if (got == 0) break;
        if (std.mem.indexOfScalar(u8, chunk[0..got], '\n')) |nl| {
            try out.appendSlice(arena, chunk[0..nl]);
            break;
        }
        try out.appendSlice(arena, chunk[0..got]);
        if (out.items.len > protocol.max_response) return error.TooLarge;
    }
    const line = std.mem.trim(u8, out.items, &std.ascii.whitespace);
    if (line.len == 0) return error.PipeClosed;
    return line;
}

test "pipe client is unsupported off Windows" {
    try std.testing.expectEqual(@as(u32, 6000), timeoutMs(.{ .search = .{ .query = "", .scope = "", .current_dir = "", .limit = 1 } }));
    try std.testing.expectEqual(@as(u32, 2500), timeoutMs(.status));
    if (builtin.os.tag != .windows) {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectError(error.Unsupported, send(arena.allocator(), .status));
    }
}
