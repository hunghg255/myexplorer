//! Tests: the app's shutdown order. Long-lived workers (folder and git
//! watchers, a paused transfer, a worker in a raw OS-style wait that
//! nobody stopped) must not keep `jobs.deinit` waiting: it returns within
//! a bounded time, and the owners free their state afterwards.
const std = @import("std");
const jobs = @import("jobs.zig");
const fs = @import("fs/fs.zig");
const git = @import("git/git.zig");
const u = @import("fs/testutil.zig");

const Io = std.Io;
/// Far more than `jobs.poll_ms`, far less than "forever".
const bound_ms = 3000;

/// A worker like a watcher on Windows: blocked in a wait `std.Io` cannot
/// interrupt (here a busy wait with yields), looking up at most every
/// `poll_ms` whether it must stop. Its owner "forgot" to stop it.
const Forgotten = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    started: std.atomic.Value(bool) = .init(false),
    exited: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),

    fn run(j: *jobs.Job) void {
        const f: *Forgotten = @fieldParentPtr("job", j);
        f.started.store(true, .release);
        while (!jobs.shouldStop(j)) rawWait(jobs.poll_ms);
        f.exited.store(true, .release);
    }

    fn done(j: *jobs.Job) void {
        const f: *Forgotten = @fieldParentPtr("job", j);
        f.finished.store(true, .release);
    }

    /// Not a `std.Io` cancelation point (like WaitForMultipleObjects).
    fn rawWait(ms: u32) void {
        const until = Io.Timestamp.now(u.io, .awake).toMilliseconds() + ms;
        while (Io.Timestamp.now(u.io, .awake).toMilliseconds() < until) std.Thread.yield() catch {};
    }

    fn isStarted(f: *Forgotten) bool {
        return f.started.load(.acquire);
    }
};

fn nowMs() i64 {
    return Io.Timestamp.now(u.io, .awake).toMilliseconds();
}

test "shutdown returns promptly with watchers, a paused transfer and a forgotten worker" {
    u.startJobs();
    var stopped = false;
    defer if (!stopped) u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.mkdir("a");
    try t.mkdir("b/.git");
    try t.mkdir("dst");
    try t.write("src/f.bin", "payload");

    // Folder watchers, as two open panes make them.
    var watcher = try fs.Watcher.init(u.gpa, u.io);
    defer watcher.deinit();
    try watcher.setWatchedDirs(&.{ t.path("a"), t.path("b") });

    // A repository watcher.
    const g = try git.Git.create(u.gpa, u.io);
    defer g.destroy();
    g.setWatchedRepos(&.{t.path("b")}) catch {};

    // A transfer queued paused: its worker waits for "resume".
    var transfers: fs.Transfers = .init(u.gpa, u.io);
    defer transfers.deinit();
    const items = [_]fs.TransferPlanItem{.{ .source = t.path("src/f.bin"), .policy = .keep_both }};
    _ = try transfers.start(&items, t.path("dst"), .copy, .{ .start_paused = true });

    var forgotten: Forgotten = .{};
    jobs.submit(&forgotten.job);
    try u.waitFor(&forgotten, Forgotten.isStarted);

    // The order main uses: nothing is stopped by hand here, the bound
    // must hold for whatever an owner forgot.
    const t0 = nowMs();
    jobs.deinit();
    stopped = true;
    const took = nowMs() - t0;
    try std.testing.expect(took < bound_ms);
    try std.testing.expect(forgotten.exited.load(.acquire));
    try std.testing.expect(forgotten.finished.load(.acquire));
    try std.testing.expect(!jobs.shuttingDown());
}

test "after shutdown, a job runs inline and its done runs too" {
    u.startJobs();
    u.stopJobs();
    const T = struct {
        job: jobs.Job = .{ .run = run, .done = done },
        ran: bool = false,
        finished: bool = false,
        fn run(j: *jobs.Job) void {
            const s: *@This() = @fieldParentPtr("job", j);
            s.ran = true;
        }
        fn done(j: *jobs.Job) void {
            const s: *@This() = @fieldParentPtr("job", j);
            s.finished = true;
        }
    };
    var x: T = .{};
    jobs.submit(&x.job);
    try std.testing.expect(x.ran and x.finished);
    try std.testing.expect(!x.job.cancelled());
}
