//! Per-repository status cache (VeloFiles' cache.rs): an LRU of parsed
//! statuses with single-flight scans, a fingerprint recheck before reuse,
//! an error cooldown, and the folder -> repo root discovery cache.
const std = @import("std");
const cli_mod = @import("cli.zig");
const discovery = @import("discovery.zig");
const porcelain = @import("porcelain.zig");
const types = @import("types.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const RepoStatus = porcelain.RepoStatus;

const Cached = struct { data: *RepoStatus, last_used_ms: i64 };

pub const Cache = struct {
    gpa: Allocator,
    io: Io,
    cli: *cli_mod.Cli,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    repos: std.StringHashMapUnmanaged(Cached) = .empty,
    /// Folder key -> repo root (null = not in a repository).
    roots: std.StringHashMapUnmanaged(?[]u8) = .empty,
    in_flight: std.StringHashMapUnmanaged(void) = .empty,
    cooldowns: std.StringHashMapUnmanaged(i64) = .empty,

    max_repos: usize = 32,
    max_roots: usize = 512,
    error_cooldown_ms: i64 = 20_000,
    fingerprint_recheck_ms: i64 = 800,
    max_ttl_ms: i64 = 30_000,

    pub fn init(gpa: Allocator, io: Io, cli: *cli_mod.Cli) Cache {
        return .{ .gpa = gpa, .io = io, .cli = cli };
    }

    pub fn deinit(c: *Cache) void {
        c.clearAll();
        c.repos.deinit(c.gpa);
        c.roots.deinit(c.gpa);
        c.in_flight.deinit(c.gpa);
        c.cooldowns.deinit(c.gpa);
    }

    pub fn nowMs(c: *const Cache) i64 {
        return Io.Timestamp.now(c.io, .awake).toMilliseconds();
    }

    fn lock(c: *Cache) void {
        c.mutex.lockUncancelable(c.io);
    }

    fn unlock(c: *Cache) void {
        c.mutex.unlock(c.io);
    }

    /// The nearest enclosing repo root of `dir` (cached); caller frees.
    pub fn cachedFindRepoRoot(c: *Cache, out: Allocator, dir: []const u8) !?[]u8 {
        const key = try discovery.normalizePathKey(c.gpa, dir);
        defer c.gpa.free(key);
        if (key.len == 0) return null;
        c.lock();
        if (c.roots.get(key)) |found| {
            defer c.unlock();
            return if (found) |f| try out.dupe(u8, f) else null;
        }
        c.unlock();
        const found = try discovery.findRepoRoot(c.gpa, c.io, dir);
        errdefer if (found) |f| c.gpa.free(f);
        c.lock();
        defer c.unlock();
        if (c.roots.count() >= c.max_roots) c.clearRoots();
        const owned_key = try c.gpa.dupe(u8, key);
        errdefer c.gpa.free(owned_key);
        const gop = try c.roots.getOrPut(c.gpa, owned_key);
        if (gop.found_existing) {
            c.gpa.free(owned_key);
            if (gop.value_ptr.*) |old| c.gpa.free(old);
        }
        gop.value_ptr.* = found;
        return if (found) |f| try out.dupe(u8, f) else null;
    }

    fn clearRoots(c: *Cache) void {
        var it = c.roots.iterator();
        while (it.next()) |e| {
            c.gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |v| c.gpa.free(v);
        }
        c.roots.clearRetainingCapacity();
    }

    /// A reference to the status of `repo_root` (caller `unref`s it): cached,
    /// or scanned now with `git status`; concurrent callers share one scan.
    pub fn getOrScan(c: *Cache, repo_root: []const u8, timeout_secs: u32, force: bool) !*RepoStatus {
        const gpa = c.gpa;
        const key = try discovery.normalizePathKey(gpa, repo_root);
        defer gpa.free(key);
        if (key.len == 0) return error.EmptyPath;

        while (true) {
            c.lock();
            if (!force) {
                if (c.cooldowns.get(key)) |until| {
                    if (c.nowMs() < until) {
                        c.unlock();
                        return error.Cooldown;
                    }
                    c.removeCooldown(key);
                }
                if (c.repos.getPtr(key)) |entry| {
                    const age = c.nowMs() - entry.data.computed_ms;
                    if (age < c.fingerprint_recheck_ms) {
                        entry.last_used_ms = c.nowMs();
                        defer c.unlock();
                        return entry.data.ref();
                    }
                    if (age < c.max_ttl_ms) {
                        const cached_fp = entry.data.fingerprint;
                        const data = entry.data.ref();
                        c.unlock();
                        const fp = discovery.metaFingerprint(gpa, c.io, repo_root);
                        if (fp != 0 and fp == cached_fp) {
                            c.lock();
                            if (c.repos.getPtr(key)) |e2| e2.last_used_ms = c.nowMs();
                            c.unlock();
                            return data;
                        }
                        data.unref();
                        c.lock();
                    }
                }
            }
            if (c.in_flight.contains(key)) {
                while (c.in_flight.contains(key)) c.cond.waitUncancelable(c.io, &c.mutex);
                if (!force) if (c.repos.getPtr(key)) |entry| {
                    if (c.nowMs() - entry.data.computed_ms < c.max_ttl_ms) {
                        entry.last_used_ms = c.nowMs();
                        defer c.unlock();
                        return entry.data.ref();
                    }
                };
                c.unlock();
                continue;
            }
            const owned = gpa.dupe(u8, key) catch |e| {
                c.unlock();
                return e;
            };
            c.in_flight.put(gpa, owned, {}) catch |e| {
                gpa.free(owned);
                c.unlock();
                return e;
            };
            c.unlock();
            break;
        }

        const result = c.scan(repo_root, timeout_secs);
        c.lock();
        defer c.unlock();
        c.removeInFlight(key);
        defer c.cond.broadcast(c.io);
        const data = result catch |err| {
            c.recordFailure(key);
            return err;
        };
        c.removeCooldown(key);
        c.store(key, data) catch |e| {
            data.unref();
            return e;
        };
        return data.ref();
    }

    fn removeInFlight(c: *Cache, key: []const u8) void {
        if (c.in_flight.fetchRemove(key)) |kv| c.gpa.free(kv.key);
    }

    fn removeCooldown(c: *Cache, key: []const u8) void {
        if (c.cooldowns.fetchRemove(key)) |kv| c.gpa.free(kv.key);
    }

    fn recordFailure(c: *Cache, key: []const u8) void {
        const now = c.nowMs();
        if (c.cooldowns.count() >= c.max_repos * 2) {
            var dead: std.ArrayList([]const u8) = .empty;
            defer dead.deinit(c.gpa);
            var it = c.cooldowns.iterator();
            while (it.next()) |e| if (e.value_ptr.* <= now) dead.append(c.gpa, e.key_ptr.*) catch break;
            for (dead.items) |k| if (c.cooldowns.fetchRemove(k)) |kv| c.gpa.free(kv.key);
        }
        const gop = c.cooldowns.getOrPut(c.gpa, key) catch return;
        if (!gop.found_existing) gop.key_ptr.* = c.gpa.dupe(u8, key) catch {
            _ = c.cooldowns.remove(key);
            return;
        };
        gop.value_ptr.* = now + c.error_cooldown_ms;
    }

    /// Inserts `data` (the cache takes this reference), evicting the least recently used.
    fn store(c: *Cache, key: []const u8, data: *RepoStatus) !void {
        if (c.repos.count() >= c.max_repos and !c.repos.contains(key)) {
            var oldest: ?[]const u8 = null;
            var oldest_ms: i64 = std.math.maxInt(i64);
            var it = c.repos.iterator();
            while (it.next()) |e| if (e.value_ptr.last_used_ms < oldest_ms) {
                oldest = e.key_ptr.*;
                oldest_ms = e.value_ptr.last_used_ms;
            };
            if (oldest) |k| c.dropRepo(k);
        }
        const gop = try c.repos.getOrPut(c.gpa, key);
        if (gop.found_existing) {
            gop.value_ptr.data.unref();
        } else {
            gop.key_ptr.* = c.gpa.dupe(u8, key) catch |e| {
                _ = c.repos.remove(key);
                return e;
            };
        }
        gop.value_ptr.* = .{ .data = data, .last_used_ms = c.nowMs() };
    }

    /// Inserts a parsed status for `repo_root` (the cache takes the caller's reference).
    pub fn insert(c: *Cache, repo_root: []const u8, data: *RepoStatus) !void {
        const key = try discovery.normalizePathKey(c.gpa, repo_root);
        defer c.gpa.free(key);
        c.lock();
        defer c.unlock();
        try c.store(key, data);
    }

    /// Records that `dir` lies in repo `root` (null: in no repository).
    pub fn seedRoot(c: *Cache, dir: []const u8, root: ?[]const u8) !void {
        const key = try discovery.normalizePathKey(c.gpa, dir);
        errdefer c.gpa.free(key);
        const val = if (root) |r| try c.gpa.dupe(u8, r) else null;
        errdefer if (val) |v| c.gpa.free(v);
        c.lock();
        defer c.unlock();
        const gop = try c.roots.getOrPut(c.gpa, key);
        if (gop.found_existing) {
            c.gpa.free(key);
            if (gop.value_ptr.*) |old| c.gpa.free(old);
        }
        gop.value_ptr.* = val;
    }

    fn dropRepo(c: *Cache, key: []const u8) void {
        if (c.repos.fetchRemove(key)) |kv| {
            kv.value.data.unref();
            c.gpa.free(kv.key);
        }
    }

    /// Runs `git status` for `repo_root` (no lock held).
    fn scan(c: *Cache, repo_root: []const u8, timeout_secs: u32) !*RepoStatus {
        const timeout_ms: u32 = timeout_secs *| 1000;
        const fp_before = discovery.metaFingerprint(c.gpa, c.io, repo_root);
        const out = try c.cli.runGit(repo_root, &.{ "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=normal", "--ignored=matching" }, timeout_ms);
        const raw = switch (out) {
            .ok => |b| b,
            .failed => |m| {
                c.gpa.free(m);
                return error.CommandFailed;
            },
        };
        defer c.gpa.free(raw);
        const fp_after = discovery.metaFingerprint(c.gpa, c.io, repo_root);
        return porcelain.parse(c.gpa, discovery.native, repo_root, raw, if (fp_after != 0) fp_after else fp_before, c.nowMs());
    }

    /// True when `rel` (or an ancestor) is known ignored in the cached snapshot of `repo_key`.
    pub fn isKnownIgnored(c: *Cache, repo_key: []const u8, rel: []const u8) bool {
        if (repo_key.len == 0 or rel.len == 0) return false;
        c.lock();
        defer c.unlock();
        const e = c.repos.get(repo_key) orelse return false;
        return e.data.isIgnored(rel);
    }

    /// Drops only the status snapshot and cooldown of `repo_root` (discovery stays).
    pub fn invalidateRepoOnly(c: *Cache, repo_root: []const u8) void {
        const key = discovery.normalizePathKey(c.gpa, repo_root) catch return;
        defer c.gpa.free(key);
        if (key.len == 0) return;
        c.lock();
        defer c.unlock();
        c.dropRepo(key);
        c.removeCooldown(key);
    }

    /// Drops cached statuses, discovery entries and cooldowns overlapping `path`.
    pub fn invalidatePath(c: *Cache, path: []const u8) void {
        const target = discovery.normalizePathKey(c.gpa, path) catch return;
        defer c.gpa.free(target);
        if (target.len == 0) return;
        c.lock();
        defer c.unlock();
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(c.gpa);
        var it = c.repos.keyIterator();
        while (it.next()) |k| if (overlaps(k.*, target)) doomed.append(c.gpa, k.*) catch {};
        for (doomed.items) |k| c.dropRepo(k);
        doomed.clearRetainingCapacity();
        var rit = c.roots.keyIterator();
        while (rit.next()) |k| if (overlaps(k.*, target)) doomed.append(c.gpa, k.*) catch {};
        for (doomed.items) |k| if (c.roots.fetchRemove(k)) |kv| {
            c.gpa.free(kv.key);
            if (kv.value) |v| c.gpa.free(v);
        };
        doomed.clearRetainingCapacity();
        var cit = c.cooldowns.keyIterator();
        while (cit.next()) |k| if (overlaps(k.*, target)) doomed.append(c.gpa, k.*) catch {};
        for (doomed.items) |k| c.removeCooldown(k);
    }

    pub fn clearAll(c: *Cache) void {
        c.lock();
        defer c.unlock();
        var it = c.repos.iterator();
        while (it.next()) |e| {
            e.value_ptr.data.unref();
            c.gpa.free(e.key_ptr.*);
        }
        c.repos.clearRetainingCapacity();
        c.clearRoots();
        var cit = c.cooldowns.keyIterator();
        while (cit.next()) |k| c.gpa.free(k.*);
        c.cooldowns.clearRetainingCapacity();
    }

    pub fn repoCount(c: *Cache) usize {
        c.lock();
        defer c.unlock();
        return c.repos.count();
    }

    pub fn rootCount(c: *Cache) usize {
        c.lock();
        defer c.unlock();
        return c.roots.count();
    }
};

/// A path separator: `\` or `/` on Windows, `/` elsewhere.
fn isSep(c: u8) bool {
    return c == '/' or (discovery.native == .windows and c == '\\');
}

/// True when `a` and `b` are the same path or one contains the other.
pub fn overlaps(a: []const u8, b: []const u8) bool {
    return a.len == b.len and std.mem.eql(u8, a, b) or isUnder(a, b) or isUnder(b, a);
}

/// `child` is strictly below `base`.
fn isUnder(child: []const u8, base: []const u8) bool {
    if (child.len <= base.len or !std.mem.startsWith(u8, child, base)) return false;
    return (base.len > 0 and isSep(base[base.len - 1])) or isSep(child[base.len]);
}
