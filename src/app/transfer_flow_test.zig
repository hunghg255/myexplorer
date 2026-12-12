//! Tests of transfer_flow.zig (the conflict resolution matrix).
const std = @import("std");
const t = std.testing;
const flow = @import("transfer_flow.zig");
const transfers = @import("transfers.zig");
const history = @import("history.zig");
const tags_mod = @import("tags.zig");
const folder_sizes = @import("folder_sizes.zig");
const FakeBackend = @import("fake_backend.zig").FakeBackend;
const Backend = @import("backend.zig").Backend;

fn setup(fake: *FakeBackend) !void {
    for ([_][]const u8{ "C:\\src", "C:\\dst" }) |p| try fake.add(p, true, 0);
    for ([_][]const u8{ "C:\\src\\a.txt", "C:\\src\\b.txt", "C:\\src\\c.txt", "C:\\dst\\a.txt", "C:\\dst\\b.txt" }) |p| try fake.add(p, false, 4);
}

fn planner(b: Backend, kind: @import("../core/fs/types.zig").TransferKind, src: []const []const u8, dest: []const u8) !flow.Planner {
    var p = (try flow.Planner.init(t.allocator, kind, src, dest)).?;
    errdefer p.deinit();
    var stat = try b.statEntries(t.allocator, p.probePaths());
    defer stat.deinit();
    try p.setStat(stat.entries);
    return p;
}

const three = [_][]const u8{ "C:\\src\\a.txt", "C:\\src\\b.txt", "C:\\src\\c.txt" };

test "asks per conflict; apply to all; cancel" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    try setup(&fake);
    const b = fake.backendIface();
    {
        var p = try planner(b, .copy, &three, "C:\\dst");
        defer p.deinit();
        try t.expectEqual(@as(usize, 2), p.total_conflicts);
        const s1 = try p.next();
        try t.expectEqualStrings("C:\\dst\\a.txt", s1.ask.existing.path);
        try t.expectEqual(@as(usize, 0), s1.ask.conflict_index);
        const s2 = try p.answer(.{ .choice = .skip, .apply_all = false });
        try t.expectEqual(@as(usize, 1), s2.ask.conflict_index);
        const s3 = try p.answer(.{ .choice = .overwrite, .apply_all = false });
        try t.expectEqual(@as(usize, 3), s3.ready.len);
        try t.expectEqual(.skip, s3.ready[0].policy);
        try t.expectEqual(.overwrite, s3.ready[1].policy);
        try t.expectEqual(.keep_both, s3.ready[2].policy);
    }
    {
        var p = try planner(b, .move, &three, "C:\\dst");
        defer p.deinit();
        _ = try p.next();
        const s = try p.answer(.{ .choice = .keep_both, .apply_all = true });
        try t.expectEqual(.keep_both, s.ready[1].policy);
    }
    {
        var p = try planner(b, .move, &three, "C:\\dst");
        defer p.deinit();
        _ = try p.next();
        try t.expect(try p.answer(.{ .choice = .cancel, .apply_all = false }) == .cancelled);
    }
    // Same folder: move skips, copy keeps both, no prompt.
    var p = try planner(b, .move, &.{"C:\\dst\\a.txt"}, "C:\\dst\\");
    defer p.deinit();
    const s = try p.next();
    try t.expectEqual(.skip, s.ready[0].policy);
    try t.expect((try flow.Planner.init(t.allocator, .copy, &three, "home://")) == null);
}

test "task polls to finished; overwritten pairs are not undoable; effects" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    try setup(&fake);
    const b = fake.backendIface();
    var tr = transfers.Transfers.init(t.allocator);
    defer tr.deinit();
    var h = history.History.init(t.allocator);
    defer h.deinit();
    var tags = tags_mod.Tags.init(t.allocator);
    defer tags.deinit();
    _ = try tags.addTag(&.{"C:\\src\\c.txt"}, .red);
    var sizes = folder_sizes.FolderSizes.init(t.allocator);
    defer sizes.deinit(b);

    const plan = [_]@import("../core/fs/types.zig").TransferPlanItem{
        .{ .source = "C:\\src\\a.txt", .policy = .skip },
        .{ .source = "C:\\src\\b.txt", .policy = .overwrite },
        .{ .source = "C:\\src\\c.txt", .policy = .keep_both },
    };
    var task = try flow.Task.start(b, &tr, .move, &plan, "C:\\dst", "main", 0);
    try t.expect(tr.busy());
    var f = (try task.poll(t.allocator, b, &tr, 40)).?;
    defer f.deinit();
    try t.expect(!tr.busy());
    try t.expectEqual(@as(usize, 2), f.completed.len);
    try t.expectEqual(@as(usize, 1), f.undoable.len);
    try t.expectEqualStrings("C:\\dst\\c.txt", f.undoable[0].to);
    try t.expectEqual(@as(usize, 2), f.notice.done.count);
    try t.expectEqual(@as(usize, 1), f.notice.done.replaced);
    try t.expectEqual(@as(usize, 1), f.notice.done.skipped);
    try t.expectEqualStrings("dst", f.notice.done.dest_name);
    try flow.applyFinished(&f, &h, &tags, &sizes, null);
    try t.expect(tags.hasTag("C:\\dst\\c.txt", .red));
    try t.expectEqual(@as(usize, 1), h.undo.items[0].pairs.len);
}

test "partial error and drop planning" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    try setup(&fake);
    const b = fake.backendIface();
    var tr = transfers.Transfers.init(t.allocator);
    defer tr.deinit();
    fake.fail_after = 1;
    var task = try flow.Task.start(b, &tr, .copy, &.{ .{ .source = "C:\\src\\c.txt", .policy = .keep_both }, .{ .source = "C:\\src\\a.txt", .policy = .keep_both } }, "C:\\dst", "main", 0);
    var f = (try task.poll(t.allocator, b, &tr, 40)).?;
    defer f.deinit();
    try t.expect(f.isError());
    try t.expectEqual(@as(usize, 1), f.notice.partial_error.done);
    try t.expectEqual(transfers.TaskbarState.@"error", tr.taskbar(41).state);

    try t.expect(flow.isSameOrAncestor("C:\\a", "c:\\A\\b"));
    try t.expect(!flow.isSameOrAncestor("C:\\a", "C:\\ab"));
    try t.expect(try flow.planDrop(t.allocator, &.{"archive://C:\\x.zip|a"}, "C:\\d") == .extract);
    const d = try flow.planDrop(t.allocator, &.{ "C:\\d", "archive://C:\\x.zip|a", "C:\\e\\f" }, "C:\\d\\sub");
    defer t.allocator.free(d.transfer);
    try t.expectEqual(@as(usize, 1), d.transfer.len);
    try t.expectEqualStrings("C:\\e\\f", d.transfer[0]);
}
