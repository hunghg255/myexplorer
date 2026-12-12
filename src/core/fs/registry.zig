//! An id -> job table for background jobs polled by the UI. A job is
//! refcounted: the table holds one reference, its worker another, and
//! `acquire` a third for the length of a poll. `Job` needs `unref()` and
//! `refs: std.atomic.Value(u32)`.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const JobId = u32;

pub fn Registry(comptime Job: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        io: Io,
        mutex: Io.Mutex = .init,
        next_id: JobId = 1,
        map: std.AutoArrayHashMapUnmanaged(JobId, *Job) = .empty,

        pub fn init(gpa: Allocator, io: Io) Self {
            return .{ .gpa = gpa, .io = io };
        }

        /// Drops every job (the caller cancels them first).
        pub fn deinit(r: *Self) void {
            for (r.map.values()) |j| j.unref();
            r.map.deinit(r.gpa);
        }

        /// Stores `job` (taking the table's reference) and returns its id.
        pub fn add(r: *Self, job: *Job) !JobId {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            const id = r.next_id;
            try r.map.put(r.gpa, id, job);
            r.next_id +%= 1;
            if (r.next_id == 0) r.next_id = 1;
            return id;
        }

        /// The job `id` with a reference for the caller (`unref` it), or null.
        pub fn acquire(r: *Self, id: JobId) ?*Job {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            const j = r.map.get(id) orelse return null;
            _ = j.refs.fetchAdd(1, .monotonic);
            return j;
        }

        /// Takes `id` out of the table; the caller owns the table's reference.
        pub fn remove(r: *Self, id: JobId) ?*Job {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            const kv = r.map.fetchSwapRemove(id) orelse return null;
            return kv.value;
        }

        /// Takes every job out; the caller owns the references (free the slice with `gpa`).
        pub fn drain(r: *Self) ![]*Job {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            const out = try r.gpa.dupe(*Job, r.map.values());
            r.map.clearRetainingCapacity();
            return out;
        }

        pub fn count(r: *Self) usize {
            r.mutex.lockUncancelable(r.io);
            defer r.mutex.unlock(r.io);
            return r.map.count();
        }
    };
}

test "registry hands out ids and references" {
    const J = struct {
        refs: std.atomic.Value(u32) = .init(1),
        freed: *bool,
        fn unref(j: *@This()) void {
            if (j.refs.fetchSub(1, .acq_rel) == 1) j.freed.* = true;
        }
    };
    var freed = false;
    var job: J = .{ .freed = &freed };
    var r: Registry(J) = .init(std.testing.allocator, std.testing.io);
    defer r.deinit();
    const id = try r.add(&job);
    try std.testing.expectEqual(@as(JobId, 1), id);
    const got = r.acquire(id).?;
    got.unref();
    try std.testing.expect(!freed);
    try std.testing.expect(r.acquire(99) == null);
    r.remove(id).?.unref();
    try std.testing.expect(freed);
    try std.testing.expectEqual(@as(usize, 0), r.count());
}
