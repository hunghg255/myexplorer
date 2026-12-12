//! One scan: a refcounted job whose worker jobs (core/jobs) share a work
//! stack of directories and add nodes to the build arena under a lock. The
//! last worker out finalizes the tree and parks it in the scan.
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("../jobs.zig");
const arena_mod = @import("arena.zig");
const enumerate = @import("enumerate.zig");
const types = @import("types.zig");
const disk = @import("../../platform/win32/diskio.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = arena_mod.Arena;

pub fn cpuCount() u32 {
    return @intCast(@max(1, std.Thread.getCpuCount() catch 4));
}

pub fn workerCount(requested: u32) u32 {
    const cpus = cpuCount();
    if (requested == 0) return std.math.clamp(cpus / 4, 2, 4);
    return std.math.clamp(requested, 1, cpus);
}

/// Gives freed memory back to the OS (Windows heap compaction).
pub fn compactHeap() void {
    if (builtin.os.tag == .windows) disk.compactHeap();
}

const WorkItem = struct { node: u32, path: []u8 };

pub const Worker = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    scan: *Scan,

    fn run(j: *jobs.Job) void {
        const w: *Worker = @fieldParentPtr("job", j);
        w.scan.work();
        if (w.scan.workers_left.fetchSub(1, .acq_rel) == 1) w.scan.finish();
    }

    fn done(j: *jobs.Job) void {
        const w: *Worker = @fieldParentPtr("job", j);
        const scan = w.scan;
        const live = scan.live;
        scan.unref();
        _ = live.fetchSub(1, .release);
    }
};

pub const Scan = struct {
    gpa: Allocator,
    io: Io,
    id: u32,
    refs: std.atomic.Value(u32) = .init(1),
    /// Shared with the owner: scans with workers still running.
    live: *std.atomic.Value(u32),
    root_path: []u8,
    opts: types.ScanOptions,
    started_ms: i64,
    last_access_ms: std.atomic.Value(i64),
    cancel_flag: std.atomic.Value(bool) = .init(false),
    files: std.atomic.Value(u64) = .init(0),
    dirs: std.atomic.Value(u64) = .init(0),
    bytes: std.atomic.Value(u64) = .init(0),
    skipped: std.atomic.Value(u64) = .init(0),

    /// Guards `state`, `finished_ms`, `error_message` and `tree`.
    lock: Io.Mutex = .init,
    state: types.ScanState = .scanning,
    finished_ms: ?i64 = null,
    error_message: ?[]u8 = null,
    tree: ?Arena = null,

    // Scan-time state.
    build_lock: Io.Mutex = .init,
    build: ?Arena = null,
    work_lock: Io.Mutex = .init,
    work_cond: Io.Condition = .init,
    stack: std.ArrayList(WorkItem) = .empty,
    active: usize = 0,
    all_done: bool = false,
    workers_left: std.atomic.Value(u32) = .init(0),
    workers: []Worker = &.{},

    pub fn nowMs(io: Io) i64 {
        return Io.Timestamp.now(io, .awake).toMilliseconds();
    }

    pub fn touch(s: *Scan) void {
        s.last_access_ms.store(nowMs(s.io), .monotonic);
    }

    pub fn ref(s: *Scan) void {
        _ = s.refs.fetchAdd(1, .monotonic);
    }

    pub fn unref(s: *Scan) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = s.gpa;
        for (s.stack.items) |it| gpa.free(it.path);
        s.stack.deinit(gpa);
        if (s.build) |*b| b.deinit();
        if (s.tree) |*t| t.deinit();
        if (s.error_message) |m| gpa.free(m);
        gpa.free(s.workers);
        gpa.free(s.root_path);
        gpa.destroy(s);
    }

    pub fn isFinished(s: *Scan) bool {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return s.state != .scanning;
    }

    /// Cancels the scan and frees its tree at once.
    pub fn cancel(s: *Scan) void {
        s.cancel_flag.store(true, .release);
        s.dropTree();
    }

    pub fn dropTree(s: *Scan) void {
        s.lock.lockUncancelable(s.io);
        if (s.tree) |*t| t.deinit();
        s.tree = null;
        s.lock.unlock(s.io);
        compactHeap();
    }

    fn setFailed(s: *Scan, msg: []const u8) void {
        s.error_message = s.gpa.dupe(u8, msg) catch null;
        s.state = .failed;
        s.finished_ms = nowMs(s.io) - s.started_ms;
    }

    /// Starts the workers (the root was checked by the caller).
    pub fn begin(s: *Scan) !void {
        const gpa = s.gpa;
        var arena = try Arena.init(gpa, s.root_path);
        errdefer arena.deinit();
        try s.stack.append(gpa, .{ .node = 0, .path = try gpa.dupe(u8, arena.root_path) });
        s.build = arena;
        const n = workerCount(s.opts.workers);
        s.workers = try gpa.alloc(Worker, n);
        for (s.workers) |*w| w.* = .{ .scan = s };
        s.workers_left.store(n, .release);
        _ = s.live.fetchAdd(n, .release);
        _ = s.refs.fetchAdd(n, .monotonic);
        for (s.workers) |*w| jobs.submit(&w.job);
    }

    /// Fails the scan before any worker runs.
    pub fn failEarly(s: *Scan, msg: []const u8) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.setFailed(msg);
    }

    fn next(s: *Scan) ?WorkItem {
        s.work_lock.lockUncancelable(s.io);
        defer s.work_lock.unlock(s.io);
        while (true) {
            if (s.cancel_flag.load(.acquire)) {
                s.all_done = true;
                s.work_cond.broadcast(s.io);
                return null;
            }
            if (s.stack.pop()) |it| {
                s.active += 1;
                return it;
            }
            if (s.active == 0 or s.all_done) {
                s.all_done = true;
                s.work_cond.broadcast(s.io);
                return null;
            }
            s.work_cond.waitUncancelable(s.io, &s.work_lock);
        }
    }

    fn work(s: *Scan) void {
        while (s.next()) |item| {
            defer s.gpa.free(item.path);
            s.scanDir(item);
        }
    }

    fn scanDir(s: *Scan, item: WorkItem) void {
        const gpa = s.gpa;
        var names: std.heap.ArenaAllocator = .init(gpa);
        defer names.deinit();
        var entries: std.ArrayList(enumerate.Entry) = .empty;
        const errors = enumerate.readDir(gpa, s.io, names.allocator(), item.path, .{
            .include_hidden = s.opts.include_hidden,
            .apparent_size = s.opts.apparent_size,
        }, &s.cancel_flag, &entries);
        if (errors > 0) _ = s.skipped.fetchAdd(errors, .monotonic);

        var subdirs: std.ArrayList(WorkItem) = .empty;
        defer {
            for (subdirs.items) |d| gpa.free(d.path);
            subdirs.deinit(gpa);
        }
        if (!s.cancel_flag.load(.acquire)) {
            s.build_lock.lockUncancelable(s.io);
            for (entries.items) |e| {
                const id = s.build.?.addNode(item.node, e.name, e.is_dir, e.size, e.category, e.modified_secs) catch {
                    _ = s.skipped.fetchAdd(1, .monotonic);
                    continue;
                };
                if (e.is_dir) {
                    _ = s.dirs.fetchAdd(1, .monotonic);
                    const child = joinPath(gpa, item.path, e.name) catch continue;
                    subdirs.append(gpa, .{ .node = @intCast(id), .path = child }) catch gpa.free(child);
                } else {
                    _ = s.files.fetchAdd(1, .monotonic);
                    _ = s.bytes.fetchAdd(e.size, .monotonic);
                }
            }
            s.build_lock.unlock(s.io);
        }

        s.work_lock.lockUncancelable(s.io);
        defer s.work_lock.unlock(s.io);
        s.active -= 1;
        if (!s.all_done and !s.cancel_flag.load(.acquire)) {
            for (subdirs.items) |d| s.stack.append(gpa, d) catch gpa.free(d.path);
            subdirs.clearRetainingCapacity(); // pushed ones now belong to the stack
        }
        s.work_cond.broadcast(s.io);
    }

    fn finish(s: *Scan) void {
        var final: ?Arena = null;
        if (s.build) |b| {
            final = b;
            s.build = null;
        }
        const cancelled = s.cancel_flag.load(.acquire);
        if (!cancelled) if (final) |*f| f.finalize() catch {
            f.deinit();
            final = null;
        };
        s.lock.lockUncancelable(s.io);
        if (cancelled or final == null) {
            if (final) |*f| f.deinit();
            s.state = if (cancelled) .cancelled else .failed;
            if (!cancelled) s.setFailed("Out of memory while building the tree.");
        } else if (s.cancel_flag.load(.acquire)) {
            final.?.deinit();
            s.state = .cancelled;
        } else {
            s.tree = final;
            s.state = .done;
        }
        if (s.finished_ms == null) s.finished_ms = nowMs(s.io) - s.started_ms;
        s.lock.unlock(s.io);
        s.touch();
        compactHeap();
    }
};

fn joinPath(gpa: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (dir.len > 0 and (dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\')) return std.fmt.allocPrint(gpa, "{s}{s}", .{ dir, name });
    return std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ dir, arena_mod.sep, name });
}
