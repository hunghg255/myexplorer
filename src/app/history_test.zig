//! Tests of history.zig.
const std = @import("std");
const t = std.testing;
const history = @import("history.zig");
const FakeBackend = @import("fake_backend.zig").FakeBackend;

test "push caps at 50 and clears redo; labels" {
    var h = history.History.init(t.allocator);
    defer h.deinit();
    for (0..55) |_| try h.push(.copy, &.{.{ .from = "C:\\a\\x", .to = "C:\\b\\x" }});
    try t.expectEqual(@as(usize, 50), h.undo.items.len);
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("Copy \"x\"", h.undoLabel().?.english(&buf));
    try h.push(.rename, &.{ .{ .from = "C:\\a", .to = "C:\\b" }, .{ .from = "C:\\c", .to = "C:\\d" } });
    try t.expectEqual(history.Label.Which.batch_rename, h.undoLabel().?.which);
    try h.push(.rename, &.{.{ .from = "C:\\a\\old.txt", .to = "C:\\a\\new.txt" }});
    try t.expectEqualStrings("Rename \"old.txt\" to \"new.txt\"", h.undoLabel().?.english(&buf));
    try t.expect(h.redoLabel() == null);
}

test "move undo, redo and partial failure keeps the rest" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    for ([_][]const u8{ "C:\\src", "C:\\dst" }) |p| try fake.add(p, true, 0);
    for ([_][]const u8{ "C:\\dst\\1", "C:\\dst\\2", "C:\\dst\\3" }) |p| try fake.add(p, false, 1);
    const b = fake.backendIface();
    var h = history.History.init(t.allocator);
    defer h.deinit();
    try h.push(.move, &.{
        .{ .from = "C:\\src\\1", .to = "C:\\dst\\1" },
        .{ .from = "C:\\src\\2", .to = "C:\\dst\\2" },
        .{ .from = "C:\\src\\3", .to = "C:\\dst\\3" },
    });
    // Block undo of "1" (undo runs 3, 2, 1).
    try fake.add("C:\\src\\1", false, 1);
    var o = (try h.replayBlocking(b, .undo, 7)).?;
    defer o.deinit(t.allocator);
    try t.expect(o.failure != null);
    try t.expectEqual(@as(usize, 2), o.completed.len);
    try t.expectEqualStrings("C:\\src\\2", o.completed[0].from);
    try t.expect(fake.find("C:\\src\\3") != null);
    // The undo stack keeps the pair not undone; redo got the two done.
    try t.expectEqual(@as(usize, 1), h.undo.items[0].pairs.len);
    try t.expectEqualStrings("C:\\dst\\1", h.undo.items[0].pairs[0].to);
    try t.expectEqual(@as(usize, 2), h.redo.items[0].pairs.len);
    const mv = try o.moves(t.allocator);
    defer t.allocator.free(mv);
    try t.expectEqualStrings("C:\\dst\\2", mv[0].from);
    try t.expectEqualStrings("C:\\dst\\2", o.gonePath(o.completed[0]).?);

    var r = (try h.replayBlocking(b, .redo, 7)).?;
    defer r.deinit(t.allocator);
    try t.expect(r.failure == null);
    try t.expect(fake.find("C:\\dst\\3") != null and fake.find("C:\\src\\3") == null);
    try t.expectEqual(@as(usize, 2), h.undo.items.len);
    try t.expect(!h.canRedo());
}

test "copy undo deletes, redo copies again" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    for ([_][]const u8{ "C:\\a", "C:\\b" }) |p| try fake.add(p, true, 0);
    try fake.add("C:\\a\\f.txt", false, 3);
    try fake.add("C:\\b\\f.txt", false, 3);
    const b = fake.backendIface();
    var h = history.History.init(t.allocator);
    defer h.deinit();
    try h.push(.copy, &.{.{ .from = "C:\\a\\f.txt", .to = "C:\\b\\f.txt" }});
    var o = (try h.replayBlocking(b, .undo, 1)).?;
    o.deinit(t.allocator);
    try t.expect(fake.find("C:\\b\\f.txt") == null);
    var r = (try h.replayBlocking(b, .redo, 1)).?;
    defer r.deinit(t.allocator);
    try t.expect(fake.find("C:\\b\\f.txt") != null);
    try t.expectEqualStrings("C:\\b\\f.txt", h.undo.items[0].pairs[0].to);
    try t.expect((try h.replayBlocking(b, .redo, 1)) == null);
}

test "two-phase rename swaps names and rolls back on failure" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    try fake.add("C:\\d", true, 0);
    try fake.add("C:\\d\\a", false, 1);
    try fake.add("C:\\d\\b", false, 2);
    try fake.add("C:\\d\\c", false, 3);
    const b = fake.backendIface();
    const pairs = try history.twoPhaseRename(t.allocator, b, &.{ .{ .from = "C:\\d\\a", .to_name = "b" }, .{ .from = "C:\\d\\b", .to_name = "a" } }, 5);
    defer history.freePairs(t.allocator, pairs);
    try t.expectEqual(@as(u64, 2), fake.nodes.items[fake.find("C:\\d\\a").?].size);
    try t.expectEqualStrings("C:\\d\\b", pairs[0].to);
    // "c" → "a" collides with the existing "a" (not part of the batch): all rolled back.
    try t.expectError(error.PathAlreadyExists, history.twoPhaseRename(t.allocator, b, &.{ .{ .from = "C:\\d\\b", .to_name = "z" }, .{ .from = "C:\\d\\c", .to_name = "a" } }, 5));
    try t.expect(fake.find("C:\\d\\b") != null and fake.find("C:\\d\\c") != null and fake.find("C:\\d\\z") == null);
    try t.expectEqual(@as(usize, 4), fake.nodes.items.len);

    var h = history.History.init(t.allocator);
    defer h.deinit();
    try h.push(.rename, pairs);
    var o = (try h.replayBlocking(b, .undo, 9)).?;
    defer o.deinit(t.allocator);
    try t.expect(o.failure == null);
    try t.expectEqual(@as(u64, 1), fake.nodes.items[fake.find("C:\\d\\a").?].size);
    try t.expectEqualStrings("C:\\d\\a", o.renamedPath(o.completed[0]));
}
