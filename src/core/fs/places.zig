//! Where the user starts: the home folder, the working folder and the
//! quick-access folders (Known Folders on Windows; XDG user dirs, then
//! `$HOME/<Name>`, elsewhere).
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const paths = @import("paths.zig");
const win = @import("win.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// An environment variable's value, owned by `gpa`; null when unset or empty.
pub fn getEnv(gpa: Allocator, name: []const u8) ?[]u8 {
    if (is_windows) return win.getEnv(gpa, name);
    if (!builtin.link_libc) return null;
    var buf: [128]u8 = undefined;
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const v = std.c.getenv(buf[0..name.len :0]) orelse return null;
    const s = std.mem.span(v);
    if (s.len == 0) return null;
    return gpa.dupe(u8, s) catch null;
}

/// The user's home: %USERPROFILE% (Windows), else $HOME, else the working folder.
pub fn homeDir(gpa: Allocator, io: Io) ![]u8 {
    if (is_windows) if (getEnv(gpa, "USERPROFILE")) |p| return p;
    if (getEnv(gpa, "HOME")) |p| return p;
    return std.process.currentPathAlloc(io, gpa) catch gpa.dupe(u8, ".");
}

/// The process's working folder, else the home folder.
pub fn currentDir(gpa: Allocator, io: Io) ![]u8 {
    const cwd = std.process.currentPathAlloc(io, gpa) catch return homeDir(gpa, io);
    defer gpa.free(cwd);
    return gpa.dupe(u8, cwd);
}

const Candidate = struct { id: types.QuickAccessId, label: []const u8, sub: []const u8, xdg: []const u8 };
const candidates = [_]Candidate{
    .{ .id = .desktop, .label = "Desktop", .sub = "Desktop", .xdg = "XDG_DESKTOP_DIR" },
    .{ .id = .downloads, .label = "Downloads", .sub = "Downloads", .xdg = "XDG_DOWNLOAD_DIR" },
    .{ .id = .documents, .label = "Documents", .sub = "Documents", .xdg = "XDG_DOCUMENTS_DIR" },
    .{ .id = .pictures, .label = "Pictures", .sub = "Pictures", .xdg = "XDG_PICTURES_DIR" },
    .{ .id = .music, .label = "Music", .sub = "Music", .xdg = "XDG_MUSIC_DIR" },
    .{ .id = .videos, .label = "Videos", .sub = "Videos", .xdg = "XDG_VIDEOS_DIR" },
};

/// Home, then Desktop, Downloads, Documents, Pictures, Music, Videos when
/// they exist. Everything is allocated in `arena`.
pub fn quickAccess(arena: Allocator, io: Io) ![]types.QuickAccessItem {
    const home = try homeDir(arena, io);
    var items: std.ArrayList(types.QuickAccessItem) = .empty;
    try items.append(arena, .{ .id = .home, .label = "Home", .path = home });
    const user_dirs: ?[]const u8 = if (is_windows) null else readUserDirs(arena, io, home);
    for (candidates) |c| {
        const p = (try knownPath(arena, io, c, home, user_dirs)) orelse continue;
        if (paths.isDir(io, p)) try items.append(arena, .{ .id = c.id, .label = c.label, .path = p });
    }
    return items.items;
}

fn knownPath(arena: Allocator, io: Io, c: Candidate, home: []const u8, user_dirs: ?[]const u8) !?[]const u8 {
    _ = io;
    if (is_windows) {
        if (win.knownFolder(arena, c.id)) |p| return p;
    } else {
        if (getEnv(arena, c.xdg)) |p| return p;
        if (user_dirs) |text| if (try xdgLookup(arena, text, c.xdg, home)) |p| return p;
    }
    return try paths.join(arena, home, c.sub);
}

fn readUserDirs(arena: Allocator, io: Io, home: []const u8) ?[]const u8 {
    const config = getEnv(arena, "XDG_CONFIG_HOME") orelse (paths.join(arena, home, ".config") catch return null);
    const file = paths.join(arena, config, "user-dirs.dirs") catch return null;
    return Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64 * 1024)) catch null;
}

/// The value of `key` in a `user-dirs.dirs` text: `KEY="$HOME/Dir"`.
pub fn xdgLookup(arena: Allocator, text: []const u8, key: []const u8, home: []const u8) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " "), key)) continue;
        const value = std.mem.trim(u8, std.mem.trim(u8, line[eq + 1 ..], " "), "\"");
        if (std.mem.startsWith(u8, value, "$HOME")) {
            const rest = value["$HOME".len..];
            if (rest.len == 0 or std.mem.eql(u8, rest, "/")) return null; // "disabled" per xdg-user-dirs
            return try std.mem.concat(arena, u8, &.{ home, rest });
        }
        if (value.len > 0 and value[0] == '/') return try arena.dupe(u8, value);
        return null;
    }
    return null;
}

test "xdg user dirs are read" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\# comment
        \\XDG_DESKTOP_DIR="$HOME/Bureau"
        \\XDG_MUSIC_DIR="/srv/music"
        \\XDG_VIDEOS_DIR="$HOME/"
    ;
    try std.testing.expectEqualStrings("/h/Bureau", (try xdgLookup(arena, text, "XDG_DESKTOP_DIR", "/h")).?);
    try std.testing.expectEqualStrings("/srv/music", (try xdgLookup(arena, text, "XDG_MUSIC_DIR", "/h")).?);
    try std.testing.expect((try xdgLookup(arena, text, "XDG_VIDEOS_DIR", "/h")) == null);
    try std.testing.expect((try xdgLookup(arena, text, "XDG_PICTURES_DIR", "/h")) == null);
}

test "home and quick access" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const home = try homeDir(arena, io);
    try std.testing.expect(home.len > 0);
    const items = try quickAccess(arena, io);
    try std.testing.expect(items.len >= 1);
    try std.testing.expectEqual(types.QuickAccessId.home, items[0].id);
    try std.testing.expectEqualStrings(home, items[0].path);
    const cwd = try currentDir(std.testing.allocator, io);
    defer std.testing.allocator.free(cwd);
    try std.testing.expect(cwd.len > 0);
}
