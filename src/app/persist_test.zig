//! Tests of persist.zig.
const std = @import("std");
const t = std.testing;
const persist = @import("persist.zig");
const prefs = @import("prefs.zig");
const layouts = @import("folder_layouts.zig");

test "store read write remove in a temp dir" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const s: persist.Store = .{ .io = t.io, .dir = tmp.dir };
    try t.expect((try s.read(t.allocator, persist.keys.prefs)) == null);
    try s.write(persist.keys.prefs, "{\"a\":1}");
    try s.write(persist.keys.prefs, "{\"a\":2}");
    const got = (try s.read(t.allocator, persist.keys.prefs)).?;
    defer t.allocator.free(got);
    try t.expectEqualStrings("{\"a\":2}", got);
    try s.remove(persist.keys.prefs);
    try s.remove(persist.keys.prefs);
    try t.expect((try s.read(t.allocator, persist.keys.prefs)) == null);
}

test "prefs round trip" {
    var p = try prefs.Prefs.init(t.allocator, &.{});
    defer p.deinit();
    p.set(.show_hidden, true);
    p.set(.theme, .@"dark-gray");
    p.set(.language, .@"zh-CN");
    p.setSidebarWidth(300);
    try p.setFontFamily("Segoe UI");
    p.setFontSize(16);
    _ = try p.toggleFavorite("C:\\Work", "Work");
    try p.togglePinnedVerb("open", "Open", "", "", true);
    p.pinned_verbs.items[0].absent.insert(.dir);
    p.setColumnWidth(.name, 333, true);
    const text = try persist.savePrefs(t.allocator, &p);
    defer t.allocator.free(text);

    var q = try prefs.Prefs.init(t.allocator, &.{});
    defer q.deinit();
    try persist.loadPrefs(&q, text);
    try t.expect(q.show_hidden);
    try t.expectEqual(prefs.Theme.@"dark-gray", q.theme);
    try t.expectEqual(prefs.Language.@"zh-CN", q.language);
    try t.expectEqual(@as(f32, 300), q.sidebar_width);
    try t.expectEqualStrings("Segoe UI", q.font_family);
    try t.expectEqual(@as(u8, 16), q.font_size);
    try t.expectEqual(@as(usize, 1), q.favorites.items.len);
    try t.expectEqualStrings("C:\\Work", q.favorites.items[0].path);
    try t.expectEqual(@as(usize, 1), q.pinned_verbs.items.len);
    try t.expect(q.pinned_verbs.items[0].has_submenu);
    try t.expectEqual(@as(usize, 1), q.pinned_verbs.items[0].absent.count());
    try t.expectEqual(@as(f32, 333), q.details_columns.name);
    try t.expect(!q.dirty);
}

test "prefs load is tolerant" {
    var p = try prefs.Prefs.init(t.allocator, &.{});
    defer p.deinit();
    try persist.loadPrefs(&p, "not json");
    try persist.loadPrefs(&p, "[1,2]");
    try persist.loadPrefs(&p,
        \\{"showHidden":"yes","theme":"purple","sidebarWidth":9999,"detailsWidth":250,
        \\ "fontSize":99,"fontFamily":"   ","diskTreeDepth":7,"diskTreeMetric":"age",
        \\ "gitTimeoutSecs":1000,"favorites":[{"path":"","label":"x"},{"path":"D:\\","label":"D"},3],
        \\ "detailsColumns":{"name":5},"unknown":true}
    );
    try t.expect(!p.show_hidden);
    try t.expectEqual(prefs.Theme.system, p.theme);
    try t.expectEqual(@as(f32, 224), p.sidebar_width);
    try t.expectEqual(@as(f32, 250), p.details_width);
    try t.expect(p.font_size < 99);
    try t.expectEqualStrings("bundled", p.font_family);
    try t.expectEqual(@as(u8, 2), p.disk_tree_depth);
    try t.expectEqual(prefs.DiskTreeMetric.size, p.disk_tree_metric);
    try t.expectEqual(prefs.DiskTreeSort.oldest, p.disk_tree_sort);
    try t.expect(p.git_timeout_secs < 100);
    try t.expectEqual(@as(usize, 1), p.favorites.items.len);
    try t.expect(p.details_columns.name > 5);
}

test "folder layouts round trip" {
    var f = try layouts.FolderLayouts.init(t.allocator, "C:\\Users\\me\\Downloads");
    defer f.deinit();
    try f.setViewMode("C:\\Photos", .grid);
    try f.setSort("C:\\Photos", .modified);
    const text = try persist.saveLayouts(t.allocator, &f);
    defer t.allocator.free(text);

    var g = try layouts.FolderLayouts.init(t.allocator, "C:\\Users\\me\\Downloads");
    defer g.deinit();
    try persist.loadLayouts(&g, text);
    try persist.loadLayouts(&g, "{\"x\":3,\"C:\\\\A\":{\"viewMode\":\"bogus\"}}");
    const e = g.effective("C:\\Photos");
    try t.expectEqual(layouts.ViewMode.grid, e.view_mode);
    try t.expectEqual(layouts.SortKey.modified, e.sort_key);
}
