//! Repository discovery: path keys, walk-up to `.git`, gitdir pointer
//! files, and a cheap fingerprint of the `.git` metadata (VeloFiles'
//! discovery.rs).
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const disk = @import("../../platform/win32/diskio.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const Style = enum { windows, posix };
const is_windows = builtin.os.tag == .windows;

pub const native: Style = if (is_windows) .windows else .posix;

/// A lookup key for `path`: trimmed; on Windows lowercase with `\`, no
/// trailing separator (except `C:\`); elsewhere no trailing `/`.
pub fn normalizePathKey(gpa: Allocator, path: []const u8) ![]u8 {
    return normalizePathKeyStyle(gpa, native, path);
}

pub fn normalizePathKeyStyle(gpa: Allocator, style: Style, path: []const u8) ![]u8 {
    const t = std.mem.trim(u8, path, " \t\r\n");
    const out = try gpa.dupe(u8, t);
    var len = out.len;
    switch (style) {
        .windows => {
            for (out) |*c| c.* = if (c.* == '/') '\\' else std.ascii.toLower(c.*);
            while (len > 3 and out[len - 1] == '\\') len -= 1;
        },
        .posix => while (len > 1 and out[len - 1] == '/') {
            len -= 1;
        },
    }
    return gpa.realloc(out, len);
}

/// A repo-relative POSIX key: slashes trimmed; on Windows `\`->`/` and lowercase.
pub fn normalizeRelKeyStyle(gpa: Allocator, style: Style, rel: []const u8) ![]u8 {
    const t = std.mem.trim(u8, rel, "/");
    const out = try gpa.dupe(u8, t);
    if (style == .windows) for (out) |*c| {
        c.* = if (c.* == '\\') '/' else std.ascii.toLower(c.*);
    };
    return out;
}

pub fn normalizeRelKey(gpa: Allocator, rel: []const u8) ![]u8 {
    return normalizeRelKeyStyle(gpa, native, rel);
}

/// The key of `entry` relative to `root` ("" for the root itself), null if outside.
pub fn repoRelativeKeyStyle(gpa: Allocator, style: Style, root: []const u8, entry: []const u8) !?[]u8 {
    const root_norm = try normalizePathKeyStyle(gpa, style, root);
    defer gpa.free(root_norm);
    const entry_norm = try normalizePathKeyStyle(gpa, style, entry);
    defer gpa.free(entry_norm);
    if (std.mem.eql(u8, root_norm, entry_norm)) return try gpa.alloc(u8, 0);
    const sep: u8 = if (style == .windows) '\\' else '/';
    if (!std.mem.startsWith(u8, entry_norm, root_norm)) return null;
    var rest = entry_norm[root_norm.len..];
    if (root_norm.len == 0 or root_norm[root_norm.len - 1] != sep) {
        if (rest.len == 0 or rest[0] != sep) return null;
        rest = rest[1..];
    }
    // Normalizing the key again would lowercase twice: it is already normalized.
    return try normalizeRelKeyStyle(gpa, style, rest);
}

pub fn repoRelativeKey(gpa: Allocator, root: []const u8, entry: []const u8) !?[]u8 {
    return repoRelativeKeyStyle(gpa, native, root, entry);
}

/// Whether `dir` directly contains `.git` (a folder, or the file of a worktree/submodule).
pub fn hasGitMarker(gpa: Allocator, io: Io, dir: []const u8) bool {
    const marker = fs.joinPath(gpa, dir, ".git") catch return false;
    defer gpa.free(marker);
    _ = Io.Dir.cwd().statFile(io, marker, .{}) catch return false;
    return true;
}

/// The nearest enclosing repository root of `start` (a folder or a file); caller frees.
pub fn findRepoRoot(gpa: Allocator, io: Io, start: []const u8) !?[]u8 {
    var cur: []const u8 = std.mem.trim(u8, start, " \t\r\n");
    if (cur.len == 0) return null;
    if (Io.Dir.cwd().statFile(io, cur, .{})) |st| {
        if (st.kind != .directory) cur = fs.parentDir(cur) orelse return null;
    } else |_| {}
    var n: usize = 0;
    while (n < 64) : (n += 1) {
        if (hasGitMarker(gpa, io, cur)) return try gpa.dupe(u8, cur);
        cur = fs.parentDir(cur) orelse return null;
    }
    return null;
}

/// Resolves `.` and `..` segments lexically (absolute or relative paths).
fn normalizeLexical(gpa: Allocator, path: []const u8) ![]u8 {
    return std.fs.path.resolve(gpa, &.{path});
}

/// The real git directory of `repo_root` (a standard `.git`, or the target of a `gitdir:` file).
pub fn resolveGitDir(gpa: Allocator, io: Io, repo_root: []const u8) !?[]u8 {
    const dot_git = try fs.joinPath(gpa, repo_root, ".git");
    defer gpa.free(dot_git);
    const st = Io.Dir.cwd().statFile(io, dot_git, .{}) catch return null;
    if (st.kind == .directory) return try gpa.dupe(u8, dot_git);
    if (st.kind != .file) return null;
    const text = Io.Dir.cwd().readFileAlloc(io, dot_git, gpa, .limited(4096)) catch return null;
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    const line = std.mem.trim(u8, lines.next() orelse return null, " \t\r");
    if (!std.mem.startsWith(u8, line, "gitdir:")) return null;
    const raw = std.mem.trim(u8, line["gitdir:".len..], " \t");
    if (raw.len == 0) return null;
    if (std.fs.path.isAbsolute(raw)) return try normalizeLexical(gpa, raw);
    const joined = try fs.joinPath(gpa, repo_root, raw);
    defer gpa.free(joined);
    return try normalizeLexical(gpa, joined);
}

fn hashMeta(gpa: Allocator, io: Io, h: *std.hash.Wyhash, dir: []const u8, name: []const u8) void {
    const p = fs.joinPath(gpa, dir, name) catch return;
    defer gpa.free(p);
    hashMetaPath(io, h, p);
}

fn hashMetaPath(io: Io, h: *std.hash.Wyhash, path: []const u8) void {
    if (Io.Dir.cwd().statFile(io, path, .{})) |st| {
        h.update(&.{1});
        h.update(std.mem.asBytes(&st.size));
        h.update(std.mem.asBytes(&st.mtime.nanoseconds));
    } else |_| h.update(&.{0});
}

/// A hash over the mtime and size of HEAD, the index, packed refs, merge
/// state and the current branch ref; 0 when `repo_root` has no git dir.
pub fn metaFingerprint(gpa: Allocator, io: Io, repo_root: []const u8) u64 {
    const git_dir = (resolveGitDir(gpa, io, repo_root) catch return 0) orelse return 0;
    defer gpa.free(git_dir);
    var h: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ "HEAD", "index", "packed-refs", "MERGE_HEAD", "REBASE_HEAD" }) |n| hashMeta(gpa, io, &h, git_dir, n);
    const head_path = fs.joinPath(gpa, git_dir, "HEAD") catch return 0;
    defer gpa.free(head_path);
    if (Io.Dir.cwd().readFileAlloc(io, head_path, gpa, .limited(4096))) |head| {
        defer gpa.free(head);
        const trimmed = std.mem.trim(u8, head, " \t\r\n");
        h.update(trimmed);
        if (std.mem.startsWith(u8, trimmed, "ref:")) {
            const ref_rel = std.mem.trim(u8, trimmed["ref:".len..], " \t");
            if (fs.joinPath(gpa, git_dir, ref_rel)) |direct| {
                defer gpa.free(direct);
                if (fs.exists(io, direct)) {
                    hashMetaPath(io, &h, direct);
                } else commonDirMeta(gpa, io, &h, git_dir, ref_rel);
            } else |_| {}
        }
    } else |_| {}
    return h.final();
}

/// Linked worktrees keep refs under `commondir`.
fn commonDirMeta(gpa: Allocator, io: Io, h: *std.hash.Wyhash, git_dir: []const u8, ref_rel: []const u8) void {
    const cp = fs.joinPath(gpa, git_dir, "commondir") catch return;
    defer gpa.free(cp);
    const raw = Io.Dir.cwd().readFileAlloc(io, cp, gpa, .limited(1024)) catch return;
    defer gpa.free(raw);
    const common_rel = std.mem.trim(u8, raw, " \t\r\n");
    const joined = fs.joinPath(gpa, git_dir, common_rel) catch return;
    defer gpa.free(joined);
    hashMeta(gpa, io, h, joined, ref_rel);
    hashMeta(gpa, io, h, joined, "packed-refs");
}

/// True when `path` is on a fixed or RAM drive (always true off Windows).
pub fn isLocalFixedDrive(path: []const u8) bool {
    const t = std.mem.trim(u8, path, " \t\r\n");
    if (t.len == 0) return false;
    if (is_windows) return disk.isLocalFixedDrive(t);
    return true;
}
