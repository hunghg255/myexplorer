//! Async variants of core/shell calls on core/jobs workers: the work
//! runs on a worker with its own arena; `done(ctx, result)` runs on the
//! main thread, then the arena (and the result in it) is freed.
//!
//!     try tasks.spawn([]DriveInfo, gpa, drives.list, .{}, ctx, onDrives);
//!     // work: fn (arena: Allocator, args...) anyerror!T
const std = @import("std");
const jobs = @import("../jobs.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// The shared lock `Io`: futexes are the system's, any `Io` waits on them.
pub fn lockIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn lock(m: *std.Io.Mutex) void {
    m.lockUncancelable(lockIo());
}

pub fn unlock(m: *std.Io.Mutex) void {
    m.unlock(lockIo());
}

/// Runs `work(arena, args...)` on a worker and hands its result to `done`.
pub fn spawn(
    comptime T: type,
    gpa: Allocator,
    comptime work: anytype,
    args: anytype,
    ctx: ?*anyopaque,
    done: types.Done(T),
) !void {
    const Args = @TypeOf(args);
    const Task = struct {
        job: jobs.Job = .{ .run = run, .done = finish },
        gpa: Allocator,
        arena: std.heap.ArenaAllocator,
        args: Args,
        ctx: ?*anyopaque,
        done: types.Done(T),
        result: anyerror!T = error.Cancelled,

        fn run(j: *jobs.Job) void {
            const t: *@This() = @fieldParentPtr("job", j);
            if (j.cancelled()) return;
            t.result = @call(.auto, work, .{t.arena.allocator()} ++ t.args);
        }

        fn finish(j: *jobs.Job) void {
            const t: *@This() = @fieldParentPtr("job", j);
            t.done(t.ctx, t.result);
            t.arena.deinit();
            t.gpa.destroy(t);
        }
    };
    const t = try gpa.create(Task);
    t.* = .{ .gpa = gpa, .arena = .init(gpa), .args = args, .ctx = ctx, .done = done };
    errdefer {
        t.arena.deinit();
        gpa.destroy(t);
    }
    // Strings and string lists are the caller's: the worker gets copies.
    const a = t.arena.allocator();
    inline for (@typeInfo(Args).@"struct".field_types, 0..) |FT, i| {
        if (FT == []const u8) t.args[i] = try a.dupe(u8, args[i]);
        if (FT == []const []const u8) t.args[i] = try dupeStrings(a, args[i]);
        if (FT == []const types.SystemIconRequest) {
            const list = try a.alloc(types.SystemIconRequest, args[i].len);
            for (args[i], list) |r, *o| o.* = .{ .key = try a.dupe(u8, r.key), .path = try a.dupe(u8, r.path), .is_dir = r.is_dir, .extension = try a.dupe(u8, r.extension) };
            t.args[i] = list;
        }
    }
    jobs.submit(&t.job);
}

pub fn dupeStrings(a: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |s, *o| o.* = try a.dupe(u8, s);
    return out;
}

test "spawn runs the work and hands the result over" {
    const S = struct {
        var got: u32 = 0;
        fn work(arena: Allocator, a: u32, b: u32) anyerror!u32 {
            const x = try arena.create(u32);
            x.* = a + b;
            return x.*;
        }
        fn done(_: ?*anyopaque, r: anyerror!u32) void {
            got = r catch 0;
        }
    };
    try spawn(u32, std.testing.allocator, S.work, .{ @as(u32, 2), @as(u32, 3) }, null, S.done);
    try std.testing.expectEqual(@as(u32, 5), S.got);
}
