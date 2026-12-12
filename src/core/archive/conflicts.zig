//! Extraction targets and conflicts: VeloFiles' `validate_extract_target`,
//! the per-entry conflict resolver (skip, keep both as "name - Copy",
//! overwrite, replacing a folder by a file and back), and
//! `inspectExtractConflicts`, which lists what extracting would collide with.
const std = @import("std");
const fs = @import("../fs/fs.zig");
const names = @import("names.zig");
const index = @import("index.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = fs.types;

pub const Resolver = struct {
    /// Lowercased normalized relative path -> policy.
    by_rel: std.StringHashMapUnmanaged(types.ConflictPolicy) = .empty,
    default: types.ConflictPolicy = .overwrite,

    pub const overwrite_all: Resolver = .{};

    pub fn init(gpa: Allocator, rules: []const types.ExtractConflictRule, default: types.ConflictPolicy) !Resolver {
        var r: Resolver = .{ .default = default };
        errdefer r.deinit(gpa);
        for (rules) |rule| {
            const norm = try names.normalizeRelAlloc(gpa, rule.relative_path);
            if (norm.len == 0) {
                gpa.free(norm);
                continue;
            }
            for (norm) |*c| c.* = std.ascii.toLower(c.*);
            const gop = try r.by_rel.getOrPut(gpa, norm);
            if (gop.found_existing) gpa.free(norm);
            gop.value_ptr.* = rule.policy;
        }
        return r;
    }

    pub fn deinit(r: *Resolver, gpa: Allocator) void {
        var it = r.by_rel.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        r.by_rel.deinit(gpa);
    }

    pub fn policyFor(r: *const Resolver, rel: []const u8) types.ConflictPolicy {
        if (r.by_rel.count() == 0) return r.default;
        var buf: [1024]u8 = undefined;
        if (rel.len > buf.len) return r.default;
        const key = std.ascii.lowerString(&buf, rel);
        return r.by_rel.get(key) orelse r.default;
    }

    /// Where a file entry goes: `out` itself, a free "name - Copy" path,
    /// or null to skip it. An existing folder in the way is removed for
    /// overwrite. The returned path is owned by `gpa`.
    pub fn fileTarget(r: *const Resolver, gpa: Allocator, io: Io, rel: []const u8, out: []const u8) !?[]u8 {
        const existing = Io.Dir.cwd().statFile(io, out, .{ .follow_symlinks = false }) catch return try gpa.dupe(u8, out);
        switch (r.policyFor(rel)) {
            .skip => return null,
            .keep_both => {
                const parent = std.fs.path.dirname(out) orelse ".";
                return try fs.uniqueDestination(gpa, io, parent, std.fs.path.basename(out), null);
            },
            .overwrite => {
                if (existing.kind == .directory) try Io.Dir.cwd().deleteTree(io, out);
                return try gpa.dupe(u8, out);
            },
        }
    }

    /// Makes the folder entry `out`; a file in the way is replaced only for overwrite.
    pub fn dirTarget(r: *const Resolver, io: Io, rel: []const u8, out: []const u8) !void {
        if (Io.Dir.cwd().statFile(io, out, .{ .follow_symlinks = false })) |existing| {
            if (existing.kind == .directory) return;
            switch (r.policyFor(rel)) {
                .skip, .keep_both => return,
                .overwrite => try Io.Dir.cwd().deleteFile(io, out),
            }
        } else |_| {}
        try Io.Dir.cwd().createDirPath(io, out);
    }

    /// Whether any entry might not simply overwrite (tools then extract to a staging folder).
    pub fn needsStaging(r: *const Resolver) bool {
        if (r.default != .overwrite) return true;
        var it = r.by_rel.valueIterator();
        while (it.next()) |p| if (p.* != .overwrite) return true;
        return false;
    }
};

/// The folder an extraction writes into (owned by `gpa`), after VeloFiles' checks.
pub fn validateTarget(gpa: Allocator, io: Io, archive_path: []const u8, dest_dir: []const u8, into_subfolder: bool) ![]u8 {
    const st = Io.Dir.cwd().statFile(io, archive_path, .{}) catch return error.ArchiveNotFound;
    if (st.kind == .directory) return error.ArchiveNotFound;
    if (!names.isSupportedArchive(archive_path)) return error.UnsupportedFormat;
    if (std.mem.trim(u8, dest_dir, " \t\r\n").len == 0) return error.DestinationEmpty;
    const dest_exists = fs.exists(io, dest_dir);
    const dest_is_dir = fs.isDir(io, dest_dir);
    if (dest_exists and !dest_is_dir) return error.DestinationNotDirectory;
    if (into_subfolder and !dest_is_dir) return error.DestinationNotDirectory;
    if (into_subfolder) return names.uniqueFolderPath(gpa, io, dest_dir, names.archiveStem(archive_path));
    return gpa.dupe(u8, dest_dir);
}

/// A FileEntry for `rel` inside `archive_path`, in `arena`.
pub fn archiveEntry(arena: Allocator, archive_path: []const u8, rel: []const u8, is_dir: bool, size: u64, modified_ms: i64) !types.FileEntry {
    const name = if (std.mem.findScalarLast(u8, rel, '/')) |i| rel[i + 1 ..] else rel;
    var eb: [32]u8 = undefined;
    const ext = if (is_dir) "" else names.lowerExt(&eb, name);
    return .{
        .name = try arena.dupe(u8, name),
        .path = try arena.print("{s}{s}{c}{s}", .{ types.virtual.archive, archive_path, types.virtual.archive_sep, rel }),
        .is_dir = is_dir,
        .is_hidden = false,
        .size = if (is_dir) 0 else size,
        .modified_ms = modified_ms,
        .extension = try arena.dupe(u8, ext),
        .kind = fs.classifyKind(is_dir, ext),
    };
}

/// Entries that would collide when extracting `archive_path` straight
/// into `dest_dir`; folders merging into folders are not conflicts.
/// Everything is allocated in `arena`.
pub fn inspect(arena: Allocator, gpa: Allocator, io: Io, cache: ?*index.Cache, archive_path: []const u8, dest_dir: []const u8, password: ?[]const u8) ![]types.ExtractConflictItem {
    const dest = try validateTarget(gpa, io, archive_path, dest_dir, false);
    defer gpa.free(dest);
    if (!fs.exists(io, dest)) return &.{};
    const ix = try index.acquire(gpa, io, cache, archive_path, password);
    defer ix.release();
    var out: std.ArrayList(types.ExtractConflictItem) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for (ix.entries) |e| {
        const target = names.safeJoin(gpa, dest, e.path) catch continue;
        defer gpa.free(target);
        const on_disk = try fs.statEntries(arena, io, &.{target});
        if (on_disk.len == 0) continue;
        const existing = on_disk[0];
        if (e.is_dir and existing.is_dir) continue;
        const key = try arena.dupe(u8, e.path);
        for (key) |*c| c.* = std.ascii.toLower(c.*);
        const gop = try seen.getOrPut(gpa, key);
        if (gop.found_existing) continue;
        const ms = if (e.modified_ms != 0) e.modified_ms else ix.archiveMs();
        try out.append(arena, .{
            .relative_path = try arena.dupe(u8, e.path),
            .source = try archiveEntry(arena, archive_path, e.path, e.is_dir, e.size, ms),
            .existing = existing,
        });
    }
    return out.items;
}

test "resolver policies by path" {
    const gpa = std.testing.allocator;
    var r = try Resolver.init(gpa, &.{ .{ .relative_path = "./A/b.txt", .policy = .skip }, .{ .relative_path = "c", .policy = .keep_both } }, .overwrite);
    defer r.deinit(gpa);
    try std.testing.expectEqual(types.ConflictPolicy.skip, r.policyFor("a/B.txt"));
    try std.testing.expectEqual(types.ConflictPolicy.keep_both, r.policyFor("c"));
    try std.testing.expectEqual(types.ConflictPolicy.overwrite, r.policyFor("d"));
    try std.testing.expect(r.needsStaging());
    try std.testing.expect(!Resolver.overwrite_all.needsStaging());
}
