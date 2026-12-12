//! Background permanent deletes (VeloFiles' delete_job.rs): one scan
//! counts items and bytes and plans the leaves and folders (deepest
//! first), then leaves are removed and folders emptied bottom-up.
//! Symlinks and junctions are removed, never followed; read-only entries
//! are made writable and retried.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const paths = @import("paths.zig");
const jobs = @import("../jobs.zig");
const registry = @import("registry.zig");
const win = @import("win.zig");
const Watcher = @import("watch.zig").Watcher;
const message = @import("errors.zig").message;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
pub const JobId = registry.JobId;

const name_throttle_ns = 40 * std.time.ns_per_ms;

const Leaf = struct { path: []const u8, dir_link: bool, bytes: u64 };
const Plan = struct { leaves: std.ArrayList(Leaf) = .empty, dirs_post_order: std.ArrayList([]const u8) = .empty };

const Job = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    io: Io,
    refs: std.atomic.Value(u32) = .init(2),
    arena: std.heap.ArenaAllocator,
    paths: []const []const u8,
    watcher: ?*Watcher,
    total_items: std.atomic.Value(u64) = .init(0),
    processed_items: std.atomic.Value(u64) = .init(0),
    total_bytes: std.atomic.Value(u64) = .init(0),
    deleted_bytes: std.atomic.Value(u64) = .init(0),
    last_name_ns: i64 = 0,

    lock: Io.Mutex = .init,
    state: types.JobState = .running,
    current_name: []const u8 = "",
    removed_top_level: std.ArrayList([]const u8) = .empty,
    error_message: ?[]u8 = null,

    pub fn unref(j: *Job) void {
        if (j.refs.fetchSub(1, .acq_rel) != 1) return;
        j.removed_top_level.deinit(j.gpa);
        if (j.error_message) |m| j.gpa.free(m);
        j.arena.deinit();
        j.gpa.destroy(j);
    }

    fn cancelled(j: *Job) bool {
        return j.job.cancelled();
    }

    fn finish(j: *Job, err: anyerror, verb: []const u8, path: []const u8) void {
        const msg = if (err == error.Cancelled) null else j.gpa.print("Could not {s} “{s}”: {s}", .{ verb, path, message(err) }) catch null;
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.state = if (err == error.Cancelled) .cancelled else .failed;
        j.error_message = msg;
    }

    fn noteName(j: *Job, path: []const u8) void {
        const now: i64 = @intCast(Io.Timestamp.now(j.io, .awake).nanoseconds);
        if (j.last_name_ns != 0 and now - j.last_name_ns < name_throttle_ns) return;
        j.last_name_ns = now;
        if (!j.lock.tryLock()) return;
        defer j.lock.unlock(j.io);
        j.current_name = paths.baseName(path);
    }

    fn run(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        if (j.watcher) |w| w.unwatchUnder(j.paths);
        // The worker owns the arena now; names shown point into it.
        const a = j.arena.allocator();
        const plans = a.alloc(Plan, j.paths.len) catch |err| return j.finish(err, "delete", "");
        for (j.paths, plans) |p, *plan| {
            plan.* = .{};
            j.scan(a, p, plan) catch |err| {
                j.lock.lockUncancelable(j.io);
                const reported = j.state != .running;
                j.lock.unlock(j.io);
                if (!reported) j.finish(err, "read", p);
                return;
            };
        }
        for (j.paths, plans) |p, *plan| {
            for (plan.leaves.items) |leaf| {
                j.removeLeaf(leaf) catch |err| return j.finish(err, "delete", leaf.path);
            }
            for (plan.dirs_post_order.items) |d| {
                j.removeDir(d) catch |err| return j.finish(err, "delete", d);
            }
            j.lock.lockUncancelable(j.io);
            j.removed_top_level.append(j.gpa, p) catch {};
            j.lock.unlock(j.io);
        }
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        j.state = .done;
        j.current_name = "";
    }

    fn done(jj: *jobs.Job) void {
        const j: *Job = @fieldParentPtr("job", jj);
        j.unref();
    }

    /// Plans `root`; on failure the job is finished with the error.
    fn scan(j: *Job, a: Allocator, root: []const u8, plan: *Plan) !void {
        const cwd = Io.Dir.cwd();
        const st = cwd.statFile(j.io, root, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {
                j.finish(err, "inspect", root);
                return err;
            },
        };
        if (st.kind != .directory) {
            const link = st.kind == .sym_link;
            const bytes = if (link) 0 else st.size;
            _ = j.total_items.fetchAdd(1, .monotonic);
            _ = j.total_bytes.fetchAdd(bytes, .monotonic);
            try plan.leaves.append(a, .{ .path = root, .dir_link = link and isDirLink(j.gpa, root), .bytes = bytes });
            return;
        }
        var stack: std.ArrayList([]const u8) = .empty;
        try stack.append(a, root);
        var pre_order: std.ArrayList([]const u8) = .empty;
        while (stack.pop()) |dir_path| {
            if (j.cancelled()) {
                j.finish(error.Cancelled, "", "");
                return error.Cancelled;
            }
            _ = j.total_items.fetchAdd(1, .monotonic);
            try pre_order.append(a, dir_path);
            j.scanDir(a, dir_path, plan, &stack) catch |err| {
                j.finish(err, "read", dir_path);
                return err;
            };
        }
        std.mem.reverse([]const u8, pre_order.items);
        plan.dirs_post_order = pre_order;
    }

    fn scanDir(j: *Job, a: Allocator, dir_path: []const u8, plan: *Plan, stack: *std.ArrayList([]const u8)) !void {
        var dir = Io.Dir.cwd().openDir(j.io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(j.io);
        var it = dir.iterate();
        while (try it.next(j.io)) |e| {
            if (j.cancelled()) return error.Cancelled;
            const child = try paths.join(a, dir_path, e.name);
            // Windows reports every reparse point (cloud files too) as a
            // link here; a stat tells real links and junctions apart.
            const kind = if (e.kind == .unknown or (is_windows and e.kind == .sym_link)) blk: {
                const st = dir.statFile(j.io, e.name, .{ .follow_symlinks = false }) catch continue;
                break :blk st.kind;
            } else e.kind;
            switch (kind) {
                .sym_link => {
                    _ = j.total_items.fetchAdd(1, .monotonic);
                    try plan.leaves.append(a, .{ .path = child, .dir_link = isDirLink(j.gpa, child), .bytes = 0 });
                },
                .directory => try stack.append(a, child),
                else => {
                    const st = dir.statFile(j.io, e.name, .{ .follow_symlinks = false }) catch continue;
                    _ = j.total_items.fetchAdd(1, .monotonic);
                    _ = j.total_bytes.fetchAdd(st.size, .monotonic);
                    try plan.leaves.append(a, .{ .path = child, .dir_link = false, .bytes = st.size });
                },
            }
        }
    }

    fn removeLeaf(j: *Job, leaf: Leaf) !void {
        if (j.cancelled()) return error.Cancelled;
        j.noteName(leaf.path);
        try j.removeWithRetry(leaf.path, leaf.dir_link);
        _ = j.deleted_bytes.fetchAdd(leaf.bytes, .monotonic);
        _ = j.processed_items.fetchAdd(1, .monotonic);
    }

    fn removeDir(j: *Job, dir_path: []const u8) !void {
        if (j.cancelled()) return error.Cancelled;
        j.noteName(dir_path);
        try j.removeWithRetry(dir_path, true);
        _ = j.processed_items.fetchAdd(1, .monotonic);
    }

    fn removeWithRetry(j: *Job, path: []const u8, as_dir: bool) !void {
        removeOnce(j.io, path, as_dir) catch |err| switch (err) {
            error.FileNotFound => {},
            error.AccessDenied, error.PermissionDenied => {
                clearReadonly(j.gpa, j.io, path);
                removeOnce(j.io, path, as_dir) catch |e2| switch (e2) {
                    error.FileNotFound => {},
                    else => return e2,
                };
            },
            else => return err,
        };
    }
};

fn removeOnce(io: Io, path: []const u8, as_dir: bool) !void {
    if (as_dir) return Io.Dir.cwd().deleteDir(io, path);
    return Io.Dir.cwd().deleteFile(io, path);
}

/// A symlink or junction to a folder (removed with RemoveDirectoryW on Windows).
fn isDirLink(gpa: Allocator, path: []const u8) bool {
    if (!is_windows) return false;
    const a = win.attrs(gpa, path) orelse return false;
    return a.isDir();
}

fn clearReadonly(gpa: Allocator, io: Io, path: []const u8) void {
    if (is_windows) return win.clearReadonly(gpa, path);
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return;
    if (!st.permissions.readOnly()) return;
    Io.Dir.cwd().setFilePermissions(io, path, st.permissions.setReadOnly(false), .{}) catch {};
}

pub const Deletes = struct {
    reg: registry.Registry(Job),
    /// Watchers on folders being deleted are stopped first.
    watcher: ?*Watcher = null,

    pub fn init(gpa: Allocator, io: Io, watcher: ?*Watcher) Deletes {
        return .{ .reg = .init(gpa, io), .watcher = watcher };
    }

    pub fn deinit(d: *Deletes) void {
        d.cancelAll();
        d.reg.deinit();
    }

    /// Starts permanently deleting `path_list` on a worker.
    pub fn start(d: *Deletes, path_list: []const []const u8) !JobId {
        const gpa = d.reg.gpa;
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        j.* = .{ .gpa = gpa, .io = d.reg.io, .arena = .init(gpa), .paths = &.{}, .watcher = d.watcher };
        errdefer j.arena.deinit();
        const a = j.arena.allocator();
        const owned = try a.alloc([]const u8, path_list.len);
        for (path_list, owned) |p, *o| o.* = try a.dupe(u8, p);
        j.paths = owned;
        if (owned.len > 0) j.current_name = paths.baseName(owned[0]);
        const id = try d.reg.add(j);
        jobs.submit(&j.job);
        return id;
    }

    /// A snapshot of job `id`, allocated in `arena`; null once released.
    pub fn poll(d: *Deletes, id: JobId, arena: Allocator) !?types.DeleteProgress {
        const j = d.reg.acquire(id) orelse return null;
        defer j.unref();
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        const removed = try arena.alloc([]const u8, j.removed_top_level.items.len);
        for (j.removed_top_level.items, removed) |p, *o| o.* = try arena.dupe(u8, p);
        return .{
            .state = j.state,
            .total_items = j.total_items.load(.acquire),
            .processed_items = j.processed_items.load(.acquire),
            .total_bytes = j.total_bytes.load(.acquire),
            .deleted_bytes = j.deleted_bytes.load(.acquire),
            .current_name = try arena.dupe(u8, j.current_name),
            .error_message = if (j.error_message) |m| try arena.dupe(u8, m) else null,
            .removed_top_level = removed,
        };
    }

    pub fn cancel(d: *Deletes, id: JobId) void {
        const j = d.reg.acquire(id) orelse return;
        defer j.unref();
        j.job.cancel();
    }

    pub fn release(d: *Deletes, id: JobId) void {
        const j = d.reg.remove(id) orelse return;
        j.job.cancel();
        j.unref();
    }

    pub fn cancelAll(d: *Deletes) void {
        const all = d.reg.drain() catch return;
        defer d.reg.gpa.free(all);
        for (all) |j| {
            j.job.cancel();
            j.unref();
        }
    }
};
