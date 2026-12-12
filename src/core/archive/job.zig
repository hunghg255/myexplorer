//! Background compress and extract jobs, polled by id like core/fs
//! transfers. A job holds two references (the table's and the worker's);
//! a poll takes a third while it copies the snapshot into the caller's arena.
//! Workers do not use the browse cache, so jobs may outlive it.
const std = @import("std");
const fs = @import("../fs/fs.zig");
const jobs = @import("../jobs.zig");
const extract = @import("extract.zig");
const compress = @import("compress.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = fs.types;
pub const JobId = fs.JobId;

pub const Options = struct {
    /// Tests only: sleep per chunk so a cancel lands mid-run.
    throttle_ns: u64 = 0,
};

const Params = union(types.ArchiveJobKind) {
    compress: struct {
        sources: []const []const u8,
        dest_dir: []const u8,
        name: ?[]const u8,
        format: types.ArchiveFormat,
    },
    extract: struct {
        archive: []const u8,
        dest_dir: []const u8,
        into_subfolder: bool,
        rules: []const types.ExtractConflictRule,
        default_policy: types.ConflictPolicy,
    },
};

const Job = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    io: Io,
    refs: std.atomic.Value(u32) = .init(2),
    arena: std.heap.ArenaAllocator,
    params: Params,
    password: ?[]const u8,
    prog: progress.Progress,

    lock: Io.Mutex = .init,
    state: types.JobState = .running,
    output_path: ?[]u8 = null,
    error_message: ?[]u8 = null,

    pub fn unref(j: *Job) void {
        if (j.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = j.gpa;
        if (j.output_path) |p| gpa.free(p);
        if (j.error_message) |m| gpa.free(m);
        if (j.password) |p| {
            std.crypto.secureZero(u8, @constCast(p));
        }
        j.arena.deinit();
        gpa.destroy(j);
    }

    fn run(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        const result = switch (j.params) {
            .compress => |c| compress.compress(j.gpa, j.io, c.sources, c.dest_dir, c.name, c.format, j.password, &j.prog),
            .extract => |x| extract.extractArchive(j.gpa, j.io, null, x.archive, x.dest_dir, x.into_subfolder, x.rules, x.default_policy, j.password, &j.prog),
        };
        const path = result catch |err| return j.fail(err);
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.output_path = path;
        j.state = .done;
    }

    fn fail(j: *Job, err: anyerror) void {
        const subject = switch (j.params) {
            .compress => |c| c.dest_dir,
            .extract => |x| x.archive,
        };
        const cancelled = err == error.Cancelled or j.prog.cancelled();
        const msg = if (cancelled) null else progress.describe(j.gpa, err, subject) catch null;
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.error_message = msg;
        j.state = if (cancelled) .cancelled else .failed;
    }

    fn done(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        j.unref();
    }

    fn stop(j: *Job) void {
        j.job.cancel();
        j.prog.requestCancel();
    }
};

pub const Jobs = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    next_id: JobId = 1,
    map: std.AutoArrayHashMapUnmanaged(JobId, *Job) = .empty,

    pub fn init(gpa: Allocator, io: Io) Jobs {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(t: *Jobs) void {
        t.cancelAll();
        t.map.deinit(t.gpa);
    }

    fn create(t: *Jobs, password: ?[]const u8, options: Options) !*Job {
        const j = try t.gpa.create(Job);
        j.* = .{
            .gpa = t.gpa,
            .io = t.io,
            .arena = .init(t.gpa),
            .params = undefined,
            .password = null,
            .prog = .init(t.io),
        };
        j.prog.throttle_ns = options.throttle_ns;
        if (password) |p| if (p.len > 0) {
            j.password = j.arena.allocator().dupe(u8, p) catch |e| {
                j.arena.deinit();
                t.gpa.destroy(j);
                return e;
            };
        };
        return j;
    }

    fn discard(t: *Jobs, j: *Job) void {
        j.arena.deinit();
        t.gpa.destroy(j);
    }

    fn submit(t: *Jobs, j: *Job) !JobId {
        t.mutex.lockUncancelable(t.io);
        const id = t.next_id;
        t.map.put(t.gpa, id, j) catch |e| {
            t.mutex.unlock(t.io);
            return e;
        };
        t.next_id +%= 1;
        if (t.next_id == 0) t.next_id = 1;
        t.mutex.unlock(t.io);
        jobs.submit(&j.job);
        return id;
    }

    /// Compresses `sources` into a new archive in `dest_dir` (see compress.zig).
    pub fn startCompress(t: *Jobs, sources: []const []const u8, dest_dir: []const u8, name: ?[]const u8, format: types.ArchiveFormat, password: ?[]const u8, options: Options) !JobId {
        const j = try t.create(password, options);
        errdefer t.discard(j);
        const a = j.arena.allocator();
        const srcs = try a.alloc([]const u8, sources.len);
        for (sources, srcs) |s, *d| d.* = try a.dupe(u8, s);
        j.params = .{ .compress = .{
            .sources = srcs,
            .dest_dir = try a.dupe(u8, dest_dir),
            .name = if (name) |n| try a.dupe(u8, n) else null,
            .format = format,
        } };
        if (srcs.len > 0) j.prog.setName(srcs[0]);
        return t.submit(j);
    }

    /// Extracts all of `archive` into `dest_dir` (or a new subfolder),
    /// overwriting what is there.
    pub fn startExtract(t: *Jobs, archive: []const u8, dest_dir: []const u8, into_subfolder: bool, password: ?[]const u8, options: Options) !JobId {
        return t.startExtractWithConflicts(archive, dest_dir, into_subfolder, &.{}, .overwrite, password, options);
    }

    /// Like startExtract with per-entry conflict rules (see inspectExtractConflicts).
    pub fn startExtractWithConflicts(t: *Jobs, archive: []const u8, dest_dir: []const u8, into_subfolder: bool, rules: []const types.ExtractConflictRule, default_policy: types.ConflictPolicy, password: ?[]const u8, options: Options) !JobId {
        const j = try t.create(password, options);
        errdefer t.discard(j);
        const a = j.arena.allocator();
        const own_rules = try a.alloc(types.ExtractConflictRule, rules.len);
        for (rules, own_rules) |r, *d| d.* = .{ .relative_path = try a.dupe(u8, r.relative_path), .policy = r.policy };
        j.params = .{ .extract = .{
            .archive = try a.dupe(u8, archive),
            .dest_dir = try a.dupe(u8, dest_dir),
            .into_subfolder = into_subfolder,
            .rules = own_rules,
            .default_policy = default_policy,
        } };
        j.prog.setName(archive);
        return t.submit(j);
    }

    fn acquire(t: *Jobs, id: JobId) ?*Job {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        const j = t.map.get(id) orelse return null;
        _ = j.refs.fetchAdd(1, .monotonic);
        return j;
    }

    /// A snapshot of job `id` in `arena`, or null for an unknown id.
    pub fn poll(t: *Jobs, id: JobId, arena: Allocator) !?types.ArchiveProgress {
        const j = t.acquire(id) orelse return null;
        defer j.unref();
        const p = &j.prog;
        const name = try p.currentName(arena);
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        return .{
            .kind = std.meta.activeTag(j.params),
            .state = j.state,
            .total_bytes = p.total_bytes.load(.monotonic),
            .processed_bytes = p.processed_bytes.load(.monotonic),
            .total_items = p.total_items.load(.monotonic),
            .processed_items = p.processed_items.load(.monotonic),
            .current_name = name,
            .output_path = if (j.output_path) |o| try arena.dupe(u8, o) else null,
            .error_message = if (j.error_message) |m| try arena.dupe(u8, m) else null,
        };
    }

    /// Asks job `id` to stop; partial output is removed.
    pub fn cancel(t: *Jobs, id: JobId) void {
        const j = t.acquire(id) orelse return;
        defer j.unref();
        j.stop();
    }

    /// Cancels job `id` if it still runs and forgets it.
    pub fn release(t: *Jobs, id: JobId) void {
        t.mutex.lockUncancelable(t.io);
        const kv = t.map.fetchSwapRemove(id);
        t.mutex.unlock(t.io);
        const j = (kv orelse return).value;
        j.stop();
        j.unref();
    }

    pub fn cancelAll(t: *Jobs) void {
        t.mutex.lockUncancelable(t.io);
        const all = t.gpa.dupe(*Job, t.map.values()) catch {
            t.mutex.unlock(t.io);
            return;
        };
        t.map.clearRetainingCapacity();
        t.mutex.unlock(t.io);
        defer t.gpa.free(all);
        for (all) |j| {
            j.stop();
            j.unref();
        }
    }

    pub fn count(t: *Jobs) usize {
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        return t.map.count();
    }
};
