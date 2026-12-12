//! The Recycle Bin view (VeloFiles' trash.rs list/restore/delete/empty):
//! Windows reads `<drive>\$Recycle.Bin\<user SID>` (`$I` metadata beside
//! `$R` data); elsewhere the freedesktop.org Trash (trash_xdg.zig).
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const parse = @import("trash_parse.zig");
const xdg = @import("trash_xdg.zig");
const drives = @import("drives.zig");
const fs = @import("../fs/fs.zig");
const api = @import("../../platform/win32/shell_api.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;
const sep = std.fs.path.sep_str;
const R = types.Result;

/// Recycle Bin items, newest first, then by name (case-insensitive).
pub fn list(a: Allocator, io: Io) ![]types.TrashItem {
    var items: std.ArrayList(types.TrashItem) = .empty;
    if (is_windows) {
        const sid = currentUserSid(a) orelse return &.{};
        for (try drives.list(a, io)) |d| {
            const bin = try std.mem.concat(a, u8, &.{ d.path, if (std.mem.endsWith(u8, d.path, "\\")) "" else "\\", "$Recycle.Bin\\", sid });
            try listBin(a, io, bin, &items);
        }
    } else try xdg.list(a, io, try xdg.homeTrash(a, io), &items);
    std.mem.sort(types.TrashItem, items.items, {}, newerFirst);
    return items.items;
}

fn newerFirst(_: void, x: types.TrashItem, y: types.TrashItem) bool {
    if (x.deleted_ms != y.deleted_ms) return x.deleted_ms > y.deleted_ms;
    return lessIgnoreCase(x.name, y.name);
}

fn lessIgnoreCase(x: []const u8, y: []const u8) bool {
    return std.ascii.orderIgnoreCase(x, y) == .lt;
}

fn listBin(a: Allocator, io: Io, bin: []const u8, items: *std.ArrayList(types.TrashItem)) !void {
    var d = Io.Dir.cwd().openDir(io, bin, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, "$I")) continue;
        const r_name = try std.mem.concat(a, u8, &.{ "$R", e.name[2..] });
        const r_st = d.statFile(io, r_name, .{ .follow_symlinks = false }) catch continue;
        const bytes = d.readFileAlloc(io, e.name, a, .limited(64 * 1024)) catch continue;
        const meta = parse.parseIFile(a, bytes) orelse continue;
        const is_dir = r_st.kind == .directory;
        try items.append(a, .{
            .id = try std.mem.concat(a, u8, &.{ bin, sep, e.name }),
            .name = baseNameWin(meta.original_path),
            .original_path = meta.original_path,
            .original_dir = parentWin(meta.original_path),
            .is_dir = is_dir,
            .size = if (meta.size > 0 or is_dir) meta.size else r_st.size,
            .deleted_ms = meta.deleted_ms,
        });
    }
}

fn baseNameWin(p: []const u8) []const u8 {
    const b = std.fs.path.basenameWindows(p);
    return if (b.len == 0) p else b;
}

fn parentWin(p: []const u8) []const u8 {
    return std.fs.path.dirnameWindows(p) orelse "";
}

/// Puts items back where they were deleted from (a free " - Restored"
/// name when taken); returns how many were restored.
pub fn restore(a: Allocator, io: Io, ids: []const []const u8) !R(u32) {
    return restoreIn(a, io, if (is_windows) "" else try xdg.homeTrash(a, io), ids);
}

/// `restore` with the trash root off Windows (tests pass a temp one).
pub fn restoreIn(a: Allocator, io: Io, root: []const u8, ids: []const []const u8) !R(u32) {
    var restored: u32 = 0;
    const home = if (is_windows) "" else try fs.homeDir(a, io);
    for (ids) |id| {
        var src: []const u8 = id;
        var original: []const u8 = undefined;
        if (is_windows) {
            const r_path = (try parse.pairedRPath(a, id)) orelse continue;
            const st = Io.Dir.cwd().statFile(io, id, .{}) catch continue;
            if (st.kind != .file or !fs.exists(io, r_path)) continue;
            const bytes = Io.Dir.cwd().readFileAlloc(io, id, a, .limited(64 * 1024)) catch |err|
                return .{ .err = try a.print("Could not read Recycle Bin metadata “{s}”: {s}", .{ id, @errorName(err) }) };
            const meta = parse.parseIFile(a, bytes) orelse return .{ .err = try a.print("Invalid Recycle Bin metadata “{s}”.", .{id}) };
            original = meta.original_path;
            src = r_path;
            const parent = parentWin(original);
            if (parent.len > 0) Io.Dir.cwd().createDirPath(io, parent) catch |err|
                return .{ .err = try a.print("Could not create restore folder “{s}”: {s}", .{ parent, @errorName(err) }) };
        } else {
            if (!fs.exists(io, id)) continue;
            const name = std.fs.path.basename(id);
            if (name.len == 0) return .{ .err = try a.print("Invalid path: {s}", .{id}) };
            // Where its .trashinfo says it came from, else the home folder.
            const info = if (inTrash(a, root, id)) xdg.readInfo(a, io, root, id) else null;
            original = if (info) |i| i.path else try fs.joinPath(a, home, name);
            if (std.fs.path.dirname(original)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch |err|
                return .{ .err = try a.print("Could not create restore folder “{s}”: {s}", .{ parent, @errorName(err) }) };
        }
        const target = try uniqueRestoreTarget(a, io, original);
        if (try moveAcross(a, io, src, target)) |msg| return .{ .err = msg };
        if (is_windows) Io.Dir.cwd().deleteFile(io, id) catch {} else if (inTrash(a, root, id)) xdg.removeInfo(a, io, root, id);
        restored += 1;
    }
    return .{ .ok = restored };
}

/// Whether `id` is an entry of `<root>/files` (its info file is ours).
fn inTrash(a: Allocator, root: []const u8, id: []const u8) bool {
    const files = xdg.filesDir(a, root) catch return false;
    const parent = std.fs.path.dirname(id) orelse return false;
    return std.mem.eql(u8, std.mem.trimEnd(u8, parent, "/"), std.mem.trimEnd(u8, files, "/"));
}

/// Deletes items from the bin for good; returns how many existed.
pub fn delete(a: Allocator, io: Io, ids: []const []const u8) !R(u32) {
    return deleteIn(a, io, if (is_windows) "" else try xdg.homeTrash(a, io), ids);
}

/// `delete` with the trash root off Windows.
pub fn deleteIn(a: Allocator, io: Io, root: []const u8, ids: []const []const u8) !R(u32) {
    var deleted: u32 = 0;
    for (ids) |id| {
        if (is_windows) {
            const r_path = (try parse.pairedRPath(a, id)) orelse continue;
            const existed = fs.exists(io, id) or fs.exists(io, r_path);
            if (try removeAny(a, io, r_path)) |msg| return .{ .err = msg };
            if (fs.exists(io, id)) Io.Dir.cwd().deleteFile(io, id) catch |err|
                return .{ .err = try a.print("Could not remove Recycle Bin metadata “{s}”: {s}", .{ id, @errorName(err) }) };
            if (existed) deleted += 1;
        } else if (fs.exists(io, id)) {
            if (try removeAny(a, io, id)) |msg| return .{ .err = msg };
            if (inTrash(a, root, id)) xdg.removeInfo(a, io, root, id);
            deleted += 1;
        }
    }
    return .{ .ok = deleted };
}

/// Empties the bin of every drive (no confirmation, progress UI or sound).
pub fn empty(a: Allocator, io: Io) !R(void) {
    if (is_windows) {
        const flags: u32 = 0x1 | 0x2 | 0x4; // SHERB_NOCONFIRMATION | NOPROGRESSUI | NOSOUND
        const hr = api.SHEmptyRecycleBinW(null, null, flags);
        // E_UNEXPECTED: the bin was already empty.
        if (hr == 0 or hr == api.E_UNEXPECTED) return .ok;
        return .{ .err = try a.print("Could not empty Recycle Bin (HRESULT 0x{X:0>8}).", .{@as(u32, @bitCast(hr))}) };
    }
    if (try xdg.empty(a, io, try xdg.homeTrash(a, io))) |msg| return .{ .err = msg };
    return .ok;
}

/// The folder trashed entries go to off Windows (`<home trash>/files`).
pub fn posixTrashDir(a: Allocator, io: Io) ![]const u8 {
    return xdg.filesDir(a, try xdg.homeTrash(a, io));
}

/// `original` when free, else the first free " - Restored" name beside it.
pub fn uniqueRestoreTarget(a: Allocator, io: Io, original: []const u8) ![]const u8 {
    if (!fs.exists(io, original)) return original;
    const parent = std.fs.path.dirname(original) orelse ".";
    const base = std.fs.path.basename(original);
    const name = if (base.len == 0) "restored" else base;
    var n: u64 = 1;
    while (true) : (n += 1) {
        const candidate = try fs.joinPath(a, parent, try parse.restoreName(a, name, n));
        if (!fs.exists(io, candidate)) return candidate;
    }
}

/// Renames, or copies then deletes across volumes; an error message or null.
pub fn moveAcross(a: Allocator, io: Io, src: []const u8, dst: []const u8) !?[]const u8 {
    if (Io.Dir.rename(.cwd(), src, .cwd(), dst, io)) {
        return null;
    } else |err| switch (err) {
        error.CrossDevice => {},
        else => return try a.print("Could not move “{s}”: {s}", .{ src, @errorName(err) }),
    }
    if (try copyRecursive(a, io, src, dst)) |msg| return msg;
    const st = Io.Dir.cwd().statFile(io, src, .{ .follow_symlinks = false }) catch return null;
    const res = if (st.kind == .directory) Io.Dir.cwd().deleteTree(io, src) else Io.Dir.cwd().deleteFile(io, src);
    res catch |err| return try a.dupe(u8, @errorName(err));
    return null;
}

fn copyRecursive(a: Allocator, io: Io, src: []const u8, dst: []const u8) !?[]const u8 {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, src, .{}) catch |err| return try a.dupe(u8, @errorName(err));
    if (st.kind != .directory) {
        Io.Dir.copyFile(cwd, src, cwd, dst, io, .{}) catch |err| return try a.print("Could not copy file: {s}", .{@errorName(err)});
        return null;
    }
    cwd.createDirPath(io, dst) catch |err| return try a.print("Could not create directory: {s}", .{@errorName(err)});
    var d = cwd.openDir(io, src, .{ .iterate = true }) catch |err| return try a.dupe(u8, @errorName(err));
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch |err| return try a.dupe(u8, @errorName(err))) |e| {
        const s = try fs.joinPath(a, src, e.name);
        const t = try fs.joinPath(a, dst, e.name);
        if (try copyRecursive(a, io, s, t)) |msg| return msg;
    }
    return null;
}

/// Deletes a file or a tree (missing is fine); an error message or null.
pub fn removeAny(a: Allocator, io: Io, path: []const u8) !?[]const u8 {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    const res = if (st.kind == .directory) cwd.deleteTree(io, path) else cwd.deleteFile(io, path);
    res catch |err| return try a.print("Could not permanently delete “{s}”: {s}", .{ path, @errorName(err) });
    return null;
}

/// The process user's SID string ("S-1-5-21-..."), in `a`.
pub fn currentUserSid(a: Allocator) ?[]const u8 {
    if (!is_windows) return null;
    const TOKEN_QUERY: u32 = 0x0008;
    const TokenUser: u32 = 1;
    var token: ?api.HANDLE = null;
    if (api.OpenProcessToken(api.GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return null;
    defer _ = api.CloseHandle(token.?);
    var needed: u32 = 0;
    _ = api.GetTokenInformation(token.?, TokenUser, null, 0, &needed);
    if (needed == 0) return null;
    const buf = a.alignedAlloc(u8, .of(usize), needed) catch return null;
    if (api.GetTokenInformation(token.?, TokenUser, buf.ptr, needed, &needed) == 0) return null;
    // TOKEN_USER { SID_AND_ATTRIBUTES { PSID Sid; DWORD Attributes; } }
    const sid: ?*anyopaque = @as(*const ?*anyopaque, @ptrCast(buf.ptr)).*;
    var out: ?[*:0]u16 = null;
    if (sid == null or api.ConvertSidToStringSidW(sid.?, &out) == 0 or out == null) return null;
    defer _ = api.LocalFree(out);
    return api.fromWide(a, std.mem.span(out.?)) catch null;
}

test "restore targets and moves in a temp folder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const f = try fs.joinPath(a, root, "a.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = f, .data = "x" });
    const t1 = try uniqueRestoreTarget(a, io, f);
    try std.testing.expectEqualStrings("a - Restored.txt", std.fs.path.basename(t1));
    try std.testing.expect((try moveAcross(a, io, f, t1)) == null);
    try std.testing.expect(fs.exists(io, t1) and !fs.exists(io, f));
    const sub = try fs.joinPath(a, root, "d");
    try Io.Dir.cwd().createDirPath(io, try fs.joinPath(a, sub, "e"));
    try std.testing.expect((try copyRecursive(a, io, sub, try fs.joinPath(a, root, "d2"))) == null);
    try std.testing.expect(fs.isDir(io, try fs.joinPath(a, root, "d2" ++ sep ++ "e")));
    try std.testing.expect((try removeAny(a, io, sub)) == null);
    try std.testing.expect(!fs.exists(io, sub));
    try std.testing.expect((try removeAny(a, io, sub)) == null);
}

test "recycle bin items sort newest first" {
    var items = [_]types.TrashItem{
        .{ .id = "", .name = "b", .original_path = "", .original_dir = "", .is_dir = false, .size = 0, .deleted_ms = 1 },
        .{ .id = "", .name = "A", .original_path = "", .original_dir = "", .is_dir = false, .size = 0, .deleted_ms = 1 },
        .{ .id = "", .name = "c", .original_path = "", .original_dir = "", .is_dir = false, .size = 0, .deleted_ms = 5 },
    };
    std.mem.sort(types.TrashItem, &items, {}, newerFirst);
    try std.testing.expectEqualStrings("c", items[0].name);
    try std.testing.expectEqualStrings("A", items[1].name);
    try std.testing.expectEqualStrings("C:\\x", parentWin("C:\\x\\y.txt"));
    try std.testing.expectEqualStrings("y.txt", baseNameWin("C:\\x\\y.txt"));
}
