//! Tests of launcher.zig.
const std = @import("std");
const t = std.testing;
const launcher = @import("launcher.zig");
const tags_mod = @import("tags.zig");

test "simple text score" {
    try t.expectEqual(@as(i32, 950), launcher.scoreText("Notepad", "notepad"));
    try t.expectEqual(@as(i32, 820), launcher.scoreText("Notepad++", "note"));
    try t.expectEqual(@as(i32, 637), launcher.scoreText("my notes", "y n"));
    try t.expectEqual(@as(i32, 520), launcher.scoreText("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", "b"));
    try t.expectEqual(@as(i32, 580), launcher.scoreText("visual studio code", "code visual"));
    try t.expectEqual(@as(i32, -1), launcher.scoreText("paint", "word"));
    try t.expectEqual(@as(i32, 100), launcher.scoreText("x", "  "));
}

test "file search gating and narrowing" {
    try t.expect(!launcher.needsFileSearch("=1+1", .all, true));
    try t.expect(!launcher.needsFileSearch("tag:red", .all, true));
    try t.expect(launcher.needsFileSearch("tag:red", .all, false));
    try t.expect(!launcher.needsFileSearch("a", .all, true));
    try t.expect(launcher.needsFileSearch("a", .files, true));
    try t.expect(!launcher.needsFileSearch("report", .apps, true));
    const hits = [_]launcher.Hit{
        .{ .kind = .file, .name = "preset.cpp", .path = "C:\\src\\preset.cpp", .parent_dir = "C:\\src", .extension = "cpp", .score = 1 },
        .{ .kind = .file, .name = "preset.h", .path = "C:\\src\\preset.h", .parent_dir = "C:\\src", .extension = "h", .score = 1 },
        .{ .kind = .app, .name = "preset", .path = "preset.exe", .parent_dir = "", .extension = "", .score = 1 },
    };
    const n = try launcher.narrowHits(t.allocator, &hits, "preset.c ext:cpp");
    defer t.allocator.free(n);
    try t.expectEqual(@as(usize, 1), n.len);
}

test "results: calc first, favorites, scope, top 50" {
    const favs = [_]@import("prefs.zig").Favorite{.{ .id = null, .path = "C:\\Work", .label = "Work" }};
    const apps = [_]launcher.Hit{.{ .kind = .app, .name = "Calculator", .path = "C:\\Windows\\calc.exe", .parent_dir = "C:\\Windows", .extension = "exe", .score = 900 }};
    var r = try launcher.results(t.allocator, .{ .query = "=2*3", .scope = .all, .apps = &apps, .favorites = &favs });
    defer r.deinit();
    try t.expectEqual(launcher.Kind.calc, r.items[0].kind);
    try t.expectEqualStrings("= 6", r.items[0].title);
    try t.expectEqualStrings("6", launcher.action(r.items[0], false).copy_text);

    var e = try launcher.results(t.allocator, .{ .query = "", .scope = .all, .favorites = &favs });
    defer e.deinit();
    try t.expectEqual(@as(i32, 180), e.items[0].score);
    var w = try launcher.results(t.allocator, .{ .query = "wor", .scope = .all, .favorites = &favs });
    defer w.deinit();
    try t.expectEqual(@as(i32, 980), w.items[0].score);
    var f = try launcher.results(t.allocator, .{ .query = "calc", .scope = .files, .apps = &apps, .favorites = &favs });
    defer f.deinit();
    try t.expectEqual(@as(usize, 0), f.items.len);
    const a = launcher.action(r.items[1], true);
    try t.expectEqualStrings("C:\\Windows", a.reveal.parent);

    var many: [60]launcher.Hit = undefined;
    for (&many, 0..) |*h, i| h.* = .{ .kind = .file, .name = "f", .path = "C:\\f", .parent_dir = "C:\\", .extension = "", .score = @intCast(i) };
    var m = try launcher.results(t.allocator, .{ .query = "ff", .scope = .files, .files = &many });
    defer m.deinit();
    try t.expectEqual(@as(usize, 50), m.items.len);
    try t.expectEqual(@as(i32, 59), m.items[0].score);
}

test "tag mode" {
    var tags = tags_mod.Tags.init(t.allocator);
    defer tags.deinit();
    _ = try tags.addTag(&.{ "C:\\docs\\report.pdf", "C:\\docs\\Photos" }, .red);
    _ = try tags.addTag(&.{"C:\\other.txt"}, .blue);
    var r = try launcher.results(t.allocator, .{ .query = "tag:RED report", .scope = .all, .tags = &tags });
    defer r.deinit();
    try t.expectEqual(@as(usize, 2), r.items.len);
    try t.expectEqual(launcher.Kind.tag_view, r.items[0].kind);
    try t.expectEqual(tags_mod.Color.red, launcher.action(r.items[0], false).open_tag_view);
    try t.expectEqualStrings("pdf", r.items[1].extension);
    try t.expectEqualStrings("C:\\docs", launcher.action(r.items[1], false).open_tagged.parent);
    var all = try launcher.results(t.allocator, .{ .query = "tag:", .scope = .all, .tags = &tags });
    defer all.deinit();
    try t.expectEqual(@as(usize, 3), all.items.len);
    try t.expectEqual(@as(i32, 1100), all.items[0].score);
}

test "launcher state and mru" {
    var l: launcher.Launcher = .{};
    defer l.deinit(t.allocator);
    l.openWith(.files);
    try t.expect(l.open);
    l.cycleScope();
    try t.expectEqual(launcher.Scope.all, l.scope);
    l.select(-1, 4);
    try t.expectEqual(@as(usize, 3), l.selected);
    l.moveSelection(1, 4);
    try t.expectEqual(@as(usize, 0), l.selected);
    try l.showNotice(t.allocator, "Copied 6", 0);
    l.tick(t.allocator, 2_999);
    try t.expect(l.notice != null);
    l.tick(t.allocator, 3_000);
    try t.expect(l.notice == null);
    l.toggle();
    try t.expect(!l.open);

    var m = launcher.Mru.init(t.allocator);
    defer m.deinit();
    try m.track("C:\\A");
    try m.track("c:\\a");
    try m.track("C:\\b");
    try t.expectEqual(@as(u32, 2), m.count("C:\\a"));
    const text = try m.save(t.allocator);
    defer t.allocator.free(text);
    try t.expectEqualStrings("[{\"path\":\"c:\\\\a\",\"count\":2},{\"path\":\"c:\\\\b\",\"count\":1}]", text);
    var n = launcher.Mru.init(t.allocator);
    defer n.deinit();
    try n.load(text);
    try n.load("[{\"path\":\"\",\"count\":3},{\"path\":\"x\",\"count\":-1},5]");
    try t.expectEqual(@as(usize, 2), n.counts.count());
}
