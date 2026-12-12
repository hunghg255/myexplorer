//! Blocking engine calls as `core/jobs` jobs (Rust `searchAsync`,
//! `statusAsync`): the work runs on a worker, `on_done` on the main thread
//! with the result, which it then owns. The job frees itself afterwards.
//!
//!     try search.SearchJob.start(gpa, engine, .{ .query = q, .scope = "all",
//!         .current_dir = dir, .limit = 48 }, ctx, onResults);
//!     fn onResults(ctx: ?*anyopaque, r: ?search.SearchResponse) void { ... }
const std = @import("std");
const jobs = @import("../jobs.zig");
const types = @import("types.zig");
const Engine = @import("engine.zig").Engine;
const Allocator = std.mem.Allocator;

pub const SearchRequest = struct {
    query: []const u8,
    scope: []const u8 = "all",
    /// Folder of scope "folder" (the dir hint); "" for none.
    current_dir: []const u8 = "",
    limit: u32 = 48,
};

pub const SearchJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    engine: *Engine,
    strings: []u8,
    req: SearchRequest,
    ctx: ?*anyopaque,
    on_done: *const fn (ctx: ?*anyopaque, result: ?types.SearchResponse) void,
    result: ?types.SearchResponse = null,

    /// Copies `req` and submits the job. A failed search gives `on_done`
    /// null; callers drop stale results by their own sequence number.
    pub fn start(gpa: Allocator, engine: *Engine, req: SearchRequest, ctx: ?*anyopaque, on_done: *const fn (ctx: ?*anyopaque, result: ?types.SearchResponse) void) Allocator.Error!void {
        const strings = try std.mem.concat(gpa, u8, &.{ req.query, req.scope, req.current_dir });
        errdefer gpa.free(strings);
        const j = try gpa.create(SearchJob);
        const q_end = req.query.len;
        const s_end = q_end + req.scope.len;
        j.* = .{
            .gpa = gpa,
            .engine = engine,
            .strings = strings,
            .req = .{ .query = strings[0..q_end], .scope = strings[q_end..s_end], .current_dir = strings[s_end..], .limit = req.limit },
            .ctx = ctx,
            .on_done = on_done,
        };
        jobs.submit(&j.job);
    }

    fn run(job: *jobs.Job) void {
        const j: *SearchJob = @fieldParentPtr("job", job);
        j.result = j.engine.search(j.gpa, j.req.query, j.req.scope, j.req.current_dir, j.req.limit) catch null;
    }

    fn done(job: *jobs.Job) void {
        const j: *SearchJob = @fieldParentPtr("job", job);
        j.on_done(j.ctx, j.result);
        const gpa = j.gpa;
        gpa.free(j.strings);
        gpa.destroy(j);
    }
};

pub const StatusJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    engine: *Engine,
    ctx: ?*anyopaque,
    on_done: *const fn (ctx: ?*anyopaque, result: ?types.IndexStatus) void,
    result: ?types.IndexStatus = null,

    /// The full status (service probe, install and update checks) off the main thread.
    pub fn start(gpa: Allocator, engine: *Engine, ctx: ?*anyopaque, on_done: *const fn (ctx: ?*anyopaque, result: ?types.IndexStatus) void) Allocator.Error!void {
        const j = try gpa.create(StatusJob);
        j.* = .{ .gpa = gpa, .engine = engine, .ctx = ctx, .on_done = on_done };
        jobs.submit(&j.job);
    }

    fn run(job: *jobs.Job) void {
        const j: *StatusJob = @fieldParentPtr("job", job);
        j.result = j.engine.status(j.gpa) catch null;
    }

    fn done(job: *jobs.Job) void {
        const j: *StatusJob = @fieldParentPtr("job", job);
        j.on_done(j.ctx, j.result);
        const gpa = j.gpa;
        gpa.destroy(j);
    }
};
