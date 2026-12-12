//! Engine end to end without the service: start, poll, search, stop.
const std = @import("std");
const testing = std.testing;
const Engine = @import("engine.zig").Engine;
const types = @import("types.zig");
const Tree = @import("search_test.zig").Tree;

fn waitReady(e: *Engine) !types.IndexStatus {
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        var s = try e.snapshot(testing.allocator);
        if (s.state != .indexing) return s;
        s.deinit();
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "engine indexes fallback roots and searches them" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    const roots = [_][]const u8{tree.root};
    const e = try Engine.create(gpa, testing.io, .{ .use_service = false, .use_mft = false, .fallback_roots = &roots, .app_roots = .{} });
    defer e.destroy();

    var idle = try e.snapshot(gpa);
    try testing.expectEqual(types.State.idle, idle.state);
    idle.deinit();

    try e.hydrateMru(&.{.{ .path = "x:\\gone", .count = 2 }});
    try e.startIndex(&.{});
    var st = try waitReady(e);
    defer st.deinit();
    try testing.expectEqual(types.State.ready, st.state);
    try testing.expectEqual(types.Mode.fallback, st.mode);
    try testing.expectEqual(@as(u32, 14), st.indexed_files);
    try testing.expectEqual(@as(usize, 1), st.indexed_volumes.len);
    try testing.expect(!st.service_connected);

    var r = try e.search(gpa, "notes", "all", "", 48);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.items.len);
    try testing.expectEqualStrings("notes.txt", r.items[0].name);
    try testing.expectEqual(@as(u32, 14), r.total_indexed);

    // Usage moves a hit up and persists.
    const pdf = try tree.path(r.arena.allocator(), "Projects/Report Final.pdf");
    for (0..4) |_| try e.recordUsage(pdf);
    var r2 = try e.search(gpa, "report", "files", "", 48);
    defer r2.deinit();
    try testing.expectEqualStrings("Report Final.pdf", r2.items[0].name);
    const saved = try e.saveMru(gpa);
    defer gpa.free(saved);
    try testing.expect(std.mem.indexOf(u8, saved, "\"count\":4") != null);

    var calc = try e.search(gpa, "= 6*7", "all", "", 48);
    defer calc.deinit();
    try testing.expectEqualStrings("42", calc.calc_result.?);

    var cmd = try e.search(gpa, "> notes", "all", "", 48);
    defer cmd.deinit();
    try testing.expectEqual(@as(usize, 0), cmd.items.len);

    e.setIdle(true);
    e.setIdle(false);
    try e.rebuild();
    var st2 = try waitReady(e);
    defer st2.deinit();
    try testing.expectEqual(types.State.ready, st2.state);

    e.stopIndex();
    var stopped = try e.snapshot(gpa);
    defer stopped.deinit();
    try testing.expectEqual(types.State.idle, stopped.state);
    try testing.expectEqual(@as(u32, 0), stopped.indexed_files);
    var none = try e.search(gpa, "notes", "all", "", 48);
    defer none.deinit();
    try testing.expectEqual(@as(usize, 0), none.items.len);
}
