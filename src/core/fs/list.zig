//! Directory listings and entry metadata (VeloFiles' `list_dir`,
//! `stat_entries`). Windows enumerates with FindFirstFileExW so the
//! hidden and system attributes come with each entry; other systems use
//! `std.Io.Dir` and a stat per entry.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const kinds = @import("kinds.zig");
const paths = @import("paths.zig");
const win = @import("win.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

pub const Meta = struct {
    is_dir: bool,
    size: u64,
    modified_ms: i64,
    created_ms: i64 = 0,
    /// Windows attributes; 0 elsewhere.
    attributes: u32 = 0,
    readonly: bool = false,
};

pub fn nsToMs(ns: i96) i64 {
    return @intCast(@divFloor(ns, std.time.ns_per_ms));
}

/// Metadata of `path`, symlinks followed; null when it does not exist.
pub fn metadata(gpa: Allocator, io: Io, path: []const u8) ?Meta {
    if (is_windows) {
        const a = win.attrs(gpa, path) orelse return null;
        return .{
            .is_dir = a.isDir(),
            .size = if (a.isDir()) 0 else a.size,
            .modified_ms = a.modified_ms,
            .created_ms = a.created_ms,
            .attributes = a.attributes,
            .readonly = a.attributes & 0x1 != 0,
        };
    }
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return fromStat(st);
}

fn fromStat(st: Io.File.Stat) Meta {
    const dir = st.kind == .directory;
    return .{
        .is_dir = dir,
        .size = if (dir) 0 else st.size,
        .modified_ms = nsToMs(st.mtime.nanoseconds),
        .readonly = st.permissions.readOnly(),
    };
}

/// A FileEntry for `name` in `dir_path` with `meta`, allocated in `arena`.
pub fn makeEntry(arena: Allocator, dir_path: []const u8, name: []const u8, meta: Meta) !types.FileEntry {
    var ext_buf: [64]u8 = undefined;
    const ext = if (meta.is_dir) "" else kinds.lowerExtension(&ext_buf, name);
    return .{
        .name = name,
        .path = try paths.join(arena, dir_path, name),
        .is_dir = meta.is_dir,
        .is_hidden = kinds.isHidden(name, meta.attributes),
        .size = if (meta.is_dir) 0 else meta.size,
        .modified_ms = meta.modified_ms,
        .extension = try arena.dupe(u8, ext),
        .kind = kinds.classifyKind(meta.is_dir, ext),
    };
}

pub const ListError = error{ FileNotFound, AccessDenied, NotDir, OutOfMemory, Unexpected } || Io.Dir.OpenError || Io.Dir.Reader.Error;

/// The entries of the folder at `path`. Protected OS files (hidden and
/// system) are never listed; other hidden entries only with `show_hidden`.
/// The listing owns its memory: `listing.deinit()`.
pub fn listDir(gpa: Allocator, io: Io, path: []const u8, show_hidden: bool) ListError!types.Listing {
    var listing: types.Listing = .{ .arena = .init(gpa), .path = "", .entries = &.{} };
    errdefer listing.arena.deinit();
    const arena = listing.arena.allocator();
    listing.path = try arena.dupe(u8, paths.normalizeListingPath(path));
    var entries: std.ArrayList(types.FileEntry) = .empty;
    if (is_windows) {
        var finder = win.Finder.open(gpa, path) catch |e| return switch (e) {
            error.InvalidWtf8 => error.FileNotFound,
            else => |x| x,
        };
        defer finder.close();
        while (try finder.next(arena)) |f| {
            if (kinds.isProtectedSystem(f.info.attributes)) continue;
            const hidden = kinds.isHidden(f.name, f.info.attributes);
            if (!show_hidden and hidden) continue;
            try entries.append(arena, try makeEntry(arena, path, f.name, .{
                .is_dir = f.info.isDir(),
                .size = f.info.size,
                .modified_ms = f.info.modified_ms,
                .created_ms = f.info.created_ms,
                .attributes = f.info.attributes,
            }));
        }
    } else {
        var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (!show_hidden and kinds.isHidden(e.name, 0)) continue;
            const name = try arena.dupe(u8, e.name);
            const meta: Meta = if (dir.statFile(io, e.name, .{})) |st| fromStat(st) else |_| .{
                .is_dir = false,
                .size = 0,
                .modified_ms = 0,
            };
            try entries.append(arena, try makeEntry(arena, path, name, meta));
        }
    }
    listing.entries = entries.items;
    return listing;
}

/// FileEntry metadata for each path that exists (missing ones skipped),
/// allocated in `arena`. Each entry's path is the given path.
pub fn statEntries(arena: Allocator, io: Io, path_list: []const []const u8) ![]types.FileEntry {
    var out: std.ArrayList(types.FileEntry) = try .initCapacity(arena, path_list.len);
    for (path_list) |p| {
        const meta = metadata(arena, io, p) orelse continue;
        const name = paths.baseName(p);
        if (name.len == 0) continue;
        var e = try makeEntry(arena, "", name, meta);
        e.path = try arena.dupe(u8, p);
        e.name = try arena.dupe(u8, name);
        try out.append(arena, e);
    }
    return out.items;
}
