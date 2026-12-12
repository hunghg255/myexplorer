//! Debounced repository watching (VeloFiles' watcher.rs). Up to 16
//! repositories are watched (their work tree, plus an external gitdir);
//! changes outside noise (`.git/objects`, locks, ignored paths) open a
//! debounce window per repository; `takeDirtyRepos` returns the roots whose
//! window has settled (320 ms quiet or 1400 ms at most) and drops their
//! cached status.
const std = @import("std");
const cache_mod = @import("cache.zig");
const discovery = @import("discovery.zig");
const watch_win = @import("watch_win.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const max_watched_repos = 16;
pub const debounce_quiet_ms: i64 = 320;
pub const debounce_max_wait_ms: i64 = 1400;

const Window = struct { root: []u8, first_ms: i64, last_ms: i64 };

/// One watched repository: the work tree and maybe a linked git dir.
const RepoWatch = struct {
    watcher: *Watcher,
    key: []u8,
    root: []u8,
    work: ?*watch_win.Subtree = null,
    git: ?*watch_win.Subtree = null,
    external: bool = false,

    fn ignoreWork(ctx: *anyopaque, rel: []const u8) bool {
        const r: *RepoWatch = @ptrCast(@alignCast(ctx));
        return r.watcher.shouldIgnoreEvent(r.key, rel, false);
    }

    fn ignoreGit(ctx: *anyopaque, rel: []const u8) bool {
        const r: *RepoWatch = @ptrCast(@alignCast(ctx));
        return r.watcher.shouldIgnoreEvent(r.key, rel, true);
    }

    fn dirty(ctx: *anyopaque) void {
        const r: *RepoWatch = @ptrCast(@alignCast(ctx));
        r.watcher.markDirty(r.key, r.root);
    }

    fn stop(r: *RepoWatch, wait: bool) void {
        if (r.work) |w| w.stop(wait);
        if (r.git) |g| g.stop(wait);
        r.work = null;
        r.git = null;
    }

    fn destroy(r: *RepoWatch, gpa: Allocator) void {
        gpa.free(r.key);
        gpa.free(r.root);
        gpa.destroy(r);
    }
};

pub const Watcher = struct {
    gpa: Allocator,
    io: Io,
    cache: *cache_mod.Cache,
    mutex: Io.Mutex = .init,
    repos: std.StringArrayHashMapUnmanaged(*RepoWatch) = .empty,
    dirty: std.StringArrayHashMapUnmanaged(Window) = .empty,
    quiet_ms: i64 = debounce_quiet_ms,
    max_wait_ms: i64 = debounce_max_wait_ms,

    pub fn init(gpa: Allocator, io: Io, cache: *cache_mod.Cache) Watcher {
        return .{ .gpa = gpa, .io = io, .cache = cache };
    }

    pub fn deinit(w: *Watcher) void {
        w.stopAll();
        w.repos.deinit(w.gpa);
        w.dirty.deinit(w.gpa);
    }

    fn now(w: *const Watcher) i64 {
        return Io.Timestamp.now(w.io, .awake).toMilliseconds();
    }

    /// True when a change at `raw_rel` should not make the repo dirty.
    pub fn shouldIgnoreEvent(w: *Watcher, repo_key: []const u8, raw_rel: []const u8, external_gitdir: bool) bool {
        const rel = discovery.normalizeRelKey(w.gpa, raw_rel) catch return false;
        defer w.gpa.free(rel);
        if (rel.len == 0) return true;
        if (external_gitdir) return isNoisyGitMeta(rel);
        if (std.mem.eql(u8, rel, ".git")) return true;
        if (std.mem.startsWith(u8, rel, ".git/")) return isNoisyGitMeta(rel[5..]);
        // Under a path the snapshot already knows is .gitignore'd (target/, node_modules/...).
        const unified = w.gpa.dupe(u8, rel) catch return false;
        defer w.gpa.free(unified);
        for (unified) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        return w.cache.isKnownIgnored(repo_key, unified);
    }

    /// Opens (or extends) the debounce window of a repository.
    pub fn markDirty(w: *Watcher, repo_key: []const u8, repo_root: []const u8) void {
        const t = w.now();
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        if (w.dirty.getPtr(repo_key)) |win| {
            win.last_ms = t;
            return;
        }
        const key = w.gpa.dupe(u8, repo_key) catch return;
        const root = w.gpa.dupe(u8, repo_root) catch {
            w.gpa.free(key);
            return;
        };
        w.dirty.put(w.gpa, key, .{ .root = root, .first_ms = t, .last_ms = t }) catch {
            w.gpa.free(key);
            w.gpa.free(root);
        };
    }

    /// Reports a change at `rel` under `repo_root` as the OS watcher would
    /// (noise is dropped). Used by tests and by callers that learn of changes otherwise.
    pub fn notifyChange(w: *Watcher, repo_root: []const u8, rel: []const u8) void {
        const key = discovery.normalizePathKey(w.gpa, repo_root) catch return;
        defer w.gpa.free(key);
        if (w.shouldIgnoreEvent(key, rel, false)) return;
        w.markDirty(key, repo_root);
    }

    /// Watches exactly `roots` (at most 16, deduplicated): stale watchers
    /// stop, new ones start.
    pub fn setWatchedRepos(w: *Watcher, roots: []const []const u8) !void {
        const gpa = w.gpa;
        var desired: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        defer {
            for (desired.keys()) |k| gpa.free(k);
            desired.deinit(gpa);
        }
        for (roots) |p| {
            if (desired.count() >= max_watched_repos) break;
            const key = try discovery.normalizePathKey(gpa, p);
            if (key.len == 0 or desired.contains(key)) {
                gpa.free(key);
                continue;
            }
            try desired.put(gpa, key, p);
        }
        var stale: std.ArrayList(*RepoWatch) = .empty;
        defer stale.deinit(gpa);
        w.mutex.lockUncancelable(w.io);
        var i: usize = 0;
        while (i < w.repos.count()) {
            if (desired.contains(w.repos.keys()[i])) {
                i += 1;
                continue;
            }
            stale.append(gpa, w.repos.values()[i]) catch {
                i += 1;
                continue;
            };
            w.repos.swapRemoveAt(i);
        }
        w.mutex.unlock(w.io);
        for (stale.items) |r| {
            r.stop(true);
            r.destroy(gpa);
        }
        for (desired.keys(), desired.values()) |key, raw| {
            w.mutex.lockUncancelable(w.io);
            const have = w.repos.contains(key);
            w.mutex.unlock(w.io);
            if (have) continue;
            const r = try w.startRepo(key, raw);
            w.mutex.lockUncancelable(w.io);
            w.repos.put(gpa, r.key, r) catch {
                w.mutex.unlock(w.io);
                r.stop(true);
                r.destroy(gpa);
                return error.OutOfMemory;
            };
            w.mutex.unlock(w.io);
        }
    }

    fn startRepo(w: *Watcher, key: []const u8, root: []const u8) !*RepoWatch {
        const gpa = w.gpa;
        const r = try gpa.create(RepoWatch);
        errdefer gpa.destroy(r);
        const k = try gpa.dupe(u8, key);
        errdefer gpa.free(k);
        const rt = try gpa.dupe(u8, root);
        errdefer gpa.free(rt);
        r.* = .{ .watcher = w, .key = k, .root = rt };
        r.work = watch_win.Subtree.start(gpa, w.io, root, .{ .ctx = r, .ignore = RepoWatch.ignoreWork, .dirty = RepoWatch.dirty });
        // A linked worktree / submodule keeps its git dir elsewhere.
        if (try discovery.resolveGitDir(gpa, w.io, root)) |gd| {
            defer gpa.free(gd);
            const inside = try std.fs.path.join(gpa, &.{ root, ".git" });
            defer gpa.free(inside);
            const gk = try discovery.normalizePathKey(gpa, gd);
            defer gpa.free(gk);
            const ik = try discovery.normalizePathKey(gpa, inside);
            defer gpa.free(ik);
            if (!std.mem.eql(u8, gk, ik)) {
                r.external = true;
                r.git = watch_win.Subtree.start(gpa, w.io, gd, .{ .ctx = r, .ignore = RepoWatch.ignoreGit, .dirty = RepoWatch.dirty });
            }
        }
        return r;
    }

    pub fn watchedCount(w: *Watcher) usize {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        return w.repos.count();
    }

    pub fn isWatching(w: *Watcher, root: []const u8) bool {
        const key = discovery.normalizePathKey(w.gpa, root) catch return false;
        defer w.gpa.free(key);
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        return w.repos.contains(key);
    }

    /// Stops every watcher (their handles are closed on return) and forgets pending changes.
    pub fn stopAll(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        const all = w.gpa.dupe(*RepoWatch, w.repos.values()) catch {
            w.mutex.unlock(w.io);
            return;
        };
        defer w.gpa.free(all);
        w.repos.clearRetainingCapacity();
        w.mutex.unlock(w.io);
        for (all) |r| {
            r.stop(true);
            r.destroy(w.gpa);
        }
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        w.clearDirty();
    }

    fn clearDirty(w: *Watcher) void {
        for (w.dirty.keys(), w.dirty.values()) |k, v| {
            w.gpa.free(k);
            w.gpa.free(v.root);
        }
        w.dirty.clearRetainingCapacity();
    }

    /// Synchronously stops the watchers on repositories equal to, under, or
    /// containing any of `paths`, so deleting them succeeds.
    pub fn unwatchUnder(w: *Watcher, paths: []const []const u8) void {
        if (paths.len == 0) return;
        var stopping: std.ArrayList(*RepoWatch) = .empty;
        defer stopping.deinit(w.gpa);
        w.mutex.lockUncancelable(w.io);
        for (paths) |p| {
            const target = discovery.normalizePathKey(w.gpa, p) catch continue;
            defer w.gpa.free(target);
            if (target.len == 0) continue;
            var i: usize = 0;
            while (i < w.repos.count()) {
                if (!cache_mod.overlaps(w.repos.keys()[i], target)) {
                    i += 1;
                    continue;
                }
                stopping.append(w.gpa, w.repos.values()[i]) catch {
                    i += 1;
                    continue;
                };
                w.repos.swapRemoveAt(i);
            }
        }
        w.mutex.unlock(w.io);
        for (stopping.items) |r| {
            r.stop(true);
            r.destroy(w.gpa);
        }
    }

    /// Roots whose debounce window settled (allocated in `out`); their
    /// cached statuses are dropped.
    pub fn takeDirtyRepos(w: *Watcher, out: Allocator) ![]const []const u8 {
        const t = w.now();
        var ready: std.ArrayList([]const u8) = .empty;
        w.mutex.lockUncancelable(w.io);
        {
            defer w.mutex.unlock(w.io);
            var i: usize = 0;
            while (i < w.dirty.count()) {
                const win = w.dirty.values()[i];
                if (t - win.last_ms >= w.quiet_ms or t - win.first_ms >= w.max_wait_ms) {
                    try ready.append(out, try out.dupe(u8, win.root));
                    w.gpa.free(w.dirty.keys()[i]);
                    w.gpa.free(win.root);
                    w.dirty.swapRemoveAt(i);
                } else i += 1;
            }
        }
        for (ready.items) |root| w.cache.invalidateRepoOnly(root);
        return ready.items;
    }
};

fn isNoisyGitMeta(sub: []const u8) bool {
    if (sub.len == 0) return true;
    for ([_][]const u8{ "objects", "logs", "hooks", "info" }) |d| {
        if (std.mem.eql(u8, sub, d)) return true;
        if (sub.len > d.len and std.mem.startsWith(u8, sub, d) and sub[d.len] == '/') return true;
    }
    return std.mem.endsWith(u8, sub, ".lock") or std.mem.eql(u8, sub, "gc.pid") or std.ascii.eqlIgnoreCase(sub, "commit_editmsg");
}
