//! Tests of tabs.zig and tabs_ops.zig.
const std = @import("std");
const t = std.testing;
const tabs = @import("tabs.zig");
const prefs_mod = @import("prefs.zig");
const layouts_mod = @import("folder_layouts.zig");
const shared_mod = @import("shared.zig");
const listing = @import("listing.zig");
const FakeBackend = @import("fake_backend.zig").FakeBackend;

pub const Fixture = struct {
    fake: FakeBackend,
    prefs: prefs_mod.Prefs,
    layouts: layouts_mod.FolderLayouts,
    shared: shared_mod.Shared,

    pub fn init(f: *Fixture) !void {
        const gpa = t.allocator;
        f.fake = FakeBackend.init(gpa);
        f.prefs = try prefs_mod.Prefs.init(gpa, &.{});
        f.layouts = try layouts_mod.FolderLayouts.init(gpa, "C:\\Users\\me\\Downloads");
        f.shared = shared_mod.Shared.init(gpa);
        for ([_][]const u8{ "C:\\", "C:\\Users", "C:\\Users\\me", "C:\\a", "C:\\a\\sub", "C:\\b" }) |p| try f.fake.add(p, true, 0);
        for ([_][]const u8{ "C:\\a\\1.txt", "C:\\a\\2.txt", "C:\\a\\3.txt", "C:\\a\\4.txt" }) |p| try f.fake.add(p, false, 5);
    }

    pub fn deinit(f: *Fixture) void {
        f.fake.deinit();
        f.prefs.deinit();
        f.layouts.deinit();
        f.shared.deinit();
    }

    pub fn env(f: *Fixture) tabs.Env {
        return .{ .gpa = t.allocator, .backend = f.fake.backendIface(), .prefs = &f.prefs, .layouts = &f.layouts, .shared = &f.shared };
    }
};

fn loadPane(s: *tabs.TabsStore, id: tabs.PaneId) !void {
    const p = s.paneState(id);
    const v = &s.views[@backingInt(id)];
    const key = listing.Key.of(p.path, false, 0, 0);
    _ = v.begin(key);
    v.apply(t.allocator, key, listing.load(t.allocator, s.env.backend, p.path, false, &.{}, &.{}));
    try v.reorder(t.allocator, p.search_query, false, .{});
}

fn paths(s: *tabs.TabsStore, buf: [][]const u8) [][]const u8 {
    for (s.tabs.items, 0..) |tab, i| buf[i] = tab.left.path;
    return buf[0..s.tabs.items.len];
}

fn expectTabs(s: *tabs.TabsStore, want: []const []const u8) !void {
    try t.expectEqual(want.len, s.tabs.items.len);
    for (want, s.tabs.items) |w, tab| try t.expectEqualStrings(w, tab.left.path);
}

test "navigation, history, up, recent" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\a", .is_primary = true });
    defer s.deinit();
    try s.navigate("  C:\\a\\sub ", null, .{});
    try t.expectEqualStrings("C:\\a\\sub", s.currentPath());
    try t.expect(s.canGoBack(null));
    try s.goUp(null);
    try t.expectEqualStrings("C:\\a", s.currentPath());
    try s.goBack(null);
    try t.expectEqualStrings("C:\\a\\sub", s.currentPath());
    try s.goForward(null);
    try t.expectEqualStrings("C:\\a", s.currentPath());
    try t.expectEqualStrings("C:\\a", s.recent.items[0]);
    try s.navigate("home://", null, .{});
    try t.expectEqualStrings("C:\\a", s.recent.items[0]);
    try t.expect(!s.canGoUp(null));
    try s.navigate("archive://C:\\a\\x.zip|in/deep", null, .{});
    try s.goUp(null);
    try t.expectEqualStrings("archive://C:\\a\\x.zip|in", s.currentPath());
    try s.goUp(null);
    try s.goUp(null);
    try t.expectEqualStrings("C:\\a", s.currentPath());
    _ = try f.shared.setWsl(&.{.{ .name = "Ubuntu", .path = "\\\\wsl$\\Ubuntu" }});
    try s.navigate("\\\\wsl$\\Ubuntu", null, .{});
    try s.goUp(null);
    try t.expectEqualStrings("linux://", s.currentPath());
    try t.expect(s.session_pending);
    try t.expect(!s.sessionSaveDue(1000));
    try t.expect(!s.sessionSaveDue(1100));
    try t.expect(s.sessionSaveDue(1150));
}

test "selection model" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\a" });
    defer s.deinit();
    try loadPane(&s, .left);
    const vis = s.visibleEntries(null);
    try t.expectEqual(@as(usize, 5), vis.len);
    try t.expectEqualStrings("sub", vis[0].name);
    try s.moveSelection(1, false, null);
    try t.expectEqualStrings("C:\\a\\sub", s.currentPane().focus.?);
    try s.moveSelection(2, true, null);
    try t.expectEqual(@as(usize, 3), s.currentPane().selected.items.len);
    try s.selectEdge(true, false, null);
    try t.expectEqualStrings("C:\\a\\4.txt", s.currentPane().selected.items[0]);
    try s.moveSelection(10, false, null);
    try t.expectEqualStrings("C:\\a\\4.txt", s.currentPane().focus.?);
    try s.toggleSelect("C:\\a\\1.txt", null);
    try t.expectEqual(@as(usize, 2), s.currentPane().selected.items.len);
    try s.selectRange("C:\\a\\2.txt", null, false);
    try t.expectEqual(@as(usize, 2), s.currentPane().selected.items.len);
    try s.selectAll();
    try t.expectEqual(@as(usize, 5), s.currentPane().selected.items.len);
    const sel = try s.selectedEntries(t.allocator);
    defer t.allocator.free(sel);
    try t.expectEqual(@as(usize, 5), sel.len);
    try t.expectEqualStrings("4.txt", s.primarySelectedEntry().?.name);
    try s.removePathsFromSelection(&.{"c:\\a\\4.TXT"});
    try t.expectEqual(@as(usize, 4), s.currentPane().selected.items.len);
    s.clearSelection(null);
    try t.expect(s.primarySelectedEntry() == null);
    try s.selectRange("C:\\nowhere", null, false);
    try t.expectEqualStrings("C:\\nowhere", s.currentPane().selected.items[0]);
}

test "batch tab close respecting pinned tabs (actions.test.tsx)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\Tab1", .is_primary = true, .skip_session_restore = true });
    defer s.deinit();
    for ([_][]const u8{ "C:\\Tab2", "C:\\Tab3", "C:\\Tab4", "C:\\Tab5" }) |p| try s.openNewTab(p, null);
    const ids = [5]u32{ s.tabs.items[0].id, s.tabs.items[1].id, s.tabs.items[2].id, s.tabs.items[3].id, s.tabs.items[4].id };
    s.togglePinTab(ids[0]);
    s.reorderTab(ids[4], 1);
    try expectTabs(&s, &.{ "C:\\Tab1", "C:\\Tab5", "C:\\Tab2", "C:\\Tab3", "C:\\Tab4" });
    s.reorderTab(ids[4], 5);
    try expectTabs(&s, &.{ "C:\\Tab1", "C:\\Tab2", "C:\\Tab3", "C:\\Tab4", "C:\\Tab5" });
    try s.closeTabsToRight(ids[2]);
    try expectTabs(&s, &.{ "C:\\Tab1", "C:\\Tab2", "C:\\Tab3" });
    try t.expect(s.canReopenClosedTab());
    try s.reopenClosedTab();
    var found = false;
    for (s.tabs.items) |tab| found = found or std.mem.eql(u8, tab.left.path, "C:\\Tab5");
    try t.expect(found);
    try s.closeTabsToLeft(ids[2]);
    try expectTabs(&s, &.{ "C:\\Tab1", "C:\\Tab3", "C:\\Tab5" });
    try s.closeOtherTabs(ids[2]);
    try expectTabs(&s, &.{ "C:\\Tab1", "C:\\Tab3" });
    try s.closeAllTabs();
    try expectTabs(&s, &.{"C:\\Tab1"});
    s.togglePinTab(ids[0]);
    try s.closeAllTabs();
    try expectTabs(&s, &.{"home://"});
    try s.closeTab(s.tabs.items[0].id);
    try t.expectEqual(@as(usize, 1), s.tabs.items.len);
}

test "settings, disktree, duplicate, detach/adopt" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\a" });
    defer s.deinit();
    try s.openSettings();
    try t.expect(s.settingsOpen());
    const settings_id = s.active_tab_id;
    s.selectTab(s.tabs.items[0].id);
    try s.openSettings();
    try t.expectEqual(settings_id, s.active_tab_id);
    try s.closeSettings();
    try t.expectEqual(@as(usize, 1), s.tabs.items.len);
    try t.expectEqual(@as(usize, 0), s.closed.items.len); // a settings tab is not remembered
    try s.openDiskTree(null);
    try t.expectEqual(@as(usize, 1), s.tabs.items.len); // disabled
    f.prefs.disk_tree_enabled = true;
    try s.openDiskTree(null);
    try t.expectEqualStrings("disktree://C:\\a", s.currentPath());
    try s.closeOwnDiskTreeTabs();
    try t.expectEqual(@as(usize, 1), s.tabs.items.len);
    try s.duplicateTab(s.tabs.items[0].id);
    try t.expectEqual(@as(usize, 2), s.tabs.items.len);
    var other = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\b" });
    defer other.deinit();
    const moved = (try s.detachTab(s.tabs.items[1].id, .{})).?;
    _ = try other.adoptTab(moved, null);
    try expectTabs(&other, &.{ "C:\\b", "C:\\a" });
    try t.expect((try s.detachTab(s.tabs.items[0].id, .{})) == null);
}

test "dual pane merge, split, swap, sync" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\a" });
    defer s.deinit();
    try s.toggleDualPane();
    try t.expectEqualStrings("C:\\a", s.paneState(.right).path);
    try s.navigate("C:\\b", .right, .{});
    try t.expectEqual(tabs.PaneId.right, s.activePane());
    s.swapDualPanes();
    try t.expectEqualStrings("C:\\b", s.paneState(.left).path);
    try s.syncPaneToOther(.left);
    try t.expectEqualStrings("C:\\b", s.paneState(.right).path);
    try s.toggleDualPane();
    try t.expectEqual(tabs.PaneId.left, s.activePane());
    try s.openNewTab("C:\\a\\sub", null);
    const src = s.active_tab_id;
    const dst = s.tabs.items[0].id;
    try t.expect(try s.mergeTabIntoDualPane(src, dst, .right));
    try t.expectEqual(@as(usize, 1), s.tabs.items.len);
    try t.expectEqualStrings("C:\\a\\sub", s.paneState(.right).path);
    const titles = s.title(dst);
    try t.expectEqualStrings("b", titles[0].folder);
    try t.expectEqualStrings("sub", titles[1].?.folder);
    try t.expect(try s.splitPaneToNewTab(.right, null));
    try expectTabs(&s, &.{ "C:\\b", "C:\\a\\sub" });
    try t.expect(!s.tabs.items[0].dual_pane);
}

test "search scope follows quick search pref" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\a" });
    defer s.deinit();
    try s.setSearchQuery("x");
    s.setSearchScope(.global, null);
    try t.expect(s.isGlobalSearch(null));
    try t.expectEqual(layouts_mod.ViewMode.details, s.layout(null).view_mode);
    f.prefs.quick_search_enabled = false;
    try t.expect(!s.isGlobalSearch(null));
    s.setSearchScope(.global, null);
    try t.expectEqual(tabs.SearchScope.folder, s.currentPane().search_scope);
    try s.navigate("C:\\a", null, .{});
    try t.expectEqualStrings("", s.currentPane().search_query);
    var buf: [4][]const u8 = undefined;
    _ = paths(&s, &buf);
}
