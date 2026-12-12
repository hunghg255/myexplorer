//! Files on the system clipboard, as Explorer puts them: CF_HDROP plus
//! "Preferred DropEffect" (move for cut, copy|link for copy). Runs on the
//! shell thread, whose window owns what we put there. Windows only; the
//! DROPFILES parsing is pure and tested everywhere.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const api = @import("../../platform/win32/shell_api.zig");
const w32 = @import("../../platform/win32/win32.zig");
const sta = @import("../../platform/win32/sta.zig");
const ole_drag = @import("../../platform/win32/ole_drag.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

pub const ClipboardFiles = struct {
    paths: []const []const u8,
    /// True when the files were cut (move on paste).
    cut: bool,
};

/// The paths of DROPFILES bytes (wide or ANSI-as-Latin-1), in `a`.
pub fn parseDropFiles(a: Allocator, bytes: []const u8) ![]const []const u8 {
    if (bytes.len < 20) return &.{};
    const offset = std.mem.readInt(u32, bytes[0..4], .little);
    const wide = std.mem.readInt(u32, bytes[16..20], .little) != 0;
    if (offset < 20 or offset >= bytes.len) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = offset;
    if (wide) {
        var units: std.ArrayList(u16) = .empty;
        while (i + 1 < bytes.len) : (i += 2) {
            const u = std.mem.readInt(u16, bytes[i..][0..2], .little);
            if (u != 0) {
                try units.append(a, u);
                continue;
            }
            if (units.items.len == 0) break;
            try out.append(a, try std.unicode.wtf16LeToWtf8Alloc(a, units.items));
            units.clearRetainingCapacity();
        }
    } else {
        while (i < bytes.len) {
            const end = std.mem.indexOfScalarPos(u8, bytes, i, 0) orelse bytes.len;
            if (end == i) break;
            var s: std.ArrayList(u8) = .empty;
            for (bytes[i..end]) |b| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(b, &buf) catch unreachable;
                try s.appendSlice(a, buf[0..n]);
            }
            try out.append(a, s.items);
            i = end + 1;
        }
    }
    return out.items;
}

/// The effect Explorer stores for a cut (move) or a copy (copy | link).
pub fn preferredEffect(cut: bool) u32 {
    return if (cut) api.DROPEFFECT_MOVE else api.DROPEFFECT_COPY | api.DROPEFFECT_LINK;
}

fn openClipboard(owner: ?w32.HWND) bool {
    var tries: u32 = 0;
    while (tries < 10) : (tries += 1) {
        if (w32.OpenClipboard(owner) != 0) return true;
        api.Sleep(10);
    }
    return false;
}

fn preferredFormat() u32 {
    return api.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("Preferred DropEffect"));
}

fn globalCopy(bytes: []const u8) ?*anyopaque {
    const h = w32.GlobalAlloc(api.GMEM_MOVEABLE | api.GMEM_ZEROINIT, bytes.len) orelse return null;
    const p: [*]u8 = @ptrCast(w32.GlobalLock(h) orelse {
        _ = api.GlobalFree(h);
        return null;
    });
    @memcpy(p[0..bytes.len], bytes);
    _ = w32.GlobalUnlock(h);
    return h;
}

const WriteArgs = struct { []const u8, bool };

fn writeOnThread(arena: Allocator, owner: ?w32.HWND, args: WriteArgs) ?[]const u8 {
    _ = arena;
    if (!openClipboard(owner)) return "Could not open the clipboard.";
    defer _ = w32.CloseClipboard();
    _ = w32.EmptyClipboard();
    const drop = globalCopy(args[0]) orelse return "Out of memory.";
    if (w32.SetClipboardData(api.CF_HDROP, drop) == null) {
        _ = api.GlobalFree(drop);
        return "Could not put the files on the clipboard.";
    }
    const effect = std.mem.toBytes(std.mem.nativeToLittle(u32, preferredEffect(args[1])));
    if (globalCopy(&effect)) |h| {
        if (w32.SetClipboardData(preferredFormat(), h) == null) _ = api.GlobalFree(h);
    }
    return null;
}

/// Puts `paths` on the clipboard as files (cut or copied).
pub fn writeFiles(a: Allocator, paths: []const []const u8, cut: bool) !types.Result(void) {
    if (!is_windows) return error.Unsupported;
    const C = sta.Call(?[]const u8, WriteArgs);
    const c = try C.create(writeOnThread);
    defer c.release();
    const bytes = try ole_drag.buildDropFiles(c.arena(), paths);
    if (!c.start(.{ bytes, cut })) return .{ .err = "The shell thread is not available." };
    const r = c.wait(5000) orelse return .{ .err = "The clipboard did not answer." };
    if (r.*) |msg| return .{ .err = try a.dupe(u8, msg) };
    return .ok;
}

const NoArgs = struct {};

fn readOnThread(arena: Allocator, owner: ?w32.HWND, _: NoArgs) ?ClipboardFiles {
    if (api.IsClipboardFormatAvailable(api.CF_HDROP) == 0) return null;
    if (!openClipboard(owner)) return null;
    defer _ = w32.CloseClipboard();
    const h = w32.GetClipboardData(api.CF_HDROP) orelse return null;
    const size = api.GlobalSize(h);
    const p: [*]const u8 = @ptrCast(w32.GlobalLock(h) orelse return null);
    const paths = parseDropFiles(arena, p[0..size]) catch null;
    _ = w32.GlobalUnlock(h);
    var cut = false;
    if (w32.GetClipboardData(preferredFormat())) |e| {
        if (api.GlobalSize(e) >= 4) if (w32.GlobalLock(e)) |ep| {
            const v = std.mem.readInt(u32, @as(*const [4]u8, @ptrCast(ep)), .little);
            cut = v & api.DROPEFFECT_MOVE != 0;
            _ = w32.GlobalUnlock(e);
        };
    }
    return .{ .paths = paths orelse return null, .cut = cut };
}

/// The files on the clipboard (copied into `a`), or null when none.
pub fn readFiles(a: Allocator) !?ClipboardFiles {
    if (!is_windows) return error.Unsupported;
    const C = sta.Call(?ClipboardFiles, NoArgs);
    const c = try C.create(readOnThread);
    defer c.release();
    if (!c.start(.{})) return null;
    const r = (c.wait(5000) orelse return null).* orelse return null;
    const paths = try a.alloc([]const u8, r.paths.len);
    for (r.paths, paths) |s, *o| o.* = try a.dupe(u8, s);
    return .{ .paths = paths, .cut = r.cut };
}

test "DROPFILES round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try ole_drag.buildDropFiles(a, &.{ "C:\\a b.txt", "D:\\ü\\c" });
    const got = try parseDropFiles(a, bytes);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("C:\\a b.txt", got[0]);
    try std.testing.expectEqualStrings("D:\\ü\\c", got[1]);
    // ANSI form.
    const ansi = [_]u8{ 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ "C:\\x\x00\xE9\x00\x00".*;
    const got2 = try parseDropFiles(a, &ansi);
    try std.testing.expectEqualStrings("C:\\x", got2[0]);
    try std.testing.expectEqualStrings("é", got2[1]);
    try std.testing.expectEqual(@as(usize, 0), (try parseDropFiles(a, "short")).len);
    try std.testing.expectEqual(@as(u32, 2), preferredEffect(true));
    try std.testing.expectEqual(@as(u32, 5), preferredEffect(false));
}
