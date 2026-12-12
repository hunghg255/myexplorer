//! Live changes of non-NTFS fixed drives (ReFS Dev Drives, exFAT) through
//! ReadDirectoryChangesW on the drive root, subtree, file and folder names
//! (Rust `ntfs.rs::watch_non_ntfs_volume`). Overlapped with a 1 s wait so
//! a stop request is seen promptly. Windows only (returns at once elsewhere).
const std = @import("std");
const builtin = @import("builtin");
const u = @import("../../platform/win32/usn.zig");
const p = @import("../../platform/win32/pipe.zig");
const ntfs = @import("ntfs.zig");

pub const Change = struct {
    /// Relative to the drive root ("repos\\app\\main.zig").
    rel: []const u8,
    deleted: bool,
    is_dir: bool,
};

/// Blocks until `stop` is set or the watch fails, calling `on_change(ctx, change)`.
pub fn watchDrive(root: []const u8, stop: *const fn (ctx: *anyopaque) bool, ctx: *anyopaque, on_change: *const fn (ctx: *anyopaque, c: Change) void) void {
    if (builtin.os.tag != .windows) return;
    var root_w: [300]u16 = undefined;
    const n = std.unicode.wtf8ToWtf16Le(root_w[0 .. root_w.len - 1], root) catch return;
    root_w[n] = 0;
    const root_z: [*:0]const u16 = @ptrCast(&root_w);
    const h = u.handle(u.CreateFileW(root_z, u.FILE_LIST_DIRECTORY, u.FILE_SHARE_ALL, null, u.OPEN_EXISTING, u.FILE_FLAG_BACKUP_SEMANTICS | p.FILE_FLAG_OVERLAPPED, null)) orelse return;
    defer _ = u.CloseHandle(h);
    const ev = p.CreateEventW(null, 1, 0, null) orelse return;
    defer _ = p.CloseHandle(ev);
    var buf: [32 * 1024]u8 align(8) = undefined;
    while (!stop(ctx)) {
        _ = p.ResetEvent(ev);
        var ov: p.OVERLAPPED = .{ .hEvent = ev };
        if (u.ReadDirectoryChangesW(h, &buf, buf.len, 1, u.FILE_NOTIFY_CHANGE_FILE_NAME | u.FILE_NOTIFY_CHANGE_DIR_NAME, null, &ov, null) == 0) return;
        var got: u32 = 0;
        while (true) {
            if (p.WaitForSingleObject(ev, 1000) == p.WAIT_OBJECT_0) break;
            if (stop(ctx)) {
                _ = p.CancelIoEx(h, &ov);
                _ = p.GetOverlappedResult(h, &ov, &got, 1);
                return;
            }
        }
        if (p.GetOverlappedResult(h, &ov, &got, 0) == 0 or got == 0 or stop(ctx)) return;
        dispatch(buf[0..got], root, ctx, on_change);
    }
}

fn dispatch(buf: []align(8) const u8, root: []const u8, ctx: *anyopaque, on_change: *const fn (ctx: *anyopaque, c: Change) void) void {
    var off: usize = 0;
    var name_buf: [2048]u8 = undefined;
    var full_buf: [2400]u8 = undefined;
    while (off + @sizeOf(u.FILE_NOTIFY_INFORMATION) <= buf.len) {
        const info: *align(1) const u.FILE_NOTIFY_INFORMATION = @ptrCast(buf[off..].ptr);
        const start = off + @sizeOf(u.FILE_NOTIFY_INFORMATION);
        const end = @min(buf.len, start + (info.FileNameLength & ~@as(u32, 1)));
        const units: []align(1) const u16 = @ptrCast(buf[start..end]);
        const rel = ntfs.nameUtf8(units, &name_buf);
        if (rel.len > 0 and std.mem.indexOf(u8, rel, "\\.git\\") == null) switch (info.Action) {
            u.FILE_ACTION_REMOVED, u.FILE_ACTION_RENAMED_OLD_NAME => on_change(ctx, .{ .rel = rel, .deleted = true, .is_dir = false }),
            u.FILE_ACTION_ADDED, u.FILE_ACTION_RENAMED_NEW_NAME => {
                const full = std.fmt.bufPrint(&full_buf, "{s}{s}{s}", .{ root, if (root.len > 0 and root[root.len - 1] == '\\') "" else "\\", rel }) catch "";
                on_change(ctx, .{ .rel = rel, .deleted = false, .is_dir = isDirW(full) });
            },
            else => {},
        };
        if (info.NextEntryOffset == 0) break;
        off += info.NextEntryOffset;
    }
}

fn isDirW(path: []const u8) bool {
    var w: [2400]u16 = undefined;
    const n = std.unicode.wtf8ToWtf16Le(w[0 .. w.len - 1], path) catch return false;
    w[n] = 0;
    const attrs = u.GetFileAttributesW(@ptrCast(&w));
    return attrs != 0xFFFF_FFFF and attrs & u.FILE_ATTRIBUTE_DIRECTORY != 0;
}

test "watch compiles and returns at once off Windows" {
    const S = struct {
        fn stop(_: *anyopaque) bool {
            return true;
        }
        fn change(_: *anyopaque, _: Change) void {}
    };
    var dummy: u8 = 0;
    watchDrive("Z:\\", S.stop, &dummy, S.change);
}
