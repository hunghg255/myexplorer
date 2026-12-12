//! Background copy/move jobs (VeloFiles' transfer.rs): sizes are measured
//! first, then each plan item is transferred with its conflict policy,
//! 256 KiB at a time so pause and cancel answer within a chunk. The UI
//! polls snapshots.
//!
//!     var transfers: Transfers = .init(gpa, io);
//!     defer transfers.deinit();
//!     const id = try transfers.start(items, dest, .copy, .{});
//!     if (try transfers.poll(id, frame_arena)) |p| ...
//!     transfers.release(id);
const std = @import("std");
const types = @import("types.zig");
const paths = @import("paths.zig");
const copy = @import("copy.zig");
const jobs = @import("../jobs.zig");
const registry = @import("registry.zig");
const message = @import("errors.zig").message;

const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const JobId = registry.JobId;

pub const Options = struct {
    /// Queue the job paused (it starts on `resume`).
    start_paused: bool = false,
    /// Tests only: a sleep after each chunk.
    throttle_ns: u64 = 0,
    /// Tests only: moves copy then delete, as across drives.
    force_copy: bool = false,
    /// Tests only: replaces the removal of a moved source.
    remove_hook: ?*const fn (io: Io, path: []const u8) anyerror!void = null,
};

const Job = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    io: Io,
    refs: std.atomic.Value(u32) = .init(2),
    /// Inputs, immutable once started.
    arena: std.heap.ArenaAllocator,
    items: []types.TransferPlanItem,
    dest_dir: []const u8,
    kind: types.TransferKind,
    ctl: copy.Control,
    total_bytes: std.atomic.Value(u64) = .init(0),

    /// Guards everything below.
    lock: Io.Mutex = .init,
    state: types.JobState,
    processed_items: u64 = 0,
    current_name: []const u8,
    completed: std.ArrayList(types.TransferPair) = .empty,
    overwritten: std.ArrayList([]const u8) = .empty,
    skipped_count: u32 = 0,
    error_message: ?[]u8 = null,
    rate_at_ns: i64 = 0,
    rate_bytes: u64 = 0,
    bytes_per_sec: u64 = 0,

    pub fn unref(j: *Job) void {
        if (j.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = j.gpa;
        for (j.completed.items) |p| {
            gpa.free(p.from);
            gpa.free(p.to);
        }
        j.completed.deinit(gpa);
        j.overwritten.deinit(gpa); // strings shared with `completed`
        if (j.error_message) |m| gpa.free(m);
        j.arena.deinit();
        gpa.destroy(j);
    }

    fn setState(j: *Job, s: types.JobState) void {
        j.lock.lockUncancelable(j.io);
        j.state = s;
        j.lock.unlock(j.io);
    }

    /// A user's cancel (or the app shutting its jobs down) is `.cancelled`;
    /// every other error, also one before any byte moved, is `.failed`
    /// with a message.
    fn isCancel(j: *Job, err: anyerror) bool {
        return switch (err) {
            error.Cancelled => true,
            // std.Io's own cancelation: only ours when someone asked for it.
            error.Canceled => j.ctl.cancel.load(.acquire) or jobs.shuttingDown(),
            else => false,
        };
    }

    fn fail(j: *Job, source: []const u8, err: anyerror) void {
        if (j.isCancel(err)) return j.setState(.cancelled);
        const msg = if (err == error.SourceNotRemoved and j.ctl.remove_error != null)
            j.gpa.print("“{s}”: {s} {s}", .{ source, message(err), message(j.ctl.remove_error.?) }) catch null
        else
            j.gpa.print("“{s}”: {s}", .{ source, message(err) }) catch null;
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.error_message = msg;
        j.state = .failed;
    }

    fn run(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        j.work() catch |err| j.fail(j.dest_dir, err);
    }

    fn done(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        j.unref();
    }

    fn work(j: *Job) !void {
        const gpa = j.gpa;
        const io = j.io;
        // Pass 1: bytes of every item that will not be skipped.
        const sizes = try j.arena.allocator().alloc(u64, j.items.len);
        var grand_total: u64 = 0;
        // Errors here (out of memory) fail the job; an unreadable source
        // measures 0 and fails in pass 2 with its own message.
        for (j.items, sizes) |item, *size| {
            try j.ctl.checkpoint();
            size.* = 0;
            if (item.policy == .skip) {
                const exact = try paths.join(gpa, j.dest_dir, paths.baseName(item.source));
                defer gpa.free(exact);
                if (paths.exists(io, exact)) continue;
            }
            size.* = try copy.measure(io, item.source, &j.ctl);
            grand_total +|= size.*;
        }
        j.total_bytes.store(grand_total, .release);

        // Pass 2: one item at a time, in order.
        const buf = try gpa.alloc(u8, copy.chunk_size);
        defer gpa.free(buf);
        for (j.items, sizes) |item, size| {
            j.lock.lockUncancelable(io);
            j.current_name = paths.baseName(item.source);
            j.lock.unlock(io);
            const out = copy.transferOne(gpa, io, item.source, j.dest_dir, j.kind, item.policy, size, buf, &j.ctl) catch |err| {
                return j.fail(item.source, err);
            };
            j.lock.lockUncancelable(io);
            defer j.lock.unlock(io);
            j.processed_items += 1;
            const o = out orelse {
                j.skipped_count += 1;
                continue;
            };
            j.completed.append(gpa, o.pair) catch {
                gpa.free(o.pair.from);
                gpa.free(o.pair.to);
                continue;
            };
            if (o.overwritten) j.overwritten.append(gpa, o.pair.to) catch {};
        }
        j.ctl.transferred.store(grand_total, .release);
        j.setState(.done);
    }
};

pub const Transfers = struct {
    reg: registry.Registry(Job),

    pub fn init(gpa: Allocator, io: Io) Transfers {
        return .{ .reg = .init(gpa, io) };
    }

    /// Cancels every job and forgets them (workers finish on their own).
    pub fn deinit(t: *Transfers) void {
        t.cancelAll();
        t.reg.deinit();
    }

    /// Starts copying or moving `items` into `dest_dir` on a worker.
    pub fn start(t: *Transfers, items: []const types.TransferPlanItem, dest_dir: []const u8, kind: types.TransferKind, options: Options) !JobId {
        const gpa = t.reg.gpa;
        const io = t.reg.io;
        if (!paths.isDir(io, dest_dir)) return error.DestinationNotDirectory;
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .items = &.{},
            .dest_dir = "",
            .kind = kind,
            .ctl = .{
                .io = io,
                .paused = options.start_paused,
                .throttle_ns = options.throttle_ns,
                .force_copy = options.force_copy,
                .remove_hook = options.remove_hook,
            },
            .state = if (options.start_paused) .paused else .running,
            .current_name = "",
        };
        errdefer j.arena.deinit();
        const a = j.arena.allocator();
        j.dest_dir = try a.dupe(u8, dest_dir);
        j.items = try a.alloc(types.TransferPlanItem, items.len);
        for (items, j.items) |src, *dst| dst.* = .{ .source = try a.dupe(u8, src.source), .policy = src.policy };
        if (j.items.len > 0) j.current_name = paths.baseName(j.items[0].source);
        const id = try t.reg.add(j);
        jobs.submit(&j.job);
        return id;
    }

    /// A snapshot of job `id` (null once released); strings and slices are
    /// allocated in `arena`.
    pub fn poll(t: *Transfers, id: JobId, arena: Allocator) !?types.TransferProgress {
        const j = t.reg.acquire(id) orelse return null;
        defer j.unref();
        const total = j.total_bytes.load(.acquire);
        const moved = j.ctl.transferred.load(.acquire);
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        updateRate(j, moved);
        const completed = try arena.alloc(types.TransferPair, j.completed.items.len);
        for (j.completed.items, completed) |p, *o| o.* = .{ .from = try arena.dupe(u8, p.from), .to = try arena.dupe(u8, p.to) };
        const overwritten = try arena.alloc([]const u8, j.overwritten.items.len);
        for (j.overwritten.items, overwritten) |p, *o| o.* = try arena.dupe(u8, p);
        return .{
            .state = j.state,
            .total_bytes = total,
            .transferred_bytes = moved,
            .total_items = j.items.len,
            .processed_items = j.processed_items,
            .current_name = try arena.dupe(u8, j.current_name),
            .bytes_per_sec = j.bytes_per_sec,
            .skipped_count = j.skipped_count,
            .skipped_links = j.ctl.skipped_links.load(.monotonic),
            .error_message = if (j.error_message) |m| try arena.dupe(u8, m) else null,
            .completed = completed,
            .overwritten_destinations = overwritten,
        };
    }

    fn updateRate(j: *Job, moved: u64) void {
        if (j.state != .running) {
            j.bytes_per_sec = 0;
            j.rate_at_ns = 0;
            return;
        }
        const now: i64 = @intCast(Io.Timestamp.now(j.io, .awake).nanoseconds);
        if (j.rate_at_ns == 0) {
            j.rate_at_ns = now;
            j.rate_bytes = moved;
            return;
        }
        const elapsed = now - j.rate_at_ns;
        if (elapsed < 250 * std.time.ns_per_ms) return;
        const delta: u128 = moved -| j.rate_bytes;
        const inst: u64 = @intCast(@min(delta * std.time.ns_per_s / @as(u128, @intCast(elapsed)), std.math.maxInt(u64)));
        j.bytes_per_sec = if (j.bytes_per_sec == 0) inst else (j.bytes_per_sec + inst) / 2;
        j.rate_at_ns = now;
        j.rate_bytes = moved;
    }

    pub fn pause(t: *Transfers, id: JobId) void {
        const j = t.reg.acquire(id) orelse return;
        defer j.unref();
        j.ctl.setPaused(true);
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        if (j.state == .running) j.state = .paused;
    }

    pub fn @"resume"(t: *Transfers, id: JobId) void {
        const j = t.reg.acquire(id) orelse return;
        defer j.unref();
        j.lock.lockUncancelable(j.io);
        if (j.state == .paused) j.state = .running;
        j.lock.unlock(j.io);
        j.ctl.setPaused(false);
    }

    /// Asks job `id` to stop; a partial item is removed and an overwritten
    /// destination restored.
    pub fn cancel(t: *Transfers, id: JobId) void {
        const j = t.reg.acquire(id) orelse return;
        defer j.unref();
        j.job.cancel();
        j.ctl.requestCancel();
    }

    /// Cancels job `id` if it still runs and forgets it.
    pub fn release(t: *Transfers, id: JobId) void {
        const j = t.reg.remove(id) orelse return;
        j.job.cancel();
        j.ctl.requestCancel();
        j.unref();
    }

    pub fn cancelAll(t: *Transfers) void {
        const all = t.reg.drain() catch return;
        defer t.reg.gpa.free(all);
        for (all) |j| {
            j.job.cancel();
            j.ctl.requestCancel();
            j.unref();
        }
    }
};

test "only a requested cancel counts as cancelled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var j: Job = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .items = &.{}, .dest_dir = "", .kind = .copy, .ctl = .{ .io = io }, .state = .running, .current_name = "" };
    defer j.arena.deinit();
    try std.testing.expect(j.isCancel(error.Cancelled));
    try std.testing.expect(!j.isCancel(error.Canceled));
    try std.testing.expect(!j.isCancel(error.AccessDenied));
    j.fail("/x", error.AccessDenied);
    try std.testing.expectEqual(types.JobState.failed, j.state);
    try std.testing.expectEqualStrings("“/x”: Access is denied.", j.error_message.?);
    gpa.free(j.error_message.?);
    j.error_message = null;
    j.ctl.requestCancel();
    try std.testing.expect(j.isCancel(error.Canceled));
    j.fail("/x", error.Canceled);
    try std.testing.expectEqual(types.JobState.cancelled, j.state);
    try std.testing.expect(j.error_message == null);
}
