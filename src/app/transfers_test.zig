//! Tests of transfers.zig.
const std = @import("std");
const t = std.testing;
const tr = @import("transfers.zig");

test "clipboard: archive paths skipped, OS clipboard change drops internal, cut paste" {
    var c = tr.Clipboard.init(t.allocator);
    defer c.deinit();
    try t.expectEqual(@as(usize, 0), try c.set(.copy, &.{"archive://C:\\a.zip|x"}));
    try t.expect(!c.hasPasteable());
    try c.setSystemFiles(&.{"D:\\os.txt"});
    try t.expectEqual(@as(usize, 2), try c.set(.cut, &.{ "C:\\a", "archive://C:\\a.zip|x", "C:\\b" }));
    try t.expect(c.isCut("c:\\A"));
    try c.setSystemFiles(&.{"d:\\OS.txt"}); // same list: kept
    try t.expect(c.hasInternal());
    c.afterCutPaste(1);
    try t.expectEqual(@as(usize, 1), c.paths.items.len);
    try t.expectEqualStrings("C:\\b", c.paths.items[0]);
    try c.setSystemFiles(&.{"E:\\new.txt"});
    try t.expect(!c.hasInternal() and c.hasPasteable());
}

test "active transfers per window with orphan fallback" {
    var s = tr.Transfers.init(t.allocator);
    defer s.deinit();
    try s.upsert(.{ .task_key = "transfer:1", .window_id = "main", .job_id = 1, .kind = .copy, .dest_dir = "C:\\b" });
    try s.upsert(.{ .task_key = "transfer:2", .window_id = "win-2", .job_id = 2, .kind = .move, .dest_dir = "C:\\c" });
    try s.upsert(.{ .task_key = "delete:3", .window_id = "win-9", .job_id = 3, .kind = .delete, .dest_dir = "" });
    const mine = try s.forWindow(t.allocator, "main", &.{ "main", "win-2" });
    defer t.allocator.free(mine);
    try t.expectEqual(@as(usize, 2), mine.len);
    try t.expectEqualStrings("delete:3", mine[1].task_key);
    const other = try s.forWindow(t.allocator, "win-2", &.{ "main", "win-2" });
    defer t.allocator.free(other);
    try t.expectEqual(@as(usize, 1), other.len);
    // Cancelling sticks across progress updates.
    try t.expect(s.markCancelling("transfer:2") != null);
    try t.expect(s.markCancelling("transfer:2") == null);
    try s.upsert(.{ .task_key = "transfer:2", .window_id = "win-2", .job_id = 2, .kind = .move, .dest_dir = "C:\\c", .processed_items = 3 });
    try t.expect(s.get("transfer:2").?.cancelling);
    try t.expect(s.togglePause("delete:3") == null);
    try t.expect(s.togglePause("transfer:1").?);
    s.remove("transfer:1");
    try t.expect(s.get("transfer:1") == null);
}

test "taskbar progress aggregation and error flash" {
    var s = tr.Transfers.init(t.allocator);
    defer s.deinit();
    try t.expectEqual(tr.TaskbarState.none, s.taskbar(0).state);
    s.beginTask();
    try t.expectEqual(tr.TaskbarState.indeterminate, s.taskbar(0).state);
    try s.upsert(.{ .task_key = "a", .window_id = "main", .job_id = 1, .kind = .copy, .dest_dir = "", .total_bytes = 100, .transferred_bytes = 150 });
    try s.upsert(.{ .task_key = "b", .window_id = "main", .job_id = 2, .kind = .copy, .dest_dir = "", .total_bytes = 300, .transferred_bytes = 50 });
    try t.expectApproxEqAbs(@as(f32, 0.375), s.taskbar(0).value, 0.001);
    _ = s.togglePause("a");
    _ = s.togglePause("b");
    try t.expectEqual(tr.TaskbarState.paused, s.taskbar(0).state);
    s.remove("a");
    s.remove("b");
    try s.upsert(.{ .task_key = "c", .window_id = "main", .job_id = 3, .kind = .delete, .dest_dir = "", .total_items = 4, .processed_items = 1 });
    try t.expectEqual(@as(f32, 0.25), s.taskbar(0).value);
    s.remove("c");
    s.endTask(true, 1000);
    try t.expectEqual(tr.TaskbarState.@"error", s.taskbar(3000).state);
    try t.expectEqual(tr.TaskbarState.none, s.taskbar(3500).state);
    try t.expect(!s.busy());
}
