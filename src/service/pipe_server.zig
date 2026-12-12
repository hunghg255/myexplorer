//! The service's named-pipe server (Rust `run_pipe_acceptor_loop` and
//! `handle_client`): four acceptors, each creating a byte-mode pipe instance
//! with the SDDL "D:(A;;GRGW;;;AU)(A;;GA;;;SY)(A;;GA;;;BA)" (authenticated
//! users read/write, SYSTEM and Administrators full; remote clients
//! rejected), one task per client: read one line, answer, flush, disconnect.
//! Windows only.
const std = @import("std");
const builtin = @import("builtin");
const p = @import("../platform/win32/pipe.zig");
const consts = @import("../core/search/consts.zig");
const server = @import("server.zig");
const Server = server.Server;

const max_request = 64 * 1024;

/// Serves until `s.stop` is set (the SCM handler then connects once per
/// acceptor to unblock them). Returns at once off Windows.
pub fn run(s: *Server) void {
    if (builtin.os.tag != .windows) return;
    for (1..server.acceptor_workers) |_| {
        s.group_lock.lockUncancelable(s.io);
        s.group.concurrent(s.io, acceptLoop, .{s}) catch {};
        s.group_lock.unlock(s.io);
    }
    acceptLoop(s);
}

/// Unblocks acceptors waiting in ConnectNamedPipe (on stop).
pub fn wakeAcceptors() void {
    if (builtin.os.tag != .windows) return;
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral(consts.pipe_name);
    for (0..server.acceptor_workers) |_| {
        if (p.handle(p.CreateFileW(name_w, p.GENERIC_READ | p.GENERIC_WRITE, 0, null, p.OPEN_EXISTING, 0, null))) |h| _ = p.CloseHandle(h);
    }
}

fn acceptLoop(s: *Server) void {
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral(consts.pipe_name);
    const sddl_w = std.unicode.utf8ToUtf16LeStringLiteral(consts.pipe_sddl);
    while (!s.stop.load(.acquire)) {
        var sd: ?*anyopaque = null;
        const sd_ok = p.ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl_w, p.SDDL_REVISION_1, &sd, null) != 0;
        var sa: p.SECURITY_ATTRIBUTES = .{ .lpSecurityDescriptor = sd };
        const raw = p.CreateNamedPipeW(
            name_w,
            p.PIPE_ACCESS_DUPLEX,
            p.PIPE_TYPE_BYTE | p.PIPE_READMODE_BYTE | p.PIPE_WAIT | p.PIPE_REJECT_REMOTE_CLIENTS,
            p.PIPE_UNLIMITED_INSTANCES,
            65536,
            16384,
            0,
            if (sd_ok) &sa else null,
        );
        if (sd_ok and sd != null) _ = p.LocalFree(sd);
        const h = p.handle(raw) orelse {
            s.io.sleep(.fromMilliseconds(250), .awake) catch return;
            continue;
        };
        const connected = p.ConnectNamedPipe(h, null) != 0 or p.GetLastError() == p.ERROR_PIPE_CONNECTED;
        if (!connected or s.stop.load(.acquire)) {
            _ = p.DisconnectNamedPipe(h);
            _ = p.CloseHandle(h);
            continue;
        }
        s.spawn(handleClient, .{ s, h }, true);
    }
}

fn handleClient(s: *Server, h: p.HANDLE) void {
    defer _ = p.CloseHandle(h);
    defer _ = p.DisconnectNamedPipe(h);
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var line: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (line.items.len < max_request) {
        var got: u32 = 0;
        if (p.ReadFile(h, &buf, buf.len, &got, null) == 0 or got == 0) break;
        const chunk = buf[0..got];
        if (std.mem.indexOfScalar(u8, chunk, '\n')) |nl| {
            line.appendSlice(a, chunk[0..nl]) catch return;
            break;
        }
        line.appendSlice(a, chunk) catch return;
    }
    if (std.mem.trim(u8, line.items, &std.ascii.whitespace).len == 0) return;
    const out = s.handleLine(a, line.items) catch return;
    var off: usize = 0;
    while (off < out.len) {
        var wrote: u32 = 0;
        const n: u32 = @intCast(@min(out.len - off, 1 << 20));
        if (p.WriteFile(h, out[off..].ptr, n, &wrote, null) == 0 or wrote == 0) return;
        off += wrote;
    }
    // Blocks until the client has read everything, so disconnecting never
    // truncates a large search response.
    _ = p.FlushFileBuffers(h);
}

test "pipe server is a no-op off Windows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    wakeAcceptors();
}
