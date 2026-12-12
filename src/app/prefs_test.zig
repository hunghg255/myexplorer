//! Tests of prefs.zig.
const std = @import("std");
const t = std.testing;
const prefs = @import("prefs.zig");
const types = @import("../core/fs/types.zig");

const qa = [_]types.QuickAccessItem{
    .{ .id = .home, .label = "Home", .path = "C:\\Users\\me" },
    .{ .id = .desktop, .label = "Desktop", .path = "C:\\Users\\me\\Desktop" },
    .{ .id = .downloads, .label = "Downloads", .path = "C:\\Users\\me\\Downloads" },
    .{ .id = .documents, .label = "Documents", .path = "C:\\Users\\me\\Documents" },
};

test "defaults and quick grid" {
    var p = try prefs.Prefs.init(t.allocator, &qa);
    defer p.deinit();
    try t.expectEqual(@as(usize, 3), p.quick_grid.items.len);
    try t.expectEqualStrings("Desktop", p.quick_grid.items[0].label);
    try t.expectEqualStrings("bundled", p.font_family);
    try t.expect(p.show_file_extensions);
    try t.expectEqual(prefs.IconStyle.system, p.icon_style);
    try t.expectEqual(@as(f32, 280), p.details_columns.name);
    try t.expect(!p.dirty);
}

test "setters clamp and mark dirty" {
    var p = try prefs.Prefs.init(t.allocator, &.{});
    defer p.deinit();
    p.set(.show_hidden, true);
    try t.expect(p.dirty and p.show_hidden);
    const v = p.version;
    p.set(.show_hidden, true);
    try t.expectEqual(v, p.version);
    p.toggle(.compact_view);
    try t.expect(p.compact_view);
    p.setFontSize(30);
    try t.expectEqual(@as(u8, 18), p.font_size);
    p.setFontSize(12.4);
    try t.expectEqual(@as(u8, 12), p.font_size);
    try p.setFontFamily("   ");
    try t.expectEqualStrings("bundled", p.font_family);
    try p.setFontFamily(" Segoe UI ");
    try t.expectEqualStrings("Segoe UI", p.font_family);
    try p.resetTypography();
    try t.expectEqualStrings("bundled", p.font_family);
    p.setDiskTreeDepth(7);
    try t.expectEqual(@as(u8, 3), p.disk_tree_depth);
    p.setGitTimeoutSecs(0);
    try t.expectEqual(@as(u8, 1), p.git_timeout_secs);
    p.setGitMaxChildRepos(1000);
    try t.expectEqual(@as(u16, 256), p.git_max_child_repos);
    p.setGitMaxConcurrency(3.6);
    try t.expectEqual(@as(u8, 4), p.git_max_concurrency);
    try p.setGitExecutablePath("  C:\\git\\git.exe ");
    try t.expectEqualStrings("C:\\git\\git.exe", p.git_executable_path);
    p.setColumnWidth(.name, 10, false);
    try t.expectEqual(@as(f32, 140), p.details_columns.name);
    p.resetColumnWidth(.name);
    try t.expectEqual(@as(f32, 280), p.details_columns.name);
    p.dirty = false;
    p.toggleDetailsPane();
    try t.expect(p.details_open and !p.dirty);
    p.set(.theme, .@"dark-gray");
    try t.expectEqual(prefs.Theme.@"dark-gray", p.theme);
}

test "disk tree workers" {
    try t.expectEqual(@as(u32, 1), prefs.diskTreeWorkers(.miser, 2));
    try t.expectEqual(@as(u32, 2), prefs.diskTreeWorkers(.miser, 8));
    try t.expectEqual(@as(u32, 4), prefs.diskTreeWorkers(.balanced, 16));
    try t.expectEqual(@as(u32, 8), prefs.diskTreeWorkers(.aggressive, 16));
    try t.expectEqual(@as(u32, 2), prefs.diskTreeWorkers(.balanced, 1));
    try t.expectEqual(@as(u32, 12), prefs.diskTreeWorkers(.max, 12));
}

test "favorites and sidebar shortcuts" {
    var p = try prefs.Prefs.init(t.allocator, &qa);
    defer p.deinit();
    try t.expect(try p.toggleFavorite("C:\\Work\\Proj", null));
    try t.expectEqualStrings("Proj", p.favorites.items[0].label);
    try t.expect(p.isFavorite("c:\\work\\proj\\"));
    try t.expect(!(try p.toggleFavorite("C:\\work\\proj", null)));
    try t.expectEqual(@as(usize, 0), p.favorites.items.len);
    _ = try p.toggleFavorite("C:\\A", "Alpha");
    _ = try p.toggleFavorite("C:\\B", null);
    // Reorder within favorites.
    try p.moveSidebarShortcut(.favorites, "C:\\B", .favorites, 0);
    try t.expectEqualStrings("C:\\B", p.favorites.items[0].path);
    // Move a grid item to favorites.
    try p.moveSidebarShortcut(.grid, "C:\\Users\\me\\Desktop", .favorites, 1);
    try t.expectEqual(@as(usize, 2), p.quick_grid.items.len);
    try t.expectEqualStrings("Desktop", p.favorites.items[1].label);
    // Import skips standard and existing.
    const added = try p.importQuickAccess(&.{
        .{ .path = "C:\\Users\\me\\Documents", .label = "Documents" },
        .{ .path = "C:\\A\\", .label = "dup" },
        .{ .path = "D:\\Media", .label = "Media" },
    }, &qa);
    try t.expectEqual(@as(usize, 1), added);
    p.removeFavorite("D:\\Media");
    try t.expect(!p.isFavorite("D:\\Media"));
}

test "pinned shell verbs" {
    var p = try prefs.Prefs.init(t.allocator, &.{});
    defer p.deinit();
    try p.togglePinnedVerb("open", "Open", "", "", false);
    try p.togglePinnedVerb("edit", "Edit", "icon://e", "", false);
    try p.togglePinnedVerb("print", "Print", "", "", true);
    try t.expect(p.isVerbPinned("edit"));
    p.movePinnedVerb("print", true, null);
    try t.expectEqualStrings("print", p.pinned_verbs.items[1].key);
    p.movePinnedVerb("open", true, null);
    try t.expectEqualStrings("open", p.pinned_verbs.items[0].key);
    p.movePinnedVerb("edit", true, &.{ "open", "edit" });
    try t.expectEqualStrings("edit", p.pinned_verbs.items[0].key);
    try t.expect(p.reorderPinnedVerb("edit", 99, true));
    try t.expectEqualStrings("edit", p.pinned_verbs.items[2].key);
    try p.syncPinnedVerbs(&.{.{ .key = "open", .label = "Open it", .shortcut = "O" }}, .file);
    try t.expectEqualStrings("Open it", p.pinned_verbs.items[0].label);
    try t.expect(p.pinned_verbs.items[1].absent.contains(.file));
    try p.syncPinnedVerbs(&.{.{ .key = "print", .label = "Print" , .has_submenu = true}}, .file);
    try t.expect(!p.pinned_verbs.items[1].absent.contains(.file));
    try p.togglePinnedVerb("open", "Open", "", "", false);
    try t.expect(!p.isVerbPinned("open"));
    p.clearPinnedVerbs();
    try t.expectEqual(@as(usize, 0), p.pinned_verbs.items.len);
}
