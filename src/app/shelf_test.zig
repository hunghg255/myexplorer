//! Tests of shelf.zig.
const std = @import("std");
const t = std.testing;
const shelf = @import("shelf.zig");
const str = @import("strings.zig");

test "add entries, dedupe, open per window, move clears" {
    var s = shelf.Shelf.init(t.allocator);
    defer s.deinit();
    const a = str.testEntry("C:\\x", "a.txt", false);
    const b = str.testEntry("D:\\y", "b", true);
    const r = try s.addEntries(&.{a}, "main");
    try t.expectEqualStrings("a.txt", r.one);
    try t.expect(s.isOpen("main") and !s.isOpen("win-2"));
    try t.expect(try s.addEntries(&.{a}, "win-2") == .already);
    try t.expect(s.isOpen("win-2"));
    var home = str.testEntry("C:", "x", true);
    home.path = "home://";
    try t.expect(try s.addEntries(&.{home}, "main") == .none);
    const m = try s.addEntries(&.{ b, str.testEntry("C:\\x", "c.txt", false) }, "main");
    try t.expectEqual(@as(usize, 2), m.many);
    try t.expectEqual(@as(usize, 3), s.count());
    try t.expectEqualStrings("C:\\x", s.items.items[0].parent);
    try t.expect(s.contains("c:\\X\\A.TXT"));
    s.remove("C:\\x\\c.txt");
    try t.expectEqual(@as(usize, 2), s.count());
    s.finishMove(&.{ .{ .from = "C:\\x\\a.txt", .to = "E:\\a.txt" }, .{ .from = "D:\\y\\b", .to = "E:\\b" } });
    try t.expectEqual(@as(usize, 0), s.count());
    try t.expect(!s.isOpen("main") and !s.isOpen("win-2"));
}

test "add dropped paths with stat fallback" {
    var s = shelf.Shelf.init(t.allocator);
    defer s.deinit();
    const stat = [_]@import("../core/fs/types.zig").FileEntry{str.testEntry("C:\\x", "dir", true)};
    const missing = try s.missingPaths(t.allocator, &.{ "C:\\x\\dir", "C:\\x\\Photo.JPG", "trash://" });
    defer t.allocator.free(missing);
    try t.expectEqual(@as(usize, 2), missing.len);
    const r = try s.addPaths(&.{ "C:\\x\\dir", "C:\\x\\Photo.JPG", "trash://" }, &stat, "main");
    try t.expectEqual(@as(usize, 2), r.many);
    try t.expect(s.items.items[0].entry.is_dir);
    try t.expectEqualStrings("jpg", s.items.items[1].entry.extension);
    try t.expectEqualStrings("Photo.JPG", s.items.items[1].entry.name);
    try t.expect(try s.addPaths(&.{"C:\\x\\dir"}, &.{}, "main") == .already);
    try t.expect(shelf.canTransferTo("C:\\x") and !shelf.canTransferTo("home://"));
}
