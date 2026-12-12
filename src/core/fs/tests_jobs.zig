//! Tests: transfer jobs (policies, pause, resume, cancel), delete jobs,
//! folder-size jobs. They run on real workers (`startJobs`).
const std = @import("std");
const fs = @import("fs.zig");
const u = @import("testutil.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn finished(s: fs.JobState) bool {
    return s == .done or s == .cancelled or s == .failed;
}

const TransferWait = struct {
    t: *fs.Transfers,
    id: fs.JobId,
    arena: std.mem.Allocator,
    last: ?fs.TransferProgress = null,

    fn done(w: *TransferWait) bool {
        w.last = (w.t.poll(w.id, w.arena) catch return false) orelse return true;
        return finished(w.last.?.state);
    }

    fn moving(w: *TransferWait) bool {
        w.last = (w.t.poll(w.id, w.arena) catch return false) orelse return true;
        return w.last.?.transferred_bytes > 0 or finished(w.last.?.state);
    }
};

fn bytes(t: *u.Tmp, sub: []const u8, len: usize) !void {
    const data = try t.a().alloc(u8, len);
    for (data, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
    try t.write(sub, data);
}

test "transfer job streams progress and applies policies" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.mkdir("dst");
    try bytes(&t, "src/big.bin", 600 * 1024);
    try t.write("src/skip.txt", "incoming");
    try t.write("dst/skip.txt", "existing");
    try t.write("src/keep.txt", "new");
    try t.write("dst/keep.txt", "old");
    try t.write("src/over.txt", "fresh");
    try t.write("dst/over.txt", "stale");
    try t.write("src/folder/x.txt", "xx");

    var transfers: fs.Transfers = .init(u.gpa, u.io);
    defer transfers.deinit();
    const items = [_]fs.TransferPlanItem{
        .{ .source = t.path("src/big.bin"), .policy = .keep_both },
        .{ .source = t.path("src/skip.txt"), .policy = .skip },
        .{ .source = t.path("src/keep.txt"), .policy = .keep_both },
        .{ .source = t.path("src/over.txt"), .policy = .overwrite },
        .{ .source = t.path("src/folder"), .policy = .overwrite },
    };
    const id = try transfers.start(&items, t.path("dst"), .copy, .{});
    var w: TransferWait = .{ .t = &transfers, .id = id, .arena = t.a() };
    try u.waitFor(&w, TransferWait.done);
    const p = w.last.?;
    try expectEqual(fs.JobState.done, p.state);
    try expectEqual(@as(u64, 5), p.total_items);
    try expectEqual(@as(u64, 5), p.processed_items);
    try expectEqual(@as(u32, 1), p.skipped_count);
    try expectEqual(@as(u64, 600 * 1024 + 3 + 5 + 2), p.total_bytes);
    try expectEqual(p.total_bytes, p.transferred_bytes);
    try expectEqual(@as(usize, 4), p.completed.len);
    try expectEqualStrings(t.path("dst/keep - Copy.txt"), p.completed[1].to);
    try expectEqual(@as(usize, 1), p.overwritten_destinations.len);
    try expectEqualStrings(t.path("dst/over.txt"), p.overwritten_destinations[0]);
    try expect(p.error_message == null);
    try expectEqualStrings("existing", try t.read("dst/skip.txt"));
    try expectEqualStrings("fresh", try t.read("dst/over.txt"));
    try expectEqualStrings("xx", try t.read("dst/folder/x.txt"));
    try expectEqual(@as(usize, 600 * 1024), (try t.read("dst/big.bin")).len);

    transfers.release(id);
    try expect((try transfers.poll(id, t.a())) == null);
}

test "transfer job moves, and reports errors with the source" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.mkdir("dst");
    try t.write("a.txt", "a");
    var transfers: fs.Transfers = .init(u.gpa, u.io);
    defer transfers.deinit();
    const items = [_]fs.TransferPlanItem{
        .{ .source = t.path("a.txt"), .policy = .keep_both },
        .{ .source = t.path("missing.txt"), .policy = .keep_both },
    };
    const id = try transfers.start(&items, t.path("dst"), .move, .{});
    var w: TransferWait = .{ .t = &transfers, .id = id, .arena = t.a() };
    try u.waitFor(&w, TransferWait.done);
    try expectEqual(fs.JobState.failed, w.last.?.state);
    try expect(std.mem.indexOf(u8, w.last.?.error_message.?, "missing.txt") != null);
    try expectEqual(@as(usize, 1), w.last.?.completed.len);
    try expect(t.exists("dst/a.txt"));
    try expect(!t.exists("a.txt"));
    try std.testing.expectError(error.DestinationNotDirectory, transfers.start(&items, t.path("nope"), .copy, .{}));
}

test "transfer job pauses, resumes, and cancels while paused" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.mkdir("dst");
    try bytes(&t, "one.bin", 300 * 1024);
    var transfers: fs.Transfers = .init(u.gpa, u.io);
    defer transfers.deinit();
    const items = [_]fs.TransferPlanItem{.{ .source = t.path("one.bin"), .policy = .keep_both }};

    const id = try transfers.start(&items, t.path("dst"), .copy, .{ .start_paused = true });
    try u.io.sleep(.fromMilliseconds(30), .awake);
    const p = (try transfers.poll(id, t.a())).?;
    try expectEqual(fs.JobState.paused, p.state);
    try expectEqual(@as(u64, 0), p.transferred_bytes);
    try expect(!t.exists("dst/one.bin"));
    transfers.@"resume"(id);
    var w: TransferWait = .{ .t = &transfers, .id = id, .arena = t.a() };
    try u.waitFor(&w, TransferWait.done);
    try expectEqual(fs.JobState.done, w.last.?.state);
    try expect(t.exists("dst/one.bin"));

    const id2 = try transfers.start(&items, t.path("dst"), .copy, .{ .start_paused = true });
    transfers.cancel(id2);
    var w2: TransferWait = .{ .t = &transfers, .id = id2, .arena = t.a() };
    try u.waitFor(&w2, TransferWait.done);
    try expectEqual(fs.JobState.cancelled, w2.last.?.state);
    try expect(!t.exists("dst/one - Copy.bin"));
}

test "cancelling mid-copy removes the partial file and restores the overwritten one" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try bytes(&t, "src/data.bin", 2 * 1024 * 1024);
    try t.write("dst/data.bin", "keep me");
    var transfers: fs.Transfers = .init(u.gpa, u.io);
    defer transfers.deinit();
    const items = [_]fs.TransferPlanItem{.{ .source = t.path("src/data.bin"), .policy = .overwrite }};
    const id = try transfers.start(&items, t.path("dst"), .copy, .{ .throttle_ns = 20 * std.time.ns_per_ms });
    var w: TransferWait = .{ .t = &transfers, .id = id, .arena = t.a() };
    try u.waitFor(&w, TransferWait.moving);
    transfers.pause(id);
    const paused = (try transfers.poll(id, t.a())).?;
    try expectEqual(fs.JobState.paused, paused.state);
    try expect(paused.transferred_bytes < paused.total_bytes);
    transfers.cancel(id);
    try u.waitFor(&w, TransferWait.done);
    try expectEqual(fs.JobState.cancelled, w.last.?.state);
    try expectEqualStrings("keep me", try t.read("dst/data.bin"));
    var l = try fs.listDir(u.gpa, u.io, t.path("dst"), true);
    defer l.deinit();
    try expectEqual(@as(usize, 1), l.entries.len);
}

fn makeReadonly(path: []const u8) !void {
    if (@import("builtin").os.tag == .windows) {
        _ = @import("win.zig").setAttributes(u.gpa, path, 0x1);
    } else {
        try std.Io.Dir.cwd().setFilePermissions(u.io, path, std.Io.File.Permissions.default_file.setReadOnly(true), .{});
    }
}

const DeleteWait = struct {
    d: *fs.Deletes,
    id: fs.JobId,
    arena: std.mem.Allocator,
    last: ?fs.DeleteProgress = null,
    fn done(w: *DeleteWait) bool {
        w.last = (w.d.poll(w.id, w.arena) catch return false) orelse return true;
        return finished(w.last.?.state);
    }
};

test "delete job removes nested trees with progress" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("victim/a.txt", "aaaa");
    try t.write("victim/sub/b.txt", "bb");
    try t.write("victim/sub/deeper/c.txt", "c");
    try t.write("loose.txt", "12345");
    try makeReadonly(t.path("victim/sub/b.txt"));
    var deletes: fs.Deletes = .init(u.gpa, u.io, null);
    defer deletes.deinit();
    const id = try deletes.start(&.{ t.path("victim"), t.path("loose.txt"), t.path("ghost") });
    var w: DeleteWait = .{ .d = &deletes, .id = id, .arena = t.a() };
    try u.waitFor(&w, DeleteWait.done);
    const p = w.last.?;
    try expectEqual(fs.JobState.done, p.state);
    // victim, sub, deeper + 3 files + loose.txt
    try expectEqual(@as(u64, 7), p.total_items);
    try expectEqual(@as(u64, 7), p.processed_items);
    try expectEqual(@as(u64, 12), p.total_bytes);
    try expectEqual(@as(u64, 12), p.deleted_bytes);
    try expectEqual(@as(usize, 3), p.removed_top_level.len);
    try expectEqualStrings("", p.current_name);
    try expect(!t.exists("victim"));
    try expect(!t.exists("loose.txt"));
    deletes.release(id);
    try expect((try deletes.poll(id, t.a())) == null);
}

const SizeWait = struct {
    f: *fs.FolderSizes,
    id: fs.JobId,
    arena: std.mem.Allocator,
    got: std.ArrayList(fs.FolderSize) = .empty,
    last: ?fs.FolderSizeProgress = null,
    fn done(w: *SizeWait) bool {
        w.last = (w.f.poll(w.id, w.arena) catch return false) orelse return true;
        w.got.appendSlice(w.arena, w.last.?.newly_completed) catch return false;
        return w.last.?.done;
    }
};

test "folder size job computes nested sizes, drains results, and cancels" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("one/a.bin", "12345");
    try t.write("one/sub/b.bin", "123");
    try t.write("two/c.bin", "1");
    try t.mkdir("empty");
    var sizes: fs.FolderSizes = .init(u.gpa, u.io);
    defer sizes.deinit();
    const id = try sizes.start(&.{ t.path("one"), t.path("two"), t.path("empty"), t.path("missing") });
    var w: SizeWait = .{ .f = &sizes, .id = id, .arena = t.a() };
    try u.waitFor(&w, SizeWait.done);
    try expect(!w.last.?.cancelled);
    try expectEqual(@as(u64, 4), w.last.?.total_folders);
    try expectEqual(@as(u64, 4), w.last.?.completed_folders);
    try expectEqual(@as(usize, 4), w.got.items.len);
    try expectEqualStrings(t.path("one"), w.got.items[0].path);
    try expectEqual(@as(u64, 8), w.got.items[0].bytes);
    try expectEqual(@as(u64, 2), w.got.items[0].file_count);
    try expectEqual(@as(u64, 1), w.got.items[1].bytes);
    try expectEqual(@as(u64, 0), w.got.items[2].file_count);
    try expectEqual(@as(u64, 0), w.got.items[3].bytes);
    // Drained: the next poll has nothing new.
    try expectEqual(@as(usize, 0), (try sizes.poll(id, t.a())).?.newly_completed.len);

    const empty_id = try sizes.start(&.{});
    try expect((try sizes.poll(empty_id, t.a())).?.done);

    sizes.cancelAll();
    try expect((try sizes.poll(id, t.a())) == null);
}

test "folder size walk stops when cancelled" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("d/a", "1");
    var flag: std.atomic.Value(bool) = .init(true);
    const walk = @import("folder_size.zig").walk;
    try expect((try walk(u.gpa, u.io, t.path("d"), &flag)) == null);
    flag.store(false, .release);
    try expectEqual(@as(u64, 1), (try walk(u.gpa, u.io, t.path("d"), &flag)).?.file_count);
}
