//! Recycle jobs (VeloFiles' trash.rs job registry): one thread per job,
//! polled for progress; cancel, release and cancel-all as in Rust.
//!
//!     const id = try trash_job.start(paths);
//!     if (trash_job.poll(arena, id)) |p| ... // TrashJobProgress in arena
//!     trash_job.release(id);
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const tasks = @import("tasks.zig");
const recycle_win = @import("recycle_win.zig");
const trash_list = @import("trash_list.zig");
const fs = @import("../fs/fs.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;
const gpa = std.heap.page_allocator;

const Job = struct {
    id: u32,
    total_items: u32,
    arena: std.heap.ArenaAllocator,
    paths: []const []const u8,
    progress: recycle_win.Progress = .{},
    refs: std.atomic.Value(u32) = .init(2),
    /// Guards `name`, `state` and `err`.
    mutex: Io.Mutex = .init,
    name: std.ArrayList(u8) = .empty,
    state: types.TrashJobState = .running,
    err: ?[]u8 = null,

    fn setName(j: *Job, utf8: []const u8) void {
        tasks.lock(&j.mutex);
        defer tasks.unlock(&j.mutex);
        j.name.clearRetainingCapacity();
        j.name.appendSlice(gpa, utf8) catch {};
    }

    fn finish(j: *Job, state: types.TrashJobState, msg: ?[]const u8) void {
        tasks.lock(&j.mutex);
        defer tasks.unlock(&j.mutex);
        j.state = state;
        if (msg) |m| j.err = gpa.dupe(u8, m) catch null;
    }

    fn unref(j: *Job) void {
        if (j.refs.fetchSub(1, .acq_rel) != 1) return;
        j.name.deinit(gpa);
        if (j.err) |e| gpa.free(e);
        j.arena.deinit();
        gpa.destroy(j);
    }
};

var mutex: Io.Mutex = .init;
var jobs: std.AutoHashMapUnmanaged(u32, *Job) = .empty;
var next_id: std.atomic.Value(u32) = .init(1);

/// Starts recycling `paths` on a new thread; returns the job id.
pub fn start(io: Io, paths: []const []const u8) !u32 {
    const j = try gpa.create(Job);
    j.* = .{ .id = next_id.fetchAdd(1, .monotonic), .total_items = @intCast(paths.len), .arena = .init(gpa), .paths = &.{} };
    errdefer {
        j.arena.deinit();
        gpa.destroy(j);
    }
    j.paths = try tasks.dupeStrings(j.arena.allocator(), paths);
    if (paths.len > 0) try j.name.appendSlice(gpa, std.fs.path.basename(paths[0]));
    {
        tasks.lock(&mutex);
        defer tasks.unlock(&mutex);
        try jobs.put(gpa, j.id, j);
    }
    const t = std.Thread.spawn(.{}, run, .{ j, io }) catch |err| {
        tasks.lock(&mutex);
        _ = jobs.remove(j.id);
        tasks.unlock(&mutex);
        j.name.deinit(gpa);
        return err;
    };
    t.detach();
    return j.id;
}

fn onName(ctx: ?*anyopaque, name: []const u16) void {
    const j: *Job = @ptrCast(@alignCast(ctx.?));
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const s = std.unicode.wtf16LeToWtf8Alloc(fba.allocator(), name) catch return;
    j.setName(s);
}

fn run(j: *Job, io: Io) void {
    defer j.unref();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var existing: std.ArrayList([]const u8) = .empty;
    for (j.paths) |p| {
        _ = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        existing.append(a, p) catch return j.finish(.@"error", "Out of memory.");
    }
    if (existing.items.len == 0) return j.finish(.done, null);
    if (is_windows) {
        j.progress.on_name = onName;
        j.progress.name_ctx = j;
        switch (recycle_win.recycle(a, io, existing.items, &j.progress)) {
            .done => j.finish(.done, null),
            .cancelled => j.finish(.cancelled, null),
            .err => |m| j.finish(.@"error", m),
        }
        return;
    }
    const dir = trash_list.posixTrashDir(a, io) catch return j.finish(.@"error", "Out of memory.");
    Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        const m = a.print("Could not access Trash directory: {s}", .{@errorName(err)}) catch "Could not access Trash directory.";
        return j.finish(.@"error", m);
    };
    for (existing.items) |p| {
        if (j.progress.cancel.load(.monotonic)) return j.finish(.cancelled, null);
        const name = std.fs.path.basename(p);
        if (name.len == 0) continue;
        j.setName(name);
        const dst = fs.joinPath(a, dir, name) catch return j.finish(.@"error", "Out of memory.");
        Io.Dir.rename(.cwd(), p, .cwd(), dst, io) catch |err| {
            const m = a.print("Could not move “{s}” to Trash: {s}", .{ p, @errorName(err) }) catch "Could not move to Trash.";
            return j.finish(.@"error", m);
        };
        _ = j.progress.processed_items.fetchAdd(1, .monotonic);
    }
    j.finish(.done, null);
}

/// A snapshot of a job, in `arena`; null for an unknown or released job.
pub fn poll(arena: Allocator, id: u32) !?types.TrashJobProgress {
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    const j = jobs.get(id) orelse return null;
    tasks.lock(&j.mutex);
    defer tasks.unlock(&j.mutex);
    return .{
        .job_id = j.id,
        .state = j.state,
        .total_items = j.total_items,
        .processed_items = j.progress.processed_items.load(.monotonic),
        .total_bytes = j.progress.total_bytes.load(.monotonic),
        .processed_bytes = j.progress.processed_bytes.load(.monotonic),
        .current_name = try arena.dupe(u8, j.name.items),
        .@"error" = if (j.err) |e| try arena.dupe(u8, e) else null,
    };
}

pub fn cancel(id: u32) void {
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    if (jobs.get(id)) |j| j.progress.cancel.store(true, .monotonic);
}

/// Forgets a job (cancelling it if still running).
pub fn release(id: u32) void {
    tasks.lock(&mutex);
    const j = if (jobs.fetchRemove(id)) |kv| kv.value else null;
    tasks.unlock(&mutex);
    if (j) |job| {
        job.progress.cancel.store(true, .monotonic);
        job.unref();
    }
}

pub fn cancelAll() void {
    tasks.lock(&mutex);
    var list: std.ArrayList(*Job) = .empty;
    defer list.deinit(gpa);
    var it = jobs.valueIterator();
    while (it.next()) |j| list.append(gpa, j.*) catch {
        j.*.progress.cancel.store(true, .monotonic);
    };
    jobs.clearRetainingCapacity();
    tasks.unlock(&mutex);
    for (list.items) |j| {
        j.progress.cancel.store(true, .monotonic);
        j.unref();
    }
}

/// Recycles existing `paths` synchronously; returns how many there were.
pub fn trashEntries(a: Allocator, io: Io, paths: []const []const u8) !types.Result(u32) {
    var existing: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        _ = Io.Dir.cwd().statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        try existing.append(a, p);
    }
    if (existing.items.len == 0) return .{ .ok = 0 };
    const count: u32 = @intCast(existing.items.len);
    if (is_windows) {
        var progress: recycle_win.Progress = .{};
        return switch (recycle_win.recycle(a, io, existing.items, &progress)) {
            .done => .{ .ok = count },
            .cancelled => .{ .err = "Recycle Bin operation cancelled." },
            .err => |m| .{ .err = m },
        };
    }
    const dir = try trash_list.posixTrashDir(a, io);
    Io.Dir.cwd().createDirPath(io, dir) catch |err|
        return .{ .err = try a.print("Could not access Trash directory: {s}", .{@errorName(err)}) };
    for (existing.items) |p| {
        const name = std.fs.path.basename(p);
        if (name.len == 0) return .{ .err = try a.print("Invalid path: {s}", .{p}) };
        Io.Dir.rename(.cwd(), p, .cwd(), try fs.joinPath(a, dir, name), io) catch |err|
            return .{ .err = try a.print("Could not move “{s}” to Trash: {s}", .{ p, @errorName(err) }) };
    }
    return .{ .ok = count };
}

test "a job over missing paths finishes and releases" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    const id = try start(io, &.{"/definitely/missing/myexplorer-trash-test"});
    var p: types.TrashJobProgress = undefined;
    var tries: u32 = 0;
    while (tries < 500) : (tries += 1) {
        p = (try poll(arena.allocator(), id)).?;
        if (p.state != .running) break;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    try std.testing.expectEqual(types.TrashJobState.done, p.state);
    try std.testing.expectEqual(@as(u32, 1), p.total_items);
    try std.testing.expectEqualStrings("myexplorer-trash-test", p.current_name);
    release(id);
    try std.testing.expect((try poll(arena.allocator(), id)) == null);
    cancel(id);
    cancelAll();
    const r = try trashEntries(arena.allocator(), io, &.{"/definitely/missing"});
    try std.testing.expectEqual(@as(u32, 0), r.ok);
}
