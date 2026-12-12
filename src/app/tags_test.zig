//! Tests of tags.zig.
const std = @import("std");
const t = std.testing;
const tags = @import("tags.zig");

test "view paths and keys" {
    try t.expectEqualStrings("tag://purple", tags.viewPath(.purple));
    try t.expectEqual(tags.Color.red, tags.colorFromPath("tag:// RED ").?);
    try t.expect(tags.colorFromPath("tag://pink") == null);
    try t.expect(tags.colorFromPath("C:\\red") == null);
    const k = try tags.normalizeKey(t.allocator, " C:/Work/Docs\\\\ ");
    defer t.allocator.free(k);
    try t.expectEqualStrings("c:\\work\\docs", k);
    const r = try tags.normalizeKey(t.allocator, "C:\\");
    defer t.allocator.free(r);
    try t.expectEqualStrings("c:\\", r);
}

test "add, toggle, clear, counts" {
    var s = tags.Tags.init(t.allocator);
    defer s.deinit();
    try t.expectEqual(@as(usize, 2), try s.addTag(&.{ "C:\\a", "C:\\b" }, .red));
    try t.expectEqual(@as(usize, 0), try s.addTag(&.{"c:/A"}, .red));
    try t.expect(s.hasTag("C:\\A\\", .red));
    try s.toggleTag(&.{ "C:\\a", "C:\\c" }, .red);
    try t.expect(s.hasTag("C:\\c", .red));
    try s.toggleTag(&.{ "C:\\a", "C:\\c" }, .red);
    try t.expect(!s.hasTag("C:\\a", .red));
    try t.expectEqual(@as(usize, 1), s.map.count());
    _ = try s.addTag(&.{"C:\\b"}, .blue);
    try t.expectEqualSlices(tags.Color, &.{ .red, .blue }, s.forPath("C:\\b"));
    try t.expectEqual(@as(usize, 1), s.counts().get(.blue));
    const red = try s.pathsForColor(t.allocator, .red);
    defer t.allocator.free(red);
    try t.expectEqual(@as(usize, 1), red.len);
    try s.clearTags(&.{"C:\\B"});
    try t.expectEqual(@as(usize, 0), s.map.count());
    try t.expect(s.dirty);
}

test "migrate moved tags follows folders and descendants" {
    var s = tags.Tags.init(t.allocator);
    defer s.deinit();
    _ = try s.addTag(&.{ "C:\\src\\dir", "C:\\src\\dir\\deep\\f.txt", "C:\\src\\other" }, .green);
    try s.migrateMoved(&.{.{ .from = "C:\\src\\dir", .to = "D:\\dst\\dir (2)" }});
    try t.expect(s.hasTag("D:\\dst\\dir (2)", .green));
    try t.expect(s.hasTag("D:\\dst\\dir (2)\\deep\\f.txt", .green));
    try t.expect(!s.hasTag("C:\\src\\dir", .green));
    try t.expect(s.hasTag("C:\\src\\other", .green));
}

test "save and tolerant load" {
    var s = tags.Tags.init(t.allocator);
    defer s.deinit();
    _ = try s.addTag(&.{"C:\\a"}, .yellow);
    const text = try s.save(t.allocator);
    defer t.allocator.free(text);
    var u = tags.Tags.init(t.allocator);
    defer u.deinit();
    try u.load(text);
    try t.expect(u.hasTag("C:\\a", .yellow));
    try u.load("{\"x\":{\"path\":\"C:\\\\x\",\"tags\":[\"pink\",\"red\",\"red\"]},\"y\":{\"tags\":[]},\"z\":5}");
    try t.expectEqual(@as(usize, 1), u.map.count());
    try t.expectEqualSlices(tags.Color, &.{.red}, u.map.values()[0].tags.slice());
    try u.load("garbage");
    try t.expectEqual(@as(usize, 1), u.map.count());
}
