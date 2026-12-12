//! Folders pinned to File Explorer's Quick Access (VeloFiles'
//! quick_access.rs), read by enumerating the Quick Access shell namespace
//! with IShellItem / IEnumShellItems (no PowerShell). The change token is
//! the mtime of Explorer's Quick Access jump list.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const fs = @import("../fs/fs.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

pub const namespace = "shell:::{679f85cb-0220-4080-b29b-5540cc05aab6}";
const SIGDN_NORMALDISPLAY: u32 = 0;

/// Adds a folder unless its path (case-insensitive, without trailing
/// separators) is already listed or a field is empty.
pub const Collector = struct {
    a: Allocator,
    out: std.ArrayList(types.PinnedFolder) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    pub fn add(c: *Collector, raw_label: []const u8, raw_path: []const u8) !void {
        const label = std.mem.trim(u8, raw_label, " \t\r\n");
        const path = std.mem.trim(u8, raw_path, " \t\r\n");
        if (label.len == 0 or path.len == 0) return;
        const key = try std.ascii.allocLowerString(c.a, std.mem.trimEnd(u8, path, "\\/"));
        const gop = try c.seen.getOrPut(c.a, key);
        if (gop.found_existing) return;
        try c.out.append(c.a, .{ .label = try c.a.dupe(u8, label), .path = try c.a.dupe(u8, path) });
    }
};

/// `label\tpath` lines (VeloFiles' parse_quick_access_output).
pub fn parseQuickAccessOutput(a: Allocator, raw: []const u8) ![]types.PinnedFolder {
    var c: Collector = .{ .a = a };
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r\n");
        const tab = std.mem.indexOfScalar(u8, t, '\t') orelse continue;
        try c.add(t[0..tab], t[tab + 1 ..]);
    }
    return c.out.items;
}

/// Unix ms of the Quick Access jump list's last change; 0 when unknown.
pub fn quickAccessMtimeMs(a: Allocator, io: Io) i64 {
    if (!is_windows) return 0;
    const appdata = fs.getEnv(a, "APPDATA") orelse return 0;
    const p = std.fs.path.join(a, &.{ appdata, "Microsoft", "Windows", "Recent", "AutomaticDestinations", "f01b4d95cf55d32a.automaticDestinations-ms" }) catch return 0;
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch return 0;
    return @intCast(@max(0, @divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms)));
}

/// The pinned folders that exist (empty off Windows), in `a`.
pub fn windowsQuickAccess(a: Allocator, io: Io) !types.Result([]types.PinnedFolder) {
    if (!is_windows) return .{ .ok = &.{} };
    const hr_init = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED | api.COINIT_DISABLE_OLE1DDE);
    defer if (!com.failed(hr_init)) api.CoUninitialize();
    const w = try api.widePath(a, namespace);
    var root: ?com.Object = null;
    var hr = api.SHCreateItemFromParsingName(w.ptr, null, &ids.IID_IShellItem, &root);
    if (com.failed(hr) or root == null) return .{ .err = try a.print("Could not query Windows Quick Access: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) };
    defer com.release(root);
    var items: ?com.Object = null;
    hr = com.call(root.?, ids.slot.si_bind_to_handler, .{ @as(?*anyopaque, null), &ids.BHID_EnumItems, &ids.IID_IEnumShellItems, &items });
    if (com.failed(hr) or items == null) return .{ .err = try a.print("Quick Access query failed: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) };
    defer com.release(items);
    var c: Collector = .{ .a = a };
    while (true) {
        var item: ?com.Object = null;
        var fetched: u32 = 0;
        if (com.call(items.?, ids.slot.enum_next, .{ @as(u32, 1), &item, &fetched }) != com.S_OK or fetched == 0) break;
        const it = item orelse break;
        defer com.release(it);
        var path_w: ?[*:0]u16 = null;
        if (com.failed(com.call(it, ids.slot.si_get_display_name, .{ api.SIGDN_FILESYSPATH, &path_w }))) continue;
        const path = api.takeCoString(a, path_w) orelse continue;
        if (!fs.isDir(io, path)) continue;
        var name_w: ?[*:0]u16 = null;
        if (com.failed(com.call(it, ids.slot.si_get_display_name, .{ SIGDN_NORMALDISPLAY, &name_w }))) continue;
        const label = api.takeCoString(a, name_w) orelse continue;
        try c.add(label, path);
    }
    return .{ .ok = c.out.items };
}

test "quick access lines parse and dedupe" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parseQuickAccessOutput(a, "Desktop\tC:\\Users\\me\\Desktop\r\nDownloads\tC:\\Users\\me\\Downloads\\\n\nnot a line\nDL again\tc:\\users\\ME\\downloads\n\t\nProjects\tD:\\Projects\n");
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("Desktop", got[0].label);
    try std.testing.expectEqualStrings("C:\\Users\\me\\Downloads\\", got[1].path);
    try std.testing.expectEqualStrings("Projects", got[2].label);
    if (!is_windows) {
        try std.testing.expectEqual(@as(usize, 0), (try windowsQuickAccess(a, std.testing.io)).ok.len);
        try std.testing.expectEqual(@as(i64, 0), quickAccessMtimeMs(a, std.testing.io));
    }
}
