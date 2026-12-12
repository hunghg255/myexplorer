//! Directory status queries as jobs (VeloFiles' jobs.rs). `start` returns
//! an id; the job resolves the repository of the browsed folder (or scans
//! its child repositories with a few workers) and `poll` drains what
//! resolved since the last poll.
const std = @import("std");
const jobs = @import("../jobs.zig");
const registry = @import("../fs/registry.zig");
const cache_mod = @import("cache.zig");
const cli_mod = @import("cli.zig");
const discovery = @import("discovery.zig");
const types = @import("types.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const JobId = registry.JobId;

const OwnedEntry = struct {
    path: []u8,
    status: types.StatusKind,
    is_repo_root: bool,
    branch: ?[]u8,
    ahead: u32,
    behind: u32,

    fn free(e: OwnedEntry, gpa: Allocator) void {
        gpa.free(e.path);
        if (e.branch) |b| gpa.free(b);
    }
};

const OwnedSummary = struct {
    repo_root: []u8,
    branch: []u8,
    s: types.RepoSummary,
};

/// A helper worker that scans child repositories.
const Helper = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    q: *Query,

    fn run(j: *jobs.Job) void {
        const h: *Helper = @fieldParentPtr("job", j);
        h.q.drainChildRepos();
    }

    fn done(j: *jobs.Job) void {
        const h: *Helper = @fieldParentPtr("job", j);
        const q = h.q;
        _ = q.helpers_left.fetchSub(1, .release);
        q.unref();
    }
};

pub const Query = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    io: Io,
    cli: *cli_mod.Cli,
    cache: *cache_mod.Cache,
    live: *std.atomic.Value(u32),
    refs: std.atomic.Value(u32) = .init(2),
    dir_path: []u8,
    children: []types.Child,
    opts: types.QueryOptions,
    finished: std.atomic.Value(bool) = .init(false),

    lock: Io.Mutex = .init,
    summary: ?OwnedSummary = null,
    pending: std.ArrayList(OwnedEntry) = .empty,

    child_repos: [][]const u8 = &.{},
    next_repo: std.atomic.Value(usize) = .init(0),
    helpers: []Helper = &.{},
    helpers_left: std.atomic.Value(u32) = .init(0),

    pub fn unref(q: *Query) void {
        if (q.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = q.gpa;
        for (q.pending.items) |e| e.free(gpa);
        q.pending.deinit(gpa);
        if (q.summary) |s| {
            gpa.free(s.repo_root);
            gpa.free(s.branch);
        }
        gpa.free(q.helpers);
        gpa.free(q.child_repos);
        gpa.free(q.dir_path);
        for (q.children) |c| gpa.free(c.path);
        gpa.free(q.children);
        gpa.destroy(q);
    }

    fn done(j: *jobs.Job) void {
        const q: *Query = @fieldParentPtr("job", j);
        const live = q.live;
        q.unref();
        _ = live.fetchSub(1, .release);
    }

    fn cancelled(q: *const Query) bool {
        return q.job.cancelled();
    }

    fn run(j: *jobs.Job) void {
        const q: *Query = @fieldParentPtr("job", j);
        defer q.finished.store(true, .release);
        if (q.cancelled() or !q.cli.isAvailable()) return;
        q.exec() catch {};
    }

    fn exec(q: *Query) !void {
        const gpa = q.gpa;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const timeout = std.math.clamp(q.opts.timeout_secs, 1, 60);

        // Inside a repository: resolve every child against one status.
        if (try q.cache.cachedFindRepoRoot(arena, q.dir_path)) |root| {
            const data = q.cache.getOrScan(root, timeout, q.opts.force) catch return;
            defer data.unref();
            if (q.cancelled()) return;
            var fresh: std.ArrayList(OwnedEntry) = .empty;
            errdefer {
                for (fresh.items) |e| e.free(gpa);
                fresh.deinit(gpa);
            }
            for (q.children) |c| {
                const e = try data.resolveEntry(arena, c.path, c.is_dir, q.opts.include_ignored);
                if (e.status == .none) continue;
                try fresh.append(gpa, try q.own(e));
            }
            q.lock.lockUncancelable(q.io);
            defer q.lock.unlock(q.io);
            if (q.summary) |old| {
                gpa.free(old.repo_root);
                gpa.free(old.branch);
                q.summary = null;
            }
            const rr = try gpa.dupe(u8, data.summary.repo_root);
            errdefer gpa.free(rr);
            const br = try gpa.dupe(u8, data.summary.branch);
            errdefer gpa.free(br);
            var s = data.summary;
            s.repo_root = rr;
            s.branch = br;
            q.summary = .{ .repo_root = rr, .branch = br, .s = s };
            try q.pending.appendSlice(gpa, fresh.items);
            fresh.deinit(gpa);
            return;
        }

        if (!q.opts.scan_child_repos) return;
        var repos: std.ArrayList([]const u8) = .empty;
        defer repos.deinit(gpa);
        const max_repos = std.math.clamp(q.opts.max_child_repos, 1, 256);
        for (q.children) |c| {
            if (!c.is_dir) continue;
            if (q.cancelled()) return;
            if (discovery.hasGitMarker(gpa, q.io, c.path)) {
                try repos.append(gpa, c.path);
                if (repos.items.len >= max_repos) break;
            }
        }
        if (repos.items.len == 0) return;
        q.child_repos = try gpa.dupe([]const u8, repos.items);

        const workers = @min(std.math.clamp(q.opts.max_concurrency, 1, 4), repos.items.len);
        if (workers > 1) {
            q.helpers = try gpa.alloc(Helper, workers - 1);
            for (q.helpers) |*h| h.* = .{ .q = q };
            q.helpers_left.store(@intCast(workers - 1), .release);
            _ = q.refs.fetchAdd(@intCast(workers - 1), .monotonic);
            for (q.helpers) |*h| jobs.submit(&h.job);
        }
        q.drainChildRepos();
        while (q.helpers_left.load(.acquire) != 0) q.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }

    /// Takes repositories off the shared list until it is empty.
    fn drainChildRepos(q: *Query) void {
        const timeout = std.math.clamp(q.opts.timeout_secs, 1, 60);
        while (!q.cancelled()) {
            const i = q.next_repo.fetchAdd(1, .monotonic);
            if (i >= q.child_repos.len) return;
            const path = q.child_repos[i];
            const data = q.cache.getOrScan(path, timeout, q.opts.force) catch continue;
            defer data.unref();
            if (q.cancelled()) return;
            const owned = q.own(.{
                .path = path,
                .status = data.rootStatus(),
                .is_repo_root = true,
                .branch = if (data.summary.branch.len == 0) null else data.summary.branch,
                .ahead = data.summary.ahead,
                .behind = data.summary.behind,
            }) catch continue;
            q.lock.lockUncancelable(q.io);
            q.pending.append(q.gpa, owned) catch owned.free(q.gpa);
            q.lock.unlock(q.io);
        }
    }

    fn own(q: *Query, e: types.EntryStatus) !OwnedEntry {
        const path = try q.gpa.dupe(u8, e.path);
        errdefer q.gpa.free(path);
        const branch = if (e.branch) |b| try q.gpa.dupe(u8, b) else null;
        return .{ .path = path, .status = e.status, .is_repo_root = e.is_repo_root, .branch = branch, .ahead = e.ahead, .behind = e.behind };
    }
};

pub const Queries = struct {
    reg: registry.Registry(Query),
    cli: *cli_mod.Cli,
    cache: *cache_mod.Cache,
    /// Queries whose workers have not returned (a job may outlive `release`).
    live: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: Allocator, io: Io, cli: *cli_mod.Cli, cache: *cache_mod.Cache) Queries {
        return .{ .reg = .init(gpa, io), .cli = cli, .cache = cache };
    }

    pub fn deinit(qs: *Queries) void {
        qs.cancelAll();
        while (qs.live.load(.acquire) != 0) qs.reg.io.sleep(.fromMilliseconds(1), .awake) catch {};
        qs.reg.deinit();
    }

    pub fn start(qs: *Queries, dir_path: []const u8, children: []const types.Child, opts: types.QueryOptions) !JobId {
        const gpa = qs.reg.gpa;
        const q = try gpa.create(Query);
        errdefer gpa.destroy(q);
        const dir = try gpa.dupe(u8, std.mem.trim(u8, dir_path, " \t\r\n"));
        errdefer gpa.free(dir);
        const kids = try gpa.alloc(types.Child, children.len);
        var made: usize = 0;
        errdefer {
            for (kids[0..made]) |c| gpa.free(c.path);
            gpa.free(kids);
        }
        for (children, kids) |c, *k| {
            k.* = .{ .path = try gpa.dupe(u8, c.path), .is_dir = c.is_dir };
            made += 1;
        }
        q.* = .{ .gpa = gpa, .io = qs.reg.io, .cli = qs.cli, .cache = qs.cache, .live = &qs.live, .dir_path = dir, .children = kids, .opts = opts };
        const skip = dir.len == 0 or (opts.local_drives_only and !discovery.isLocalFixedDrive(dir));
        if (skip) {
            q.finished.store(true, .release);
            q.refs.store(1, .monotonic);
            return qs.reg.add(q);
        }
        const id = try qs.reg.add(q);
        _ = qs.live.fetchAdd(1, .release);
        jobs.submit(&q.job);
        return id;
    }

    /// Drains what resolved since the last poll into `arena`; null once released.
    pub fn poll(qs: *Queries, arena: Allocator, id: JobId) !?types.PollSnapshot {
        const q = qs.reg.acquire(id) orelse return null;
        defer q.unref();
        const finished = q.finished.load(.acquire);
        q.lock.lockUncancelable(q.io);
        defer q.lock.unlock(q.io);
        const updates = try arena.alloc(types.EntryStatus, q.pending.items.len);
        for (q.pending.items, updates) |e, *u| u.* = .{
            .path = try arena.dupe(u8, e.path),
            .status = e.status,
            .is_repo_root = e.is_repo_root,
            .branch = if (e.branch) |b| try arena.dupe(u8, b) else null,
            .ahead = e.ahead,
            .behind = e.behind,
        };
        for (q.pending.items) |e| e.free(q.gpa);
        q.pending.clearRetainingCapacity();
        var summary: ?types.RepoSummary = null;
        if (q.summary) |s| {
            var copy = s.s;
            copy.repo_root = try arena.dupe(u8, s.repo_root);
            copy.branch = try arena.dupe(u8, s.branch);
            summary = copy;
        }
        return .{ .job_id = id, .done = finished, .repo_summary = summary, .updates = updates };
    }

    pub fn release(qs: *Queries, id: JobId) void {
        const q = qs.reg.remove(id) orelse return;
        q.job.cancel();
        q.unref();
    }

    pub fn cancelAll(qs: *Queries) void {
        const all = qs.reg.drain() catch return;
        defer qs.reg.gpa.free(all);
        for (all) |q| {
            q.job.cancel();
            q.unref();
        }
    }

    pub fn count(qs: *Queries) usize {
        return qs.reg.count();
    }
};
