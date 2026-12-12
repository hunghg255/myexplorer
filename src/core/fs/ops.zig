//! Synchronous mutations (VeloFiles' ops.rs): create, write, rename,
//! delete, copy/move with conflict policies, exact moves for undo.
//! Run them on a worker (core/jobs) unless they are tiny.
const std = @import("std");
const types = @import("types.zig");
const paths = @import("paths.zig");
const copy = @import("copy.zig");
const Watcher = @import("watch.zig").Watcher;
const message = @import("errors.zig").message;

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Creates the folder `name` (trimmed, validated) in `parent`; returns its path (owned by `gpa`).
pub fn createDir(gpa: Allocator, io: Io, parent: []const u8, name: []const u8) ![]u8 {
    const target = try newTarget(gpa, io, parent, name);
    errdefer gpa.free(target);
    try Io.Dir.cwd().createDir(io, target, .default_dir);
    return target;
}

/// Creates the empty file `name` (trimmed, validated) in `parent`; returns its path.
pub fn createFile(gpa: Allocator, io: Io, parent: []const u8, name: []const u8) ![]u8 {
    const target = try newTarget(gpa, io, parent, name);
    errdefer gpa.free(target);
    const f = try Io.Dir.cwd().createFile(io, target, .{ .exclusive = true });
    f.close(io);
    return target;
}

fn newTarget(gpa: Allocator, io: Io, parent: []const u8, name: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    try paths.validateEntryName(trimmed);
    const target = try paths.join(gpa, parent, trimmed);
    if (paths.exists(io, target)) {
        gpa.free(target);
        return error.AlreadyExists;
    }
    return target;
}

/// Writes `content` to `path`, creating or replacing the file.
pub fn writeTextFile(io: Io, path: []const u8, content: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content });
}

/// Renames `path` to `new_name` in its folder; returns the new path.
pub fn renameEntry(gpa: Allocator, io: Io, path: []const u8, new_name: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, new_name, " \t\r\n");
    try paths.validateEntryName(trimmed);
    const parent = paths.parentDir(path) orelse return error.RootRename;
    const dst = try paths.join(gpa, parent, trimmed);
    errdefer gpa.free(dst);
    if (std.mem.eql(u8, dst, path)) return dst;
    // A case-only rename on Windows finds the source itself: allow it.
    if (paths.exists(io, dst) and !copy.sameExistingPath(gpa, io, path, dst)) return error.AlreadyExists;
    try Io.Dir.rename(.cwd(), path, .cwd(), dst, io);
    return dst;
}

/// Permanently deletes `path_list` (missing ones skipped); returns how many
/// were removed. Watchers on or under them are stopped first.
pub fn deleteEntries(io: Io, path_list: []const []const u8, watcher: ?*Watcher) !u32 {
    if (watcher) |w| w.unwatchUnder(path_list);
    var count: u32 = 0;
    for (path_list) |p| {
        if (!paths.exists(io, p)) continue;
        try copy.removePath(io, p);
        count += 1;
    }
    return count;
}

/// Moves `from` to exactly `to` (undo/redo): fails when `to` exists or its folder does not.
pub fn moveExact(gpa: Allocator, io: Io, from: []const u8, to: []const u8) !void {
    if (!paths.exists(io, from)) return error.SourceMissing;
    if (std.mem.eql(u8, from, to)) return;
    if (paths.exists(io, to)) return error.DestinationExists;
    if (paths.parentDir(to)) |parent| if (!paths.isDir(io, parent)) return error.DestinationParentMissing;
    const buf = try gpa.alloc(u8, copy.chunk_size);
    defer gpa.free(buf);
    try copy.movePath(gpa, io, from, to, 0, buf, null);
}

/// Copies or moves `src` into `dest_dir` with `policy`; null when skipped.
/// The pair is allocated in `arena`.
pub fn transferEntryWithPolicy(arena: Allocator, gpa: Allocator, io: Io, src: []const u8, dest_dir: []const u8, kind: types.TransferKind, policy: types.ConflictPolicy) !?types.TransferPair {
    if (!paths.isDir(io, dest_dir)) return error.DestinationNotDirectory;
    const buf = try gpa.alloc(u8, copy.chunk_size);
    defer gpa.free(buf);
    const out = (try copy.transferOne(gpa, io, src, dest_dir, kind, policy, 0, buf, null)) orelse return null;
    defer freePair(gpa, out.pair);
    return try dupePair(arena, out.pair);
}

/// Copies/moves each source into `dest_dir` (names made unique), stopping
/// at the first failure; reports what completed. Allocated in `arena`.
pub fn transferEntries(arena: Allocator, gpa: Allocator, io: Io, sources: []const []const u8, dest_dir: []const u8, kind: types.TransferKind) !types.TransferResult {
    var done: std.ArrayList(types.TransferPair) = .empty;
    if (!paths.isDir(io, dest_dir)) return .{
        .completed = &.{},
        .error_message = try arena.print("Destination “{s}” is not a directory.", .{dest_dir}),
    };
    const buf = try gpa.alloc(u8, copy.chunk_size);
    defer gpa.free(buf);
    for (sources) |src| {
        const out = copy.transferOne(gpa, io, src, dest_dir, kind, .keep_both, 0, buf, null) catch |err| {
            return .{ .completed = done.items, .error_message = try arena.print("“{s}”: {s}", .{ src, message(err) }) };
        };
        const o = out.?; // keep_both never skips
        defer freePair(gpa, o.pair);
        try done.append(arena, try dupePair(arena, o.pair));
    }
    return .{ .completed = done.items };
}

/// The older all-or-error API: missing sources are skipped, names made
/// unique, the first failure returned. Pairs are allocated in `arena`.
pub fn copyEntries(arena: Allocator, gpa: Allocator, io: Io, sources: []const []const u8, dest_dir: []const u8) ![]types.TransferPair {
    return legacy(arena, gpa, io, sources, dest_dir, .copy);
}

pub fn moveEntries(arena: Allocator, gpa: Allocator, io: Io, sources: []const []const u8, dest_dir: []const u8) ![]types.TransferPair {
    return legacy(arena, gpa, io, sources, dest_dir, .move);
}

fn legacy(arena: Allocator, gpa: Allocator, io: Io, sources: []const []const u8, dest_dir: []const u8, kind: types.TransferKind) ![]types.TransferPair {
    if (!paths.isDir(io, dest_dir)) return error.DestinationNotDirectory;
    const buf = try gpa.alloc(u8, copy.chunk_size);
    defer gpa.free(buf);
    var done: std.ArrayList(types.TransferPair) = .empty;
    for (sources) |src| {
        if (!paths.exists(io, src)) continue;
        const o = (try copy.transferOne(gpa, io, src, dest_dir, kind, .keep_both, 0, buf, null)).?;
        defer freePair(gpa, o.pair);
        try done.append(arena, try dupePair(arena, o.pair));
    }
    return done.items;
}

pub fn dupePair(a: Allocator, p: types.TransferPair) !types.TransferPair {
    return .{ .from = try a.dupe(u8, p.from), .to = try a.dupe(u8, p.to) };
}

pub fn freePair(a: Allocator, p: types.TransferPair) void {
    a.free(p.from);
    a.free(p.to);
}
