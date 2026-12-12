//! Path helpers: breadcrumbs, parents, watch keys, entry-name rules,
//! unique "name - Copy" names, archive extensions, existence checks.
//! Pure string functions take a `Style` so both path flavours are tested
//! on any host; the plain names use the host's style.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const Error = @import("errors.zig").Error;

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Style = enum { windows, posix };
pub const native: Style = if (builtin.os.tag == .windows) .windows else .posix;
pub const sep: u8 = if (native == .windows) '\\' else '/';

fn isSep(style: Style, c: u8) bool {
    return c == '/' or (style == .windows and c == '\\');
}

/// The parent folder of `path` (a slice of it), null at a root or for a bare name.
pub fn parentDir(path: []const u8) ?[]const u8 {
    return parentDirStyle(native, path);
}

pub fn parentDirStyle(style: Style, path: []const u8) ?[]const u8 {
    const parent = switch (style) {
        .windows => std.fs.path.dirnameWindows(path),
        .posix => std.fs.path.dirnamePosix(path),
    } orelse return null;
    return if (parent.len == 0) null else parent;
}

/// The last component of `path`.
pub fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

/// Breadcrumb segments of `path`, allocated in `arena`.
pub fn pathSegments(arena: Allocator, path: []const u8) ![]types.PathSegment {
    return pathSegmentsStyle(arena, native, path);
}

pub fn pathSegmentsStyle(arena: Allocator, style: Style, path: []const u8) ![]types.PathSegment {
    var out: std.ArrayList(types.PathSegment) = .empty;
    var current: std.ArrayList(u8) = .empty;
    const sep_char: u8 = if (style == .windows) '\\' else '/';
    var i: usize = 0;
    var bare_drive = false;
    var has_root = false;

    if (style == .windows) {
        const p = windowsPrefixLen(path);
        if (p.len > 0) {
            try current.appendSlice(arena, path[0..p.len]);
            i = p.len;
            bare_drive = p.drive;
            has_root = p.unc;
        }
    }
    if (i < path.len and isSep(style, path[i])) has_root = true;
    if (has_root) {
        try current.append(arena, sep_char);
        const full = try arena.dupe(u8, current.items);
        const label = std.mem.trimEnd(u8, full, "\\/");
        try out.append(arena, .{ .label = if (label.len == 0) "/" else label, .path = full });
        bare_drive = false;
    }
    var it = std.mem.tokenizeAny(u8, path[i..], if (style == .windows) "\\/" else "/");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) continue;
        const last = current.last();
        if (last != null and !isSep(style, last.?) and !bare_drive) try current.append(arena, sep_char);
        bare_drive = false;
        try current.appendSlice(arena, part);
        try out.append(arena, .{ .label = part, .path = try arena.dupe(u8, current.items) });
    }
    if (out.items.len == 0 and path.len > 0) try out.append(arena, .{ .label = path, .path = path });
    return out.items;
}

const Prefix = struct { len: usize = 0, drive: bool = false, unc: bool = false };

/// The Windows prefix: `C:`, `\\server\share`, `\\?\C:`, `\\?\UNC\server\share`.
fn windowsPrefixLen(path: []const u8) Prefix {
    const s = struct {
        fn is(c: u8) bool {
            return c == '\\' or c == '/';
        }
        fn skipComponent(p: []const u8, start: usize) usize {
            var j = start;
            while (j < p.len and !is(p[j])) j += 1;
            return j;
        }
        fn drive(p: []const u8, at: usize) bool {
            return p.len >= at + 2 and std.ascii.isAlphabetic(p[at]) and p[at + 1] == ':';
        }
    };
    if (path.len >= 4 and s.is(path[0]) and s.is(path[1]) and (path[2] == '?' or path[2] == '.') and s.is(path[3])) {
        if (s.drive(path, 4)) return .{ .len = 6, .drive = true };
        if (path.len >= 8 and std.ascii.eqlIgnoreCase(path[4..7], "UNC") and s.is(path[7])) {
            const server_end = s.skipComponent(path, 8);
            const share_end = if (server_end < path.len) s.skipComponent(path, server_end + 1) else server_end;
            return .{ .len = share_end, .unc = true };
        }
        return .{ .len = s.skipComponent(path, 4), .unc = true };
    }
    if (path.len >= 3 and s.is(path[0]) and s.is(path[1]) and !s.is(path[2])) {
        const server_end = s.skipComponent(path, 2);
        const share_end = if (server_end < path.len) s.skipComponent(path, server_end + 1) else server_end;
        return .{ .len = share_end, .unc = true };
    }
    if (s.drive(path, 0)) return .{ .len = 2, .drive = true };
    return .{};
}

/// A listing's path: trailing separators dropped unless it is a root (3 chars or less).
pub fn normalizeListingPath(path: []const u8) []const u8 {
    if (path.len > 3 and (path[path.len - 1] == '\\' or path[path.len - 1] == '/')) {
        return std.mem.trimEnd(u8, path, "\\/");
    }
    return path;
}

/// The key a path is compared by (watchers, dedup): trimmed; on Windows
/// with `\` separators, lowercase, without trailing `\` (roots keep one).
pub fn normalizePathKey(gpa: Allocator, path: []const u8) ![]u8 {
    return normalizePathKeyStyle(gpa, native, path);
}

pub fn normalizePathKeyStyle(gpa: Allocator, style: Style, path: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, path, " \t\r\n");
    const out = try gpa.dupe(u8, trimmed);
    var n = out.len;
    switch (style) {
        .windows => {
            for (out) |*c| c.* = if (c.* == '/') '\\' else std.ascii.toLower(c.*);
            while (n > 3 and out[n - 1] == '\\') n -= 1;
        },
        .posix => while (n > 1 and out[n - 1] == '/') {
            n -= 1;
        },
    }
    if (n == out.len) return out;
    return gpa.realloc(out, n);
}

/// Whether the key `key` is `prefix` or lies under it (both normalized keys).
pub fn keyIsUnder(style: Style, key: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, key, prefix)) return true;
    const s: u8 = if (style == .windows) '\\' else '/';
    return key.len > prefix.len and std.mem.startsWith(u8, key, prefix) and key[prefix.len] == s;
}

/// Whether `child` equals `parent` or lies under it, component-wise
/// (Rust's `Path::starts_with`; case-insensitive on Windows).
pub fn pathStartsWith(child: []const u8, parent: []const u8) bool {
    return pathStartsWithStyle(native, child, parent);
}

pub fn pathStartsWithStyle(style: Style, child: []const u8, parent: []const u8) bool {
    const seps = if (style == .windows) "\\/" else "/";
    var a = std.mem.tokenizeAny(u8, child, seps);
    var b = std.mem.tokenizeAny(u8, parent, seps);
    const a_root = child.len > 0 and isSep(style, child[0]);
    const b_root = parent.len > 0 and isSep(style, parent[0]);
    if (a_root != b_root) return false;
    while (b.next()) |pb| {
        const pa = a.next() orelse return false;
        const same = if (style == .windows) std.ascii.eqlIgnoreCase(pa, pb) else std.mem.eql(u8, pa, pb);
        if (!same) return false;
    }
    return true;
}

/// Extensions VeloFiles opens as archives.
pub fn isSupportedArchive(path: []const u8) bool {
    const exts = [_][]const u8{ ".zip", ".3mf", ".7z", ".tar", ".tar.gz", ".tgz", ".gz", ".tar.bz2", ".tbz2", ".tar.xz", ".txz", ".tar.zst", ".tzst", ".rar" };
    for (exts) |e| {
        if (path.len >= e.len and std.ascii.eqlIgnoreCase(path[path.len - e.len ..], e)) return true;
    }
    return false;
}

/// VeloFiles' entry-name rules; `name` is already trimmed.
pub fn validateEntryName(name: []const u8) Error!void {
    return validateEntryNameStyle(native, name);
}

pub fn validateEntryNameStyle(style: Style, name: []const u8) Error!void {
    if (name.len == 0) return error.NameEmpty;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.NameInvalid;
    if (std.mem.indexOfAny(u8, name, "/\\\x00") != null) return error.NameHasSeparator;
    if (style == .windows) {
        for (name) |c| if (c < 0x20 or std.mem.indexOfScalar(u8, ":*?\"<>|", c) != null) return error.NameHasInvalidChars;
        if (name[name.len - 1] == '.' or name[name.len - 1] == ' ') return error.NameTrailingSpaceOrPeriod;
        if (isReservedDeviceName(name)) return error.NameReserved;
    }
}

fn isReservedDeviceName(name: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, name, '.') orelse name.len;
    const stem = std.mem.trimEnd(u8, name[0..dot], " ");
    const fixed = [_][]const u8{ "CON", "PRN", "AUX", "NUL" };
    for (fixed) |r| if (std.ascii.eqlIgnoreCase(stem, r)) return true;
    if (stem.len == 4 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
        return stem[3] >= '1' and stem[3] <= '9';
    }
    return false;
}

/// `parent` joined with `name`, with the host separator.
pub fn join(gpa: Allocator, parent: []const u8, name: []const u8) ![]u8 {
    if (parent.len == 0) return gpa.dupe(u8, name);
    const last = parent[parent.len - 1];
    if (isSep(native, last) or (native == .windows and parent.len == 2 and parent[1] == ':'))
        return std.mem.concat(gpa, u8, &.{ parent, name });
    return std.mem.concat(gpa, u8, &.{ parent, &.{sep}, name });
}

/// Whether something exists at `path` (symlinks followed).
pub fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

pub fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

/// The n-th candidate name for `name`: `stem - Copy.ext`, `stem - Copy (n).ext`.
pub fn copyName(gpa: Allocator, name: []const u8, n: u64) ![]u8 {
    const ext = std.fs.path.extension(name);
    const has_ext = ext.len > 1;
    const stem = if (has_ext) std.fs.path.stem(name) else name;
    const tail = if (has_ext) ext else "";
    if (n == 1) return gpa.print("{s} - Copy{s}", .{ stem, tail });
    return gpa.print("{s} - Copy ({d}){s}", .{ stem, n, tail });
}

/// A free path for `name` in `dest_dir`: the name itself, else its copy names.
/// `taken` adds names already claimed (lowercased full paths) to the check.
pub fn uniqueDestination(gpa: Allocator, io: Io, dest_dir: []const u8, name: []const u8, taken: ?*const std.StringHashMapUnmanaged(void)) ![]u8 {
    const first = try join(gpa, dest_dir, name);
    if (!isTaken(gpa, io, first, taken)) return first;
    gpa.free(first);
    var n: u64 = 1;
    while (true) : (n += 1) {
        const candidate_name = try copyName(gpa, name, n);
        defer gpa.free(candidate_name);
        const candidate = try join(gpa, dest_dir, candidate_name);
        if (!isTaken(gpa, io, candidate, taken)) return candidate;
        gpa.free(candidate);
    }
}

fn isTaken(gpa: Allocator, io: Io, path: []const u8, taken: ?*const std.StringHashMapUnmanaged(void)) bool {
    if (exists(io, path)) return true;
    const set = taken orelse return false;
    const key = gpa.dupe(u8, path) catch return true;
    defer gpa.free(key);
    for (key) |*c| c.* = std.ascii.toLower(c.*);
    return set.contains(key);
}
