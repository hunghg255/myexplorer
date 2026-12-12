//! core/git: Git status for the file list (VeloFiles' ext/git). It drives
//! the `git` executable: environment probe, directory status queries as
//! jobs (`startDirQuery` / `pollJob`), cached per-repository statuses, and
//! debounced repository watching (`takeDirtyRepos`). Others import only
//! this file.
//!
//! A `Git` lives on the heap (`create`) and must outlive its jobs;
//! `destroy` cancels them, stops the watchers and waits for the workers.
//! Strings in results are allocated in the caller's `arena`.
const std = @import("std");
const cli_mod = @import("cli.zig");
const cache_mod = @import("cache.zig");
const query = @import("query.zig");
const watch = @import("watch.zig");

pub const types = @import("types.zig");
pub const StatusKind = types.StatusKind;
pub const Environment = types.Environment;
pub const EntryStatus = types.EntryStatus;
pub const RepoSummary = types.RepoSummary;
pub const PollSnapshot = types.PollSnapshot;
pub const QueryOptions = types.QueryOptions;
pub const Child = types.Child;
pub const Error = types.Error;
pub const JobId = query.JobId;
pub const porcelain = @import("porcelain.zig");
pub const discovery = @import("discovery.zig");
pub const Outcome = cli_mod.Outcome;

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Git = struct {
    gpa: Allocator,
    io: Io,
    cli: cli_mod.Cli,
    cache: cache_mod.Cache,
    queries: query.Queries,
    watcher: watch.Watcher,

    pub fn create(gpa: Allocator, io: Io) !*Git {
        const g = try gpa.create(Git);
        errdefer gpa.destroy(g);
        g.gpa = gpa;
        g.io = io;
        g.cli = try cli_mod.Cli.init(gpa, io);
        errdefer g.cli.deinit();
        g.cache = .init(gpa, io, &g.cli);
        g.queries = .init(gpa, io, &g.cli, &g.cache);
        g.watcher = .init(gpa, io, &g.cache);
        return g;
    }

    pub fn destroy(g: *Git) void {
        g.watcher.deinit();
        g.queries.deinit();
        g.cache.deinit();
        g.cli.deinit();
        g.gpa.destroy(g);
    }

    /// Whether a working `git` was found (cached probe).
    pub fn isAvailable(g: *Git) bool {
        return g.cli.isAvailable();
    }

    /// The git environment; `force` probes again.
    pub fn probeEnvironment(g: *Git, arena: Allocator, force: bool) !Environment {
        return g.cli.probeEnvironment(arena, force);
    }

    /// Uses the executable at `path` ("" = find it on PATH): clears the
    /// status cache and probes again.
    pub fn setExecutablePath(g: *Git, arena: Allocator, path: []const u8) !Environment {
        g.cache.clearAll();
        return g.cli.setExecutablePath(arena, path);
    }

    /// Starts resolving the status of `children` of the browsed folder
    /// `dir_path` (or, outside a repository, of its child repositories).
    pub fn startDirQuery(g: *Git, dir_path: []const u8, children: []const Child, opts: QueryOptions) !JobId {
        return g.queries.start(dir_path, children, opts);
    }

    /// Statuses resolved since the previous poll; null once released.
    pub fn pollJob(g: *Git, arena: Allocator, id: JobId) !?PollSnapshot {
        return g.queries.poll(arena, id);
    }

    pub fn releaseJob(g: *Git, id: JobId) void {
        g.queries.release(id);
    }

    pub fn cancelAllJobs(g: *Git) void {
        g.queries.cancelAll();
    }

    /// Drops cached statuses and discovery entries overlapping `path`.
    pub fn invalidatePath(g: *Git, path: []const u8) void {
        g.cache.invalidatePath(path);
    }

    pub fn clearCache(g: *Git) void {
        g.cache.clearAll();
    }

    /// Watches these repository roots (at most 16).
    pub fn setWatchedRepos(g: *Git, roots: []const []const u8) !void {
        return g.watcher.setWatchedRepos(roots);
    }

    pub fn stopAllWatchers(g: *Git) void {
        g.watcher.stopAll();
    }

    /// Stops the watchers on or around `paths` (before deleting them).
    pub fn unwatchUnder(g: *Git, paths: []const []const u8) void {
        g.watcher.unwatchUnder(paths);
    }

    /// Repository roots whose changes settled since the last call.
    pub fn takeDirtyRepos(g: *Git, arena: Allocator) ![]const []const u8 {
        return g.watcher.takeDirtyRepos(arena);
    }

    pub fn watchedRepoCount(g: *Git) usize {
        return g.watcher.watchedCount();
    }
};

test {
    _ = types;
    _ = @import("tests.zig");
    _ = @import("tests_run.zig");
}
