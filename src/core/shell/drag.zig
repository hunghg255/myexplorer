//! Dragging files out to other apps (VeloFiles' drag_out.rs): an OLE
//! drag loop on a one-shot "myexplorer-ole-drag" STA thread, only while
//! the left button is physically down. The data object is the shell's own
//! (SHCreateDataObject: CF_HDROP, ID lists, drag images) when every item
//! shares one folder, else our CF_HDROP object.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const fs = @import("../fs/fs.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");
const w32 = @import("../../platform/win32/win32.zig");
const ole_drag = @import("../../platform/win32/ole_drag.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;
const cancelled: types.ExternalDragResult = .{ .effect = .none, .cancelled = true };

/// A clean Windows path: no `\\?\` / `\\?\UNC\` prefix, backslashes.
pub fn normalizeDragPath(a: Allocator, raw: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    const s = if (std.mem.startsWith(u8, t, "\\\\?\\UNC\\"))
        try std.mem.concat(a, u8, &.{ "\\\\", t[8..] })
    else if (std.mem.startsWith(u8, t, "\\\\?\\"))
        try a.dupe(u8, t[4..])
    else
        try a.dupe(u8, t);
    std.mem.replaceScalar(u8, s, '/', '\\');
    return s;
}

/// The folder all `paths` share (case-insensitive), or null.
pub fn commonParentDir(paths: []const []const u8) ?[]const u8 {
    if (paths.len == 0) return null;
    var shared: ?[]const u8 = null;
    for (paths) |p| {
        const parent = std.fs.path.dirnameWindows(p) orelse return null;
        if (parent.len == 0) return null;
        if (shared) |prev| {
            if (!std.ascii.eqlIgnoreCase(prev, parent)) return null;
        } else shared = parent;
    }
    return shared;
}

pub fn effectOf(effect: u32) types.DropEffect {
    if (effect & api.DROPEFFECT_MOVE != 0) return .move;
    if (effect & api.DROPEFFECT_COPY != 0) return .copy;
    if (effect & api.DROPEFFECT_LINK != 0) return .link;
    return .none;
}

fn leftButtonDown() bool {
    return @as(u16, @bitCast(api.GetAsyncKeyState(api.VK_LBUTTON))) & 0x8000 != 0;
}

/// Runs the drag loop and waits for the drop (or cancel). Returns at once
/// (cancelled) when no path exists or the button is already up.
pub fn startExternalFileDrag(a: Allocator, io: Io, raw_paths: []const []const u8) !types.ExternalDragResult {
    if (!is_windows) return cancelled;
    var paths: std.ArrayList([]const u8) = .empty;
    for (raw_paths) |r| {
        const p = try normalizeDragPath(a, r);
        if (p.len > 0 and fs.exists(io, p)) try paths.append(a, p);
    }
    if (paths.items.len == 0 or !leftButtonDown()) return cancelled;
    var result: types.ExternalDragResult = cancelled;
    const Worker = struct {
        fn run(out: *types.ExternalDragResult, a2: Allocator, list: []const []const u8) void {
            out.* = dragOnSta(a2, list);
        }
    };
    const t = std.Thread.spawn(.{}, Worker.run, .{ &result, a, paths.items }) catch return cancelled;
    t.setName(io, "myexplorer-ole-drag") catch {};
    t.join();
    return result;
}

fn shellDataObject(a: Allocator, parent: []const u8, paths: []const []const u8) ?com.Object {
    const pw = api.widePath(a, parent) catch return null;
    const parent_pidl = api.ILCreateFromPathW(pw.ptr) orelse return null;
    defer api.ILFree(parent_pidl);
    var full: std.ArrayList(api.PIDL) = .empty;
    defer for (full.items) |p| api.ILFree(p);
    var children: std.ArrayList(api.PIDL) = .empty;
    for (paths) |p| {
        const w = api.widePath(a, p) catch return null;
        const pidl = api.ILCreateFromPathW(w.ptr) orelse return null;
        full.append(a, pidl) catch {
            api.ILFree(pidl);
            return null;
        };
        children.append(a, api.ILFindLastID(pidl)) catch return null;
    }
    var out: ?com.Object = null;
    if (com.failed(api.SHCreateDataObject(parent_pidl, @intCast(children.items.len), children.items.ptr, null, &ids.IID_IDataObject, &out))) return null;
    return out;
}

fn dataObject(a: Allocator, paths: []const []const u8) ?com.Object {
    if (commonParentDir(paths)) |parent| if (shellDataObject(a, parent, paths)) |o| return o;
    const h = ole_drag.HdropDataObject.create(paths) catch return null;
    return h.object();
}

fn dragOnSta(a: Allocator, paths: []const []const u8) types.ExternalDragResult {
    if (com.failed(api.OleInitialize(null))) return cancelled;
    defer api.OleUninitialize();
    const data = dataObject(a, paths) orelse return cancelled;
    defer com.release(data);
    const source = ole_drag.DropSource.create() catch return cancelled;
    defer com.release(source.object());

    // Ask our own foreground window to drop its mouse capture, then share
    // its input queue so the drag loop sees the button down.
    const SMTO_NORMAL_ABORTIFHUNG: u32 = 0x0000 | 0x0002;
    const sta_tid = api.GetCurrentThreadId();
    var attached: u32 = 0;
    if (w32.GetForegroundWindow()) |fg| {
        var pid: u32 = 0;
        const fg_tid = api.GetWindowThreadProcessId(fg, &pid);
        if (pid == api.GetCurrentProcessId() and fg_tid != 0 and fg_tid != sta_tid) {
            _ = api.SendMessageTimeoutW(fg, api.WM_CANCELMODE, 0, 0, SMTO_NORMAL_ABORTIFHUNG, 250, null);
            if (api.AttachThreadInput(sta_tid, fg_tid, 1) != 0) attached = fg_tid;
        }
    }
    defer if (attached != 0) {
        _ = api.AttachThreadInput(sta_tid, attached, 0);
    };
    if (!leftButtonDown()) return cancelled;
    const allowed = api.DROPEFFECT_COPY | api.DROPEFFECT_MOVE | api.DROPEFFECT_LINK;
    var effect: u32 = api.DROPEFFECT_NONE;
    var dropped: bool = undefined;
    if (!com.failed(api.SHDoDragDrop(null, data, source.object(), allowed, &effect))) {
        dropped = source.user_dropped.load(.monotonic) or effect != api.DROPEFFECT_NONE;
    } else {
        effect = api.DROPEFFECT_NONE;
        dropped = api.DoDragDrop(data, source.object(), allowed, &effect) == api.DRAGDROP_S_DROP;
    }
    if (!dropped) return cancelled;
    return .{ .effect = effectOf(effect), .cancelled = false };
}

test "drag paths normalise and share a parent" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\\\\server\\share\\x", try normalizeDragPath(a, "\\\\?\\UNC\\server\\share\\x"));
    try std.testing.expectEqualStrings("C:\\a\\b", try normalizeDragPath(a, " \\\\?\\C:/a/b "));
    try std.testing.expectEqualStrings("C:\\Users\\demo", commonParentDir(&.{ "C:\\Users\\demo\\a.txt", "c:\\users\\demo\\b.png" }).?);
    try std.testing.expect(commonParentDir(&.{ "C:\\Users\\demo\\a.txt", "D:\\Other\\b.png" }) == null);
    try std.testing.expect(commonParentDir(&.{}) == null);
    try std.testing.expectEqual(types.DropEffect.move, effectOf(3));
    try std.testing.expectEqual(types.DropEffect.copy, effectOf(5));
    try std.testing.expectEqual(types.DropEffect.link, effectOf(4));
    try std.testing.expectEqual(types.DropEffect.none, effectOf(0));
    if (!is_windows) try std.testing.expect((try startExternalFileDrag(a, std.testing.io, &.{"/"})).cancelled);
}
