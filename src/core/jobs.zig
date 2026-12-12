//! Background work for the whole app.
//!
//! Views and app state live on the main thread. Anything that touches the
//! disk, the shell, a process or the network runs here, on a worker of the
//! process's `std.Io` (a thread each, `Group.concurrent`). Its result comes
//! back to the main thread through the mainthread plugin, and the windows
//! are redrawn.
//!
//!     const Job = struct {
//!         job: jobs.Job = .{ .run = run, .done = done },
//!         path: []u8,
//!         result: ?Listing = null,
//!         fn run(j: *jobs.Job) void { const s: *@This() = @fieldParentPtr("job", j); ... } // a worker
//!         fn done(j: *jobs.Job) void { ... }                                                  // the main thread
//!     };
//!     jobs.submit(&my_job.job);
//!
//! `run` checks `j.cancelled()` at its loop heads and returns early. `done`
//! is called once, on the main thread, even after a cancel, and owns
//! freeing the job. Without a main thread queue (unit tests), `done` runs
//! on the worker right after `run`.
const std = @import("std");
const builtin = @import("builtin");
const mainthread = @import("mainthread");

pub const Job = struct {
    /// Runs on a worker thread.
    run: *const fn (*Job) void,
    /// Runs on the main thread after `run` returns (also after a cancel).
    done: ?*const fn (*Job) void = null,
    cancel_flag: std.atomic.Value(bool) = .init(false),
    /// Progress for the UI, written by `run`, read by views: 0..total.
    progress: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),

    pub fn cancel(j: *Job) void {
        j.cancel_flag.store(true, .release);
    }

    /// True once `cancel` was called or the app is shutting down.
    pub fn cancelled(j: *const Job) bool {
        return j.cancel_flag.load(.acquire) or stopping.load(.acquire);
    }
};

/// Set by `deinit` while it waits for the workers: every job's
/// `cancelled()` is true, and long waits (`waitStop`) return.
var stopping: std.atomic.Value(bool) = .init(false);

/// The longest a cancel-aware wait sleeps before it looks again.
pub const poll_ms: u32 = 200;

/// True while the jobs are being shut down.
pub fn shuttingDown() bool {
    return stopping.load(.acquire);
}

/// For a worker blocked in a long OS wait (watchers): true when it must
/// stop now: `j` cancelled, the app shutting down, or `std.Io` asked its
/// task to cancel (`Group.cancel`). Wait at most `poll_ms` between calls.
pub fn shouldStop(j: *const Job) bool {
    if (j.cancelled()) return true;
    const the_io = io_global orelse return false;
    the_io.checkCancel() catch {
        the_io.recancel();
        return true;
    };
    return false;
}

var io_global: ?std.Io = null;
var group: std.Io.Group = .init;
var main_queue = false;
var redraw_hook: ?*const fn () void = null;

/// Once, on the main thread, at start. `redraw` draws every window again.
pub fn init(the_io: std.Io, redraw_fn: ?*const fn () void) void {
    stopping.store(false, .release);
    io_global = the_io;
    redraw_hook = redraw_fn;
    main_queue = if (builtin.is_test) false else blk: {
        mainthread.init() catch break :blk false;
        break :blk true;
    };
}

/// Cancels what still runs and waits for it, as the app quits. Owners
/// stop their long-lived workers first (watchers, scans); a worker they
/// forgot still sees `cancelled()` / `shouldStop()` and returns within
/// `poll_ms`. Jobs submitted afterwards run inline, `done` included.
pub fn deinit() void {
    const the_io = io_global orelse return;
    stopping.store(true, .release);
    group.cancel(the_io);
    io_global = null;
    stopping.store(false, .release);
}

/// Whether `submit` starts workers. Without them a job runs inline, so a
/// job that loops until stopped (a watcher) must not be submitted.
pub fn hasWorkers() bool {
    return io_global != null;
}

/// The app's `std.Io`, for code that needs one (files, processes, clocks).
pub fn io() std.Io {
    return io_global orelse @panic("jobs.init was not called");
}

/// Starts `j` on a worker. If no worker can start, it runs here. After
/// `deinit` (or before `init`) it runs here, and so does `done`: nobody
/// drains the main thread queue any more.
pub fn submit(j: *Job) void {
    const the_io = io_global orelse {
        j.run(j);
        complete(j);
        return;
    };
    group.concurrent(the_io, work, .{j}) catch work(j);
}

fn work(j: *Job) void {
    j.run(j);
    finish(j);
}

fn finish(j: *Job) void {
    if (main_queue and mainthread.post(j, onMain)) return;
    complete(j);
}

fn onMain(ctx: ?*anyopaque) callconv(.c) void {
    complete(@ptrCast(@alignCast(ctx)));
}

fn complete(j: *Job) void {
    if (j.done) |d| d(j);
    if (redraw_hook) |r| r();
}

/// Runs `func(ctx)` on the main thread soon (from any thread), then redraws.
/// Returns false if it could not be queued (the caller keeps `ctx`).
pub fn post(ctx: ?*anyopaque, func: mainthread.Func) bool {
    if (!main_queue) {
        func(ctx);
        return true;
    }
    return mainthread.post(ctx, func);
}

/// Asks the windows to draw again (main thread).
pub fn redraw() void {
    if (redraw_hook) |r| r();
}

test "a job runs and completes without a main thread queue" {
    const T = struct {
        job: Job = .{ .run = run, .done = done },
        ran: bool = false,
        finished: bool = false,
        fn run(j: *Job) void {
            const s: *@This() = @fieldParentPtr("job", j);
            s.ran = true;
        }
        fn done(j: *Job) void {
            const s: *@This() = @fieldParentPtr("job", j);
            s.finished = true;
        }
    };
    var t: T = .{};
    submit(&t.job);
    try std.testing.expect(t.ran and t.finished);
}

test {
    _ = @import("shutdown_test.zig");
}
