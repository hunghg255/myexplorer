//! Background recursive folder sizes (VeloFiles' folder_size.rs): each
//! requested folder's bytes and file count, symlinks and junctions
//! skipped; finished folders are drained by each poll.
const std = @import("std");
const types = @import("types.zig");
const paths = @import("paths.zig");
const jobs = @import("../jobs.zig");
const registry = @import("registry.zig");

const Io = std.Io;
const is_windows = @import("builtin").os.tag == .windows;
const Allocator = std.mem.Allocator;
pub const JobId = registry.JobId;

pub const Totals = struct { bytes: u64 = 0, file_count: u64 = 0, folder_count: u64 = 0 };

/// Walks the tree at `root` (not following links). Null when cancelled.
pub fn walk(gpa: Allocator, io: Io, root: []const u8, cancel: ?*const std.atomic.Value(bool)) !?Totals {
    var totals: Totals = .{};
    const st = Io.Dir.cwd().statFile(io, root, .{ .follow_symlinks = false }) catch return totals;
    if (st.kind != .directory) return totals;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(a, root);
    var inspected: u32 = 0;
    while (stack.pop()) |current| {
        if (cancel) |c| if (c.load(.acquire)) return null;
        var dir = Io.Dir.cwd().openDir(io, current, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            inspected +%= 1;
            if (inspected & 63 == 0) if (cancel) |c| if (c.load(.acquire)) return null;
            // Windows reports every reparse point (cloud files too) as a
            // link here; the stat below tells real links apart.
            if (e.kind == .sym_link and !is_windows) continue;
            const est = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
            switch (est.kind) {
                .sym_link => {},
                .directory => {
                    totals.folder_count += 1;
                    try stack.append(a, try paths.join(a, current, e.name));
                },
                else => {
                    totals.file_count += 1;
                    totals.bytes +|= est.size;
                },
            }
        }
    }
    return totals;
}

const Job = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    io: Io,
    refs: std.atomic.Value(u32) = .init(2),
    arena: std.heap.ArenaAllocator,
    paths: []const []const u8,

    lock: Io.Mutex = .init,
    finished: bool = false,
    cancelled: bool = false,
    completed_folders: u64 = 0,
    ready: std.ArrayList(types.FolderSize) = .empty,

    pub fn unref(j: *Job) void {
        if (j.refs.fetchSub(1, .acq_rel) != 1) return;
        j.ready.deinit(j.gpa);
        j.arena.deinit();
        j.gpa.destroy(j);
    }

    fn end(j: *Job, was_cancelled: bool) void {
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.finished = true;
        j.cancelled = was_cancelled;
    }

    fn run(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        for (j.paths) |p| {
            if (j.job.cancelled()) return j.end(true);
            const totals = (walk(j.gpa, j.io, p, &j.job.cancel_flag) catch Totals{}) orelse return j.end(true);
            j.lock.lockUncancelable(j.io);
            defer j.lock.unlock(j.io);
            j.ready.append(j.gpa, .{ .path = p, .bytes = totals.bytes, .file_count = totals.file_count }) catch {};
            j.completed_folders += 1;
        }
        j.end(false);
    }

    fn done(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        j.unref();
    }
};

pub const FolderSizes = struct {
    reg: registry.Registry(Job),

    pub fn init(gpa: Allocator, io: Io) FolderSizes {
        return .{ .reg = .init(gpa, io) };
    }

    pub fn deinit(f: *FolderSizes) void {
        f.cancelAll();
        f.reg.deinit();
    }

    /// Starts measuring `folders` on a worker (an empty list is done at once).
    pub fn start(f: *FolderSizes, folders: []const []const u8) !JobId {
        const gpa = f.reg.gpa;
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .gpa = gpa, .io = f.reg.io, .arena = .init(gpa), .paths = &.{} };
        errdefer j.arena.deinit();
        const a = j.arena.allocator();
        const owned = try a.alloc([]const u8, folders.len);
        for (folders, owned) |p, *o| o.* = try a.dupe(u8, p);
        j.paths = owned;
        if (owned.len == 0) {
            j.finished = true;
            j.refs.store(1, .monotonic);
            return f.reg.add(j);
        }
        const id = try f.reg.add(j);
        jobs.submit(&j.job);
        return id;
    }

    /// A snapshot of job `id`; `newly_completed` (in `arena`) holds the
    /// folders finished since the previous poll. Null once released.
    pub fn poll(f: *FolderSizes, id: JobId, arena: Allocator) !?types.FolderSizeProgress {
        const j = f.reg.acquire(id) orelse return null;
        defer j.unref();
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        const fresh = try arena.alloc(types.FolderSize, j.ready.items.len);
        for (j.ready.items, fresh) |r, *o| o.* = .{ .path = try arena.dupe(u8, r.path), .bytes = r.bytes, .file_count = r.file_count };
        j.ready.clearRetainingCapacity();
        return .{
            .done = j.finished,
            .cancelled = j.cancelled,
            .total_folders = j.paths.len,
            .completed_folders = j.completed_folders,
            .newly_completed = fresh,
        };
    }

    pub fn cancel(f: *FolderSizes, id: JobId) void {
        const j = f.reg.acquire(id) orelse return;
        defer j.unref();
        j.job.cancel();
    }

    pub fn release(f: *FolderSizes, id: JobId) void {
        const j = f.reg.remove(id) orelse return;
        j.job.cancel();
        j.unref();
    }

    pub fn cancelAll(f: *FolderSizes) void {
        const all = f.reg.drain() catch return;
        defer f.reg.gpa.free(all);
        for (all) |j| {
            j.job.cancel();
            j.unref();
        }
    }
};
