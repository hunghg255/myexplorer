//! `git status --porcelain=v2 --branch -z` parser, the folder bubbling
//! rollup and per-entry resolution (VeloFiles' status.rs).
const std = @import("std");
const types = @import("types.zig");
const discovery = @import("discovery.zig");

const Allocator = std.mem.Allocator;
const Kind = types.StatusKind;
pub const Style = discovery.Style;

const KindMap = std.StringHashMapUnmanaged(Kind);
const KeySet = std.StringHashMapUnmanaged(void);

/// One repository's parsed status; refcounted so jobs keep reading it
/// while the cache replaces it.
pub const RepoStatus = struct {
    gpa: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    style: Style,
    repo_root: []u8,
    /// The strings inside are owned by `repo_root_dup` / `branch_dup`.
    summary: types.RepoSummary,
    branch_dup: []u8,
    /// Repo-relative file path -> dirty status.
    file_statuses: KindMap = .empty,
    /// Repo-relative folder ("" = repo root) -> bubbled dirty status.
    dir_statuses: KindMap = .empty,
    /// Untracked folders (from `? dir/`).
    untracked_dirs: KeySet = .empty,
    /// Ignored files and folders (from `! path`).
    ignored_paths: KeySet = .empty,
    fingerprint: u64 = 0,
    /// When the snapshot was computed (monotonic ms).
    computed_ms: i64 = 0,

    pub fn ref(r: *RepoStatus) *RepoStatus {
        _ = r.refs.fetchAdd(1, .monotonic);
        return r;
    }

    pub fn unref(r: *RepoStatus) void {
        if (r.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = r.gpa;
        freeMap(gpa, &r.file_statuses);
        freeMap(gpa, &r.dir_statuses);
        freeSet(gpa, &r.untracked_dirs);
        freeSet(gpa, &r.ignored_paths);
        gpa.free(r.repo_root);
        gpa.free(r.branch_dup);
        gpa.destroy(r);
    }

    /// The aggregated status of the repository root.
    pub fn rootStatus(r: *const RepoStatus) Kind {
        return r.dir_statuses.get("") orelse .clean;
    }

    /// Status of `entry_path` (a path inside this repo) for the browsed
    /// folder's listing; strings are allocated in `out`.
    pub fn resolveEntry(r: *const RepoStatus, out: Allocator, entry_path: []const u8, is_dir: bool, include_ignored: bool) !types.EntryStatus {
        const rel = (try discovery.repoRelativeKeyStyle(r.gpa, r.style, r.repo_root, entry_path)) orelse
            return .{ .path = entry_path, .status = .none };
        defer r.gpa.free(rel);
        if (rel.len == 0) return .{
            .path = entry_path,
            .status = r.rootStatus(),
            .is_repo_root = true,
            .branch = if (r.summary.branch.len == 0) null else try out.dupe(u8, r.summary.branch),
            .ahead = r.summary.ahead,
            .behind = r.summary.behind,
        };
        // Never badge `.git` or what is inside it.
        if (std.mem.eql(u8, rel, ".git") or std.mem.startsWith(u8, rel, ".git/")) return .{ .path = entry_path, .status = .none };
        const direct = if (is_dir) r.dir_statuses.get(rel) else r.file_statuses.get(rel);
        const status: Kind = direct orelse if (matchesPrefix(&r.untracked_dirs, rel))
            .untracked
        else if (matchesPrefix(&r.ignored_paths, rel))
            (if (include_ignored) Kind.ignored else Kind.none)
        else
            .clean;
        return .{ .path = entry_path, .status = status };
    }

    /// True when `rel` or an ancestor folder of it is in `ignored_paths`.
    pub fn isIgnored(r: *const RepoStatus, rel: []const u8) bool {
        return matchesPrefix(&r.ignored_paths, rel);
    }
};

fn freeMap(gpa: Allocator, m: *KindMap) void {
    var it = m.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    m.deinit(gpa);
}

fn freeSet(gpa: Allocator, s: *KeySet) void {
    var it = s.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    s.deinit(gpa);
}

fn matchesPrefix(set: *const KeySet, rel: []const u8) bool {
    if (set.count() == 0) return false;
    if (set.contains(rel)) return true;
    var cur = rel;
    while (std.mem.findScalarLast(u8, cur, '/')) |i| {
        cur = cur[0..i];
        if (set.contains(cur)) return true;
    }
    return false;
}

fn mergeKind(gpa: Allocator, m: *KindMap, key: []const u8, kind: Kind) !void {
    const gop = try m.getOrPut(gpa, key);
    if (gop.found_existing) {
        gop.value_ptr.* = gop.value_ptr.mergeDirty(kind);
        return;
    }
    gop.key_ptr.* = gpa.dupe(u8, key) catch |e| {
        _ = m.remove(key);
        return e;
    };
    gop.value_ptr.* = kind;
}

fn addKey(gpa: Allocator, s: *KeySet, key: []const u8) !void {
    const gop = try s.getOrPut(gpa, key);
    if (gop.found_existing) return;
    gop.key_ptr.* = gpa.dupe(u8, key) catch |e| {
        _ = s.remove(key);
        return e;
    };
}

/// Adds `kind` to every ancestor folder of `rel` and to the root "".
fn bubble(gpa: Allocator, dirs: *KindMap, rel: []const u8, kind: Kind) !void {
    if (kind.dirtyRank() == 0) return;
    try mergeKind(gpa, dirs, "", kind);
    var cur = rel;
    while (std.mem.findScalarLast(u8, cur, '/')) |i| {
        cur = cur[0..i];
        try mergeKind(gpa, dirs, cur, kind);
    }
}

/// Splits off `n` space-delimited fields; the tail is everything after (it may contain spaces).
fn splitFields(rec: []const u8, comptime n: usize) ?struct { fields: [n][]const u8, tail: []const u8 } {
    var fields: [n][]const u8 = undefined;
    var rest = rec;
    for (0..n) |i| {
        const idx = std.mem.findScalar(u8, rest, ' ') orelse return null;
        fields[i] = rest[0..idx];
        rest = rest[idx + 1 ..];
    }
    return .{ .fields = fields, .tail = rest };
}

const Xy = struct { kind: Kind, staged: bool, modified_or_deleted: bool };

fn classifyXy(xy: []const u8, sub: []const u8) Xy {
    const x: u8 = if (xy.len > 0) xy[0] else '.';
    const y: u8 = if (xy.len > 1) xy[1] else '.';
    const staged = x != '.';
    const mod_or_del = switch (x) {
        'M', 'T', 'R', 'C', 'D' => true,
        else => y == 'M' or y == 'T' or y == 'D',
    };
    // A submodule with only untracked content in its work tree (`S..U`).
    if (sub.len > 0 and sub[0] == 'S' and x == '.' and y == 'M') {
        const committed_or_dirty = (sub.len > 1 and sub[1] == 'C') or (sub.len > 2 and sub[2] == 'M');
        if (!committed_or_dirty and sub.len > 3 and sub[3] == 'U') return .{ .kind = .untracked, .staged = false, .modified_or_deleted = false };
    }
    const kind: Kind = if (x == 'D' or y == 'D')
        .deleted
    else if (y == 'M' or y == 'T' or x == 'M' or x == 'T' or x == 'R' or x == 'C')
        .modified
    else if (x == 'A')
        .added
    else
        .modified;
    return .{ .kind = kind, .staged = staged, .modified_or_deleted = mod_or_del };
}

/// Parses `raw` (NUL-delimited porcelain v2 output) of the repo at `repo_root`.
pub fn parse(gpa: Allocator, style: Style, repo_root: []const u8, raw: []const u8, fingerprint: u64, now_ms: i64) !*RepoStatus {
    const r = try gpa.create(RepoStatus);
    errdefer gpa.destroy(r);
    r.* = .{
        .gpa = gpa,
        .style = style,
        .repo_root = try gpa.dupe(u8, repo_root),
        .summary = undefined,
        .branch_dup = &.{},
        .fingerprint = fingerprint,
        .computed_ms = now_ms,
    };
    errdefer {
        freeMap(gpa, &r.file_statuses);
        freeMap(gpa, &r.dir_statuses);
        freeSet(gpa, &r.untracked_dirs);
        freeSet(gpa, &r.ignored_paths);
        gpa.free(r.repo_root);
    }

    var head: []const u8 = "";
    var oid: []const u8 = "";
    var detached = false;
    var ahead: u32 = 0;
    var behind: u32 = 0;
    var modified: u32 = 0;
    var staged: u32 = 0;
    var untracked: u32 = 0;
    var conflicts: u32 = 0;

    var it = std.mem.splitScalar(u8, raw, 0);
    while (it.next()) |rec| {
        if (rec.len == 0) continue;
        if (std.mem.startsWith(u8, rec, "# ")) {
            const h = rec[2..];
            if (std.mem.startsWith(u8, h, "branch.head ")) {
                const v = std.mem.trim(u8, h["branch.head ".len..], " \t");
                if (std.mem.eql(u8, v, "(detached)")) detached = true else head = v;
            } else if (std.mem.startsWith(u8, h, "branch.oid ")) {
                const v = std.mem.trim(u8, h["branch.oid ".len..], " \t");
                if (!std.mem.eql(u8, v, "(initial)")) oid = v;
            } else if (std.mem.startsWith(u8, h, "branch.ab ")) {
                var toks = std.mem.tokenizeAny(u8, h["branch.ab ".len..], " \t");
                while (toks.next()) |t| {
                    if (t[0] == '+') ahead = std.fmt.parseInt(u32, t[1..], 10) catch 0;
                    if (t[0] == '-') behind = std.fmt.parseInt(u32, t[1..], 10) catch 0;
                }
            }
            continue;
        }
        if (std.mem.startsWith(u8, rec, "1 ")) {
            const sp = splitFields(rec, 8) orelse continue;
            const c = classifyXy(sp.fields[1], sp.fields[2]);
            if (c.staged) staged += 1;
            if (c.modified_or_deleted) modified += 1 else if (c.kind == .untracked) untracked += 1;
            const rel = try discovery.normalizeRelKeyStyle(gpa, style, sp.tail);
            defer gpa.free(rel);
            if (rel.len == 0) continue;
            try mergeKind(gpa, &r.file_statuses, rel, c.kind);
            if (sp.fields[2].len > 0 and sp.fields[2][0] == 'S') try mergeKind(gpa, &r.dir_statuses, rel, c.kind);
            try bubble(gpa, &r.dir_statuses, rel, c.kind);
        } else if (std.mem.startsWith(u8, rec, "2 ")) {
            _ = it.next(); // the original path of the rename
            const sp = splitFields(rec, 9) orelse continue;
            const c = classifyXy(sp.fields[1], sp.fields[2]);
            if (c.staged) staged += 1;
            if (c.modified_or_deleted) modified += 1;
            const rel = try discovery.normalizeRelKeyStyle(gpa, style, sp.tail);
            defer gpa.free(rel);
            if (rel.len == 0) continue;
            try mergeKind(gpa, &r.file_statuses, rel, c.kind);
            try bubble(gpa, &r.dir_statuses, rel, c.kind);
        } else if (std.mem.startsWith(u8, rec, "u ")) {
            const sp = splitFields(rec, 10) orelse continue;
            conflicts += 1;
            const rel = try discovery.normalizeRelKeyStyle(gpa, style, sp.tail);
            defer gpa.free(rel);
            if (rel.len == 0) continue;
            try mergeKind(gpa, &r.file_statuses, rel, .conflict);
            try bubble(gpa, &r.dir_statuses, rel, .conflict);
        } else if (std.mem.startsWith(u8, rec, "? ")) {
            untracked += 1;
            const path = rec[2..];
            const is_dir_entry = std.mem.endsWith(u8, path, "/");
            const rel = try discovery.normalizeRelKeyStyle(gpa, style, path);
            defer gpa.free(rel);
            if (rel.len == 0) continue;
            if (is_dir_entry) {
                try addKey(gpa, &r.untracked_dirs, rel);
                try mergeKind(gpa, &r.dir_statuses, rel, .untracked);
            } else try mergeKind(gpa, &r.file_statuses, rel, .untracked);
            try bubble(gpa, &r.dir_statuses, rel, .untracked);
        } else if (std.mem.startsWith(u8, rec, "! ")) {
            const rel = try discovery.normalizeRelKeyStyle(gpa, style, rec[2..]);
            defer gpa.free(rel);
            if (rel.len > 0) try addKey(gpa, &r.ignored_paths, rel);
        }
    }

    const branch: []const u8 = if (detached)
        (if (oid.len >= 7) oid[0..7] else if (oid.len > 0) oid else "HEAD")
    else if (head.len > 0) head else "HEAD";
    r.branch_dup = try gpa.dupe(u8, branch);
    r.summary = .{
        .repo_root = r.repo_root,
        .branch = r.branch_dup,
        .detached = detached,
        .ahead = ahead,
        .behind = behind,
        .modified_count = modified,
        .staged_count = staged,
        .untracked_count = untracked,
        .conflict_count = conflicts,
        .is_clean = conflicts == 0 and modified == 0 and staged == 0 and untracked == 0 and r.dir_statuses.count() == 0,
    };
    return r;
}
