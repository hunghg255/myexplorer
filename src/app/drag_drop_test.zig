//! Tests of drag_drop.zig.
const std = @import("std");
const t = std.testing;
const dd = @import("drag_drop.zig");

const r: dd.Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };

fn folder(dest: []const u8) dd.Target {
    return .{ .id = "f", .kind = .folder, .dest_path = dest, .rect = r };
}

test "can drop on folders" {
    const drag: dd.FileDrag = .{ .paths = &.{ "C:\\a\\x.txt", "C:\\a\\sub" }, .dir_paths = &.{"C:\\a\\sub"} };
    try t.expect(dd.canDrop(drag, folder("C:\\b")));
    try t.expect(!dd.canDrop(drag, folder("C:\\a"))); // all already there
    try t.expect(!dd.canDrop(drag, folder("c:\\A\\SUB"))); // onto itself
    try t.expect(!dd.canDrop(drag, folder("C:\\a\\sub\\deep"))); // into itself
    try t.expect(dd.canDrop(drag, folder("C:\\a\\subway")));
    try t.expect(!dd.canDrop(drag, folder("home://")));
    try t.expect(!dd.canDrop(drag, folder("")));
    const arch: dd.FileDrag = .{ .paths = &.{"archive://C:\\z.zip|a"}, .dir_paths = &.{} };
    try t.expect(dd.canDrop(arch, folder("C:\\a")));
    const mixed: dd.FileDrag = .{ .paths = &.{ "archive://C:\\z.zip|a", "C:\\x" }, .dir_paths = &.{} };
    try t.expect(!dd.canDrop(mixed, folder("C:\\a")));
    const drive: dd.FileDrag = .{ .paths = &.{"D:\\"}, .dir_paths = &.{} };
    try t.expect(!dd.canDrop(drive, folder("d:\\x")));
}

test "special targets" {
    const files: dd.FileDrag = .{ .paths = &.{"C:\\a\\x.txt"}, .dir_paths = &.{} };
    const dirs: dd.FileDrag = .{ .paths = &.{"C:\\a\\d"}, .dir_paths = &.{"C:\\a\\d"} };
    const shelf: dd.Target = .{ .id = "s", .kind = .shelf, .dest_path = dd.shelf_sentinel, .rect = r };
    const favs: dd.Target = .{ .id = "v", .kind = .favorites, .dest_path = dd.favorites_sentinel, .rect = r };
    const tag: dd.Target = .{ .id = "t", .kind = .tag, .dest_path = "green", .rect = r };
    try t.expect(dd.canDrop(files, shelf));
    try t.expect(!dd.canDrop(.{ .paths = files.paths, .dir_paths = &.{}, .from_shelf = true }, shelf));
    try t.expect(!dd.canDrop(files, favs));
    try t.expect(dd.canDrop(dirs, favs));
    try t.expect(!dd.canDrop(.{ .paths = dirs.paths, .dir_paths = dirs.dir_paths, .from_sidebar_shortcut = true }, favs));
    try t.expect(dd.canDrop(files, tag));
    try t.expectEqual(@import("tags.zig").Color.green, dd.dropAction(files, tag).tag);
    try t.expect(dd.dropAction(files, shelf) == .add_to_shelf);
    try t.expectEqualStrings("C:\\b", dd.dropAction(.{ .paths = files.paths, .dir_paths = &.{}, .mode = .copy }, folder("C:\\b")).transfer.dest);
}

test "hit test picks the highest priority accepting target" {
    const drag: dd.FileDrag = .{ .paths = &.{"C:\\a\\x.txt"}, .dir_paths = &.{} };
    const targets = [_]dd.Target{
        .{ .id = "pane", .kind = .pane, .dest_path = "C:\\b", .rect = r, .priority = 0 },
        .{ .id = "row", .kind = .folder, .dest_path = "C:\\b\\in", .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 }, .priority = 5 },
        .{ .id = "same", .kind = .folder, .dest_path = "C:\\a", .rect = r, .priority = 9 },
    };
    try t.expectEqual(@as(?usize, 1), dd.hitTest(15, 15, drag, &targets));
    try t.expectEqual(@as(?usize, 0), dd.hitTest(50, 50, drag, &targets));
    try t.expect(dd.hitTest(500, 50, drag, &targets) == null);
}

test "external drag hand-off and self-drop guard" {
    try t.expect(!dd.leftWindow(-4, 10, 800, 600));
    try t.expect(dd.leftWindow(-5, 10, 800, 600));
    try t.expect(dd.leftWindow(10, 605, 800, 600));
    try t.expect(!dd.leftWindow(10, 605, 0, 0));
    const hp = try dd.handoffPaths(t.allocator, .{ .paths = &.{ "C:\\a\\x", "archive://C:\\z.zip|q", "trash://" }, .dir_paths = &.{} });
    defer t.allocator.free(hp);
    try t.expectEqual(@as(usize, 1), hp.len);

    var rec = dd.RecentExternal.init(t.allocator);
    defer rec.deinit();
    try rec.begin(&.{"C:\\a\\x.txt"});
    try t.expect(rec.isRecent("c:\\A\\X.TXT", 0));
    rec.finish(1000);
    const kept = try dd.importPaths(t.allocator, &.{ "C:\\a\\x.txt", "C:\\o\\y.txt", "C:\\a" }, "C:\\a", &rec, 1200);
    defer t.allocator.free(kept);
    try t.expectEqual(@as(usize, 1), kept.len);
    try t.expectEqualStrings("C:\\o\\y.txt", kept[0]);
    try t.expect(!rec.isRecent("C:\\a\\x.txt", 1600));
}
