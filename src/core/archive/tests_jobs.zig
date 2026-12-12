//! Background compress/extract jobs: completion, failure messages, cancel.
const std = @import("std");
const fs = @import("../fs/fs.zig");
const archive = @import("archive.zig");
const testutil = @import("testutil.zig");

const gpa = testutil.gpa;
const io = testutil.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Wait = struct {
    svc: *archive.Archives,
    id: archive.JobId,
    fn finished(w: Wait) bool {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const p = (w.svc.poll(w.id, arena.allocator()) catch return false) orelse return true;
        return p.state != .running;
    }
};

fn snapshot(svc: *archive.Archives, id: archive.JobId, arena: std.mem.Allocator) !fs.types.ArchiveProgress {
    try testutil.waitFor(Wait{ .svc = svc, .id = id }, Wait.finished);
    return (try svc.poll(id, arena)).?;
}

test "jobs: compress then extract, and a failure" {
    testutil.startJobs();
    defer testutil.stopJobs();
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try t.write("src/a.txt", "alpha");
    try t.write("src/b/c.txt", "gamma");
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const cid = try svc.startCompress(&.{t.path("src")}, t.root, null, .zip, "pw", .{});
    const cp = try snapshot(&svc, cid, a);
    try expectEqual(fs.types.JobState.done, cp.state);
    try expectEqual(fs.types.ArchiveJobKind.compress, cp.kind);
    try expectEqual(@as(u64, 2), cp.total_items);
    try expectEqual(@as(u64, 10), cp.processed_bytes);
    svc.release(cid);

    const xid = try svc.startExtract(cp.output_path.?, t.root, true, "pw", .{});
    const xp = try snapshot(&svc, xid, a);
    try expectEqual(fs.types.JobState.done, xp.state);
    try expect(std.mem.endsWith(u8, xp.output_path.?, "src (2)"));
    try std.testing.expectEqualStrings("gamma", try t.read("src (2)/src/b/c.txt"));
    svc.release(xid);

    const bad = try svc.startExtract(cp.output_path.?, t.root, true, "wrong", .{});
    const bp = try snapshot(&svc, bad, a);
    try expectEqual(fs.types.JobState.failed, bp.state);
    try expect(std.mem.startsWith(u8, bp.error_message.?, fs.types.archive_invalid_password));
    try expect(!t.exists("src (3)"));
    svc.release(bad);
    try expect((try svc.poll(bad, a)) == null);
}

test "jobs: cancel removes partial output" {
    testutil.startJobs();
    defer testutil.stopJobs();
    var t = try testutil.Tmp.init();
    defer t.deinit();
    const big = try testutil.gen(t.a(), 4 << 20);
    try t.write("src/big.bin", big);
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const made = try svc.compress(&.{t.path("src")}, t.root, null, .tar, null);
    defer gpa.free(made);

    const slow: archive.JobOptions = .{ .throttle_ns = 20 * std.time.ns_per_ms };
    const cid = try svc.startCompress(&.{t.path("src")}, t.root, "slow", .tar_gz, null, slow);
    io.sleep(.fromMilliseconds(30), .awake) catch {};
    svc.cancel(cid);
    const cp = try snapshot(&svc, cid, a);
    try expectEqual(fs.types.JobState.cancelled, cp.state);
    try expect(cp.error_message == null);
    try expect(!t.exists("slow.tar.gz"));

    try t.mkdir("dest");
    const xid = try svc.startExtract(made, t.path("dest"), true, null, slow);
    io.sleep(.fromMilliseconds(30), .awake) catch {};
    svc.cancel(xid);
    const xp = try snapshot(&svc, xid, a);
    try expectEqual(fs.types.JobState.cancelled, xp.state);
    try expect(!t.exists("dest/src"));
    svc.cancelAll();
}
