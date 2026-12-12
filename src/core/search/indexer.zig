//! Background tasks of the engine (Rust `index.rs::start_index` and its
//! loops). Each holds the generation it started in and quits once
//! `startIndex`/`stopIndex` moved past it.
//!
//! Index order: (1) scan apps so the launcher fills at once; (2) ask the
//! service to rebuild if it was in use; (3) attach to the service when it
//! answers and heartbeat every 6 s; (4) else, elevated: MFT scan of every
//! fixed NTFS drive in parallel plus a walk of ReFS/exFAT drives, then USN
//! polling every 1.5 s and ReadDirectoryChangesW watchers; (5) else the
//! user-folder fallback.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const engine_mod = @import("engine.zig");
const apps_mod = @import("apps.zig");
const ntfs = @import("ntfs.zig");
const walk = @import("walk.zig");
const watch = @import("watch.zig");
const volume = @import("volume.zig");
const vpaths = @import("volume_paths.zig");
const pipe_client = @import("pipe_client.zig");
const sys = @import("sys.zig");
const types = @import("types.zig");
const Engine = engine_mod.Engine;
const VolumeIndex = volume.VolumeIndex;

pub const heartbeat_ms = 6000;
pub const usn_poll_ms = 1500;

fn sleepMs(io: Io, ms: i64) bool {
    io.sleep(.fromMilliseconds(ms), .awake) catch return false;
    return true;
}

fn freeDrives(gpa: Allocator, drives: [][]u8) void {
    for (drives) |d| gpa.free(d);
    gpa.free(drives);
}

pub fn indexTask(e: *Engine, epoch: u64, drives: [][]u8, was_service: bool) void {
    defer freeDrives(e.gpa, drives);
    const started = Io.Timestamp.now(e.io, .awake);

    var roots_arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer roots_arena.deinit();
    const roots = e.config.app_roots orelse apps_mod.envRoots(roots_arena.allocator());
    var list = apps_mod.scan(e.gpa, e.io, roots) catch return;
    if (e.currentGeneration() != epoch) return list.deinit();
    e.lock.lockUncancelable(e.io);
    if (e.apps) |*old| old.deinit();
    e.apps = list;
    e.lock.unlock(e.io);

    if (e.config.use_service) {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (was_service) _ = pipe_client.send(a, .{ .rebuild = .{ .include_drives = drives } }) catch {};
        const resp = pipe_client.send(a, .status) catch null;
        if (resp != null and resp.? == .status) {
            if (e.currentGeneration() != epoch) return;
            if (e.applyServiceStatus(resp.?.status, epoch)) heartbeatLoop(e, epoch);
            return;
        }
    }

    var result = buildLocal(e, drives) catch return;
    if (e.currentGeneration() != epoch) {
        for (result.volumes.items) |*v| v.deinit();
        result.volumes.deinit(e.gpa);
        return;
    }
    const ns = started.untilNow(e.io, .awake).toNanoseconds();
    e.lock.lockUncancelable(e.io);
    e.clearVolumes();
    e.volumes.deinit(e.gpa);
    e.volumes = result.volumes;
    e.mode = result.mode;
    e.state = .ready;
    e.scan_ms = types.roundMs(@as(f64, @floatFromInt(ns)) / 1e6, 10);
    e.usn_watching = result.watch_usn;
    e.setError(result.errText());
    e.lock.unlock(e.io);
    for (result.non_ntfs[0..result.non_ntfs_len]) |root| e.spawn(watchTask, .{ e, epoch, root });
    if (result.watch_usn) usnLoop(e, epoch);
}

const Local = struct {
    mode: types.Mode,
    volumes: std.ArrayList(VolumeIndex),
    err: ?[]const u8 = null,
    watch_usn: bool = false,
    non_ntfs: [26][3]u8 = undefined,
    non_ntfs_len: usize = 0,
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,

    /// `err`, or the formatted per-drive errors (valid while `l` lives).
    fn errText(l: *const Local) ?[]const u8 {
        if (l.err) |s| return s;
        return if (l.err_len > 0) l.err_buf[0..l.err_len] else null;
    }
};

const DriveJob = struct {
    e: *Engine,
    drives: []const ntfs.FixedDrive,
    results: []?VolumeIndex,
    errors: []?ntfs.ScanError,
    next: std.atomic.Value(usize) = .init(0),

    fn work(j: *DriveJob) void {
        while (true) {
            const i = j.next.fetchAdd(1, .monotonic);
            if (i >= j.drives.len) return;
            j.results[i] = ntfs.scanFixedVolume(j.e.gpa, j.e.io, j.drives[i], null) catch |err| blk: {
                j.errors[i] = err;
                break :blk null;
            };
        }
    }
};

fn fallback(e: *Engine, out: *Local) Allocator.Error!void {
    if (e.config.fallback_fixed_drives and e.config.fallback_roots == null) {
        const fixed = try ntfs.listFixedDrives(e.gpa, &.{});
        defer e.gpa.free(fixed);
        for (fixed) |d| {
            var v = try walk.scanTree(e.gpa, e.io, &d.root, null);
            out.volumes.append(e.gpa, v) catch |err| {
                v.deinit();
                return err;
            };
        }
        if (out.volumes.items.len > 0) return;
    }
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    const roots = e.config.fallback_roots orelse try walk.fallbackRoots(arena.allocator(), e.io);
    var vols = try walk.scanUserFolders(e.gpa, e.io, roots);
    defer vols.deinit(e.gpa);
    try out.volumes.appendSlice(e.gpa, vols.items);
}

fn buildLocal(e: *Engine, drives: []const []const u8) Allocator.Error!Local {
    var out: Local = .{ .mode = .fallback, .volumes = .empty };
    errdefer {
        for (out.volumes.items) |*v| v.deinit();
        out.volumes.deinit(e.gpa);
    }
    if (!e.config.use_mft or !sys.isElevated()) {
        try fallback(e, &out);
        return out;
    }
    const fixed = try ntfs.listFixedDrives(e.gpa, drives);
    defer e.gpa.free(fixed);
    if (fixed.len == 0) {
        try fallback(e, &out);
        out.err = "No local fixed drives found; using user folder index.";
        return out;
    }
    const results = try e.gpa.alloc(?VolumeIndex, fixed.len);
    defer e.gpa.free(results);
    const errors = try e.gpa.alloc(?ntfs.ScanError, fixed.len);
    defer e.gpa.free(errors);
    @memset(results, null);
    @memset(errors, null);
    var job: DriveJob = .{ .e = e, .drives = fixed, .results = results, .errors = errors };
    walk.runWorkers(e.io, fixed.len, DriveJob.work, &job);

    var w: std.Io.Writer = .fixed(&out.err_buf);
    var n_err: usize = 0;
    for (fixed, results, errors, 0..) |d, *r, err, i| {
        if (r.*) |v| {
            r.* = null;
            out.volumes.append(e.gpa, v) catch |x| {
                var vv = v;
                vv.deinit();
                for (results[i + 1 ..]) |*rest| if (rest.*) |*z| z.deinit();
                return x;
            };
            if (v.journal_id != 0) out.watch_usn = true;
            if (!d.is_ntfs) {
                out.non_ntfs[out.non_ntfs_len] = d.root;
                out.non_ntfs_len += 1;
            }
        }
        if (err) |x| {
            w.print("{s}Could not index {s} ({s})", .{ if (n_err > 0) "; " else "", &d.root, @errorName(x) }) catch {};
            n_err += 1;
        }
    }
    out.err_len = w.end;
    if (out.volumes.items.len == 0) {
        out.watch_usn = false;
        out.non_ntfs_len = 0;
        try fallback(e, &out);
        return out;
    }
    out.mode = .ntfs_mft;
    return out;
}

/// Keeps the service awake while the UI runs; stops when it goes away.
pub fn heartbeatLoop(e: *Engine, epoch: u64) void {
    while (sleepMs(e.io, heartbeat_ms)) {
        if (e.currentGeneration() != epoch) return;
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        _ = pipe_client.send(arena.allocator(), .{ .heartbeat = .{ .idle = e.ui_idle.load(.acquire) } }) catch return;
    }
}

pub fn sendSetIdle(e: *Engine, idle: bool) void {
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    _ = pipe_client.send(arena.allocator(), .{ .set_idle = .{ .idle = idle } }) catch {};
}

/// In-process USN polling; paused while the UI is idle.
fn usnLoop(e: *Engine, epoch: u64) void {
    while (sleepMs(e.io, usn_poll_ms)) {
        if (e.currentGeneration() != epoch) return;
        if (e.ui_idle.load(.acquire)) continue;
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        if (e.currentGeneration() != epoch) return;
        for (e.volumes.items) |*v| if (v.journal_id != 0) {
            _ = ntfs.pollUsn(e.gpa, v);
        };
    }
}

const WatchCtx = struct { e: *Engine, epoch: u64, root: []const u8 };

fn watchStop(ctx: *anyopaque) bool {
    const c: *WatchCtx = @ptrCast(@alignCast(ctx));
    return c.e.currentGeneration() != c.epoch;
}

fn watchChange(ctx: *anyopaque, ch: watch.Change) void {
    const c: *WatchCtx = @ptrCast(@alignCast(ctx));
    c.e.lock.lockUncancelable(c.e.io);
    defer c.e.lock.unlock(c.e.io);
    if (c.e.currentGeneration() != c.epoch) return;
    applyChange(c.e.volumes.items, c.root, ch);
}

/// Applies a watcher change to the volume rooted at `root`; the caller
/// holds the volumes' write lock.
pub fn applyChange(vols: []VolumeIndex, root: []const u8, ch: watch.Change) void {
    for (vols) |*v| {
        if (!std.ascii.eqlIgnoreCase(v.root, root)) continue;
        if (ch.deleted) vpaths.removeRelative(v, ch.rel) else vpaths.upsertRelative(v, ch.rel, ch.is_dir) catch {};
        return;
    }
}

fn watchTask(e: *Engine, epoch: u64, root: [3]u8) void {
    var ctx: WatchCtx = .{ .e = e, .epoch = epoch, .root = &root };
    watch.watchDrive(&root, watchStop, &ctx, watchChange);
}
