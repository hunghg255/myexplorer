//! The freedesktop.org Trash (spec 1.0) used off Windows: `<root>/files`
//! holds trashed entries under unique names, `<root>/info/<name>.trashinfo`
//! records where each came from (`Path`, percent-encoded) and when
//! (`DeletionDate`, local time). The home trash root is
//! `$XDG_DATA_HOME/Trash` (`~/.local/share/Trash`). Every function takes
//! the root, so tests use a temp folder.
const std = @import("std");
const types = @import("types.zig");
const fs = @import("../fs/fs.zig");
const tz = @import("../../platform/win32/tz.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const info_ext = ".trashinfo";

/// The home trash root, in `a`.
pub fn homeTrash(a: Allocator, io: Io) ![]const u8 {
    if (fs.getEnv(a, "XDG_DATA_HOME")) |d| if (std.fs.path.isAbsolute(d)) return fs.joinPath(a, d, "Trash");
    const home = try fs.homeDir(a, io);
    return fs.joinPath(a, home, ".local/share/Trash");
}

pub fn filesDir(a: Allocator, root: []const u8) ![]const u8 {
    return fs.joinPath(a, root, "files");
}

fn infoPath(a: Allocator, root: []const u8, name: []const u8) ![]const u8 {
    const file = try std.mem.concat(a, u8, &.{ name, info_ext });
    return fs.joinPath(a, try fs.joinPath(a, root, "info"), file);
}

/// The `n`th candidate name: `name`, then `stem.2.ext`, `stem.3.ext`...
fn candidate(a: Allocator, name: []const u8, n: u32) ![]const u8 {
    if (n <= 1) return name;
    const ext = std.fs.path.extension(name);
    const stem = if (ext.len == name.len) name else name[0 .. name.len - ext.len];
    return a.print("{s}.{d}{s}", .{ stem, n, ext });
}

/// Moves `path` into the trash at `root`, writing its `.trashinfo` first
/// (as the spec asks); an error message (in `a`) or null. `now_s` is the
/// deletion time, Unix seconds.
pub fn trashPath(a: Allocator, io: Io, root: []const u8, path: []const u8, now_s: i64) !?[]const u8 {
    const cwd = Io.Dir.cwd();
    const files = try filesDir(a, root);
    const info_dir = try fs.joinPath(a, root, "info");
    inline for (.{ files, info_dir }) |d| cwd.createDirPath(io, d) catch |err|
        return try a.print("Could not access Trash directory: {s}", .{@errorName(err)});
    const name = std.fs.path.basename(path);
    if (name.len == 0) return try a.print("Invalid path: {s}", .{path});
    const content = try infoText(a, path, now_s + @as(i64, tz.offsetMinutes()) * 60);
    var n: u32 = 1;
    while (n < 100_000) : (n += 1) {
        const cand = try candidate(a, name, n);
        const info = try infoPath(a, root, cand);
        // The exclusive create reserves the name (other trashers race too).
        var f = cwd.createFile(io, info, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return try a.print("Could not write Trash info for “{s}”: {s}", .{ path, @errorName(err) }),
        };
        const wrote = f.writeStreamingAll(io, content);
        f.close(io);
        const dst = try fs.joinPath(a, files, cand);
        if (wrote) |_| {} else |err| {
            cwd.deleteFile(io, info) catch {};
            return try a.print("Could not write Trash info for “{s}”: {s}", .{ path, @errorName(err) });
        }
        if (fs.exists(io, dst)) {
            // An entry without its info file: leave both alone, try the next name.
            cwd.deleteFile(io, info) catch {};
            continue;
        }
        if (try @import("trash_list.zig").moveAcross(a, io, path, dst)) |msg| {
            cwd.deleteFile(io, info) catch {};
            return try a.print("Could not move “{s}” to Trash: {s}", .{ path, msg });
        }
        return null;
    }
    return try a.print("Could not move “{s}” to Trash: no free name.", .{path});
}

/// The `.trashinfo` text of `path`, deleted at `local_s` (local time).
pub fn infoText(a: Allocator, path: []const u8, local_s: i64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "[Trash Info]\nPath=");
    try percentEncode(a, &out, path);
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(0, local_s)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    try out.print(a, "\nDeletionDate={d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}\n", .{
        yd.year, md.month.numeric(), @as(u32, md.day_index) + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
    return out.items;
}

fn percentEncode(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~', '/' => try out.append(a, c),
        else => try out.print(a, "%{X:0>2}", .{c}),
    };
}

fn percentDecode(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    return out.items;
}

pub const Info = struct { path: []const u8, deleted_ms: i64 };

/// Parses a `.trashinfo` file; null without a `Path` key in `[Trash Info]`.
pub fn parseInfo(a: Allocator, text: []const u8) !?Info {
    var in_group = false;
    var path: ?[]const u8 = null;
    var deleted_ms: i64 = 0;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[Trash Info]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "Path")) {
            path = try percentDecode(a, value);
        } else if (std.mem.eql(u8, key, "DeletionDate")) {
            if (parseDate(value)) |local_s| deleted_ms = (local_s - @as(i64, tz.offsetMinutes()) * 60) * std.time.ms_per_s;
        }
    }
    const p = path orelse return null;
    if (p.len == 0) return null;
    return .{ .path = p, .deleted_ms = deleted_ms };
}

/// `YYYY-MM-DDThh:mm:ss` as seconds since 1970 (in the same zone).
fn parseDate(s: []const u8) ?i64 {
    if (s.len < 19 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return null;
    const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(i64, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, s[8..10], 10) catch return null;
    const h = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
    const mi = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31) return null;
    // Days from civil (Howard Hinnant's algorithm).
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = @mod(mo + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return days * 86400 + h * 3600 + mi * 60 + sec;
}

/// The info of the trashed entry `id` (`<root>/files/<name>`), or null.
pub fn readInfo(a: Allocator, io: Io, root: []const u8, id: []const u8) ?Info {
    const info = infoPath(a, root, std.fs.path.basename(id)) catch return null;
    const text = Io.Dir.cwd().readFileAlloc(io, info, a, .limited(64 * 1024)) catch return null;
    return parseInfo(a, text) catch null;
}

/// Deletes the info file of the trashed entry `id` (missing is fine).
pub fn removeInfo(a: Allocator, io: Io, root: []const u8, id: []const u8) void {
    const info = infoPath(a, root, std.fs.path.basename(id)) catch return;
    Io.Dir.cwd().deleteFile(io, info) catch {};
}

/// Appends the entries of `<root>/files` to `items`: where they came from
/// and when, from their info files (an entry without one shows the Trash
/// folder as its location and its modification time).
pub fn list(a: Allocator, io: Io, root: []const u8, items: *std.ArrayList(types.TrashItem)) !void {
    const files = try filesDir(a, root);
    var d = Io.Dir.cwd().openDir(io, files, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        const st = d.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        const id = try fs.joinPath(a, files, e.name);
        const is_dir = st.kind == .directory;
        const info = readInfo(a, io, root, id);
        const original = if (info) |i| i.path else id;
        try items.append(a, .{
            .id = id,
            .name = if (info != null) std.fs.path.basename(original) else try a.dupe(u8, e.name),
            .original_path = original,
            .original_dir = if (info != null) (std.fs.path.dirname(original) orelse "") else files,
            .is_dir = is_dir,
            .size = if (is_dir) 0 else st.size,
            .deleted_ms = if (info) |i| i.deleted_ms else @intCast(@max(0, @divTrunc(st.mtime.nanoseconds, std.time.ns_per_ms))),
        });
    }
}

/// Empties `<root>/files` and `<root>/info`; an error message or null.
pub fn empty(a: Allocator, io: Io, root: []const u8) !?[]const u8 {
    const trash_list = @import("trash_list.zig");
    for ([_][]const u8{ "files", "info" }) |sub| {
        const dir = try fs.joinPath(a, root, sub);
        var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            if (try trash_list.removeAny(a, io, try fs.joinPath(a, dir, e.name))) |msg| return msg;
        }
    }
    return null;
}

test {
    _ = @import("trash_xdg_test.zig");
}
