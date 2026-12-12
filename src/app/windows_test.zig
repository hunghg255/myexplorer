//! Tests of windows.zig (actions.test.tsx cross-window part, App.test.tsx relaunch + CLI).
const std = @import("std");
const t = std.testing;
const windows = @import("windows.zig");
const tabs = @import("tabs.zig");
const Fixture = @import("tabs_test.zig").Fixture;

test "registry: ids, cascade, focus, remove" {
    var r = try windows.Registry.init(t.allocator);
    defer r.deinit();
    const b = try r.open(.{ .focused_origin = .{ .x = 100, .y = 50 } });
    try t.expectEqualStrings("win-2", b);
    try t.expectEqual(@as(i32, 128), r.find(b).?.position.at.x);
    try t.expectEqualStrings("win-2", r.currentId());
    r.setFocused("main");
    try t.expectEqualStrings("main", r.currentId());
    r.remove("main");
    try t.expectEqualStrings("win-2", r.currentId());
    r.remove("win-2");
    const again = try r.focus("gone");
    try t.expectEqualStrings("main", again);
    try t.expect(r.find("main").?.is_primary);
    r.markPrimarySkipSessionRestore();
    try t.expect(r.find("main").?.skip_session_restore);
}

test "move tabs between windows; sole tab closes the source window" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var r = try windows.Registry.init(t.allocator);
    defer r.deinit();
    const win_b = try t.allocator.dupe(u8, try r.open(.{}));
    defer t.allocator.free(win_b);
    var a = try tabs.TabsStore.init(f.env(), .{ .initial_path = "C:\\a" });
    defer a.deinit();
    var b = try tabs.TabsStore.init(f.env(), .{ .window_id = win_b, .initial_path = "C:\\b" });
    defer b.deinit();
    try a.openNewTab("C:\\Users", null);
    const moving = a.tabs.items[1].id;
    try t.expect(try windows.moveTabToWindow(&r, &a, "main", &b, win_b, moving, null));
    try t.expectEqual(@as(usize, 1), a.tabs.items.len);
    try t.expectEqualStrings("C:\\Users", b.tabs.items[1].left.path);
    try t.expect(!try windows.moveTabToWindow(&r, &a, "main", &a, "main", a.tabs.items[0].id, null));
    b.closeAllTabs() catch {};
    const sole = b.tabs.items[0].id;
    try t.expect(try windows.moveTabToWindow(&r, &b, win_b, &a, "main", sole, null));
    try t.expectEqual(@as(usize, 2), a.tabs.items.len);
    try t.expect(r.find(win_b) == null);
    try t.expectEqualStrings("main", r.currentId());

    // Detach to a new window and hand the tab over.
    const id = (try windows.moveTabToNewWindow(&r, &a, a.tabs.items[1].id, .{ .at = .{ .x = 5, .y = 6 } })).?;
    var tab = r.takeInitialTab(id).?;
    defer tab.deinit(t.allocator);
    try t.expect(r.takeInitialTab(id) == null);
}

fn expectTarget(want: []const u8, select: bool, args: []const []const u8) !void {
    const got = (try windows.parseLaunchTarget(t.allocator, args, "F:\\work")).?;
    defer t.allocator.free(got.path);
    try t.expectEqualStrings(want, got.path);
    try t.expectEqual(select, got.select);
}

test "parse launch target" {
    try expectTarget("C:\\Users\\me\\file.txt", true, &.{"/select,\"C:\\Users\\me\\file.txt\""});
    try expectTarget("F:\\work\\sub\\doc.md", true, &.{ "/select", "sub\\doc.md" });
    try expectTarget("C:\\Dir\\MyFolder", true, &.{"--select=C:\\Dir\\MyFolder"});
    try expectTarget("C:\\x", true, &.{"/SELECT:C:\\x"});
    try expectTarget("C:\\x", true, &.{"-select,C:\\x"});
    try expectTarget("C:\\Users\\me\\My File.txt", false, &.{"file:///C:/Users/me/My%20File.txt"});
    try expectTarget("\\\\server\\share\\a", false, &.{"file://server/share/a"});
    try expectTarget("C:\\Users\\me\\Downloads", false, &.{ "--flag", "/n", "C:\\Users\\me\\Downloads" });
    try expectTarget("F:\\work\\rel", false, &.{"\"rel\""});
    try t.expect((try windows.parseLaunchTarget(t.allocator, &.{ "--x", "  " }, "F:\\")) == null);
}

test "relaunch coordinator (App.test.tsx)" {
    var c: windows.RelaunchCoordinator = .{ .defer_ms = 25 };
    var now: i64 = 1000;
    // Hidden + multi-window + bare relaunch: only restore.
    c.handleReopen(now, false);
    now += 5;
    var s = c.handleSecondInstance(now, false, false, false);
    try t.expectEqualSlices(windows.Relaunch, &.{.show}, s.slice());
    try t.expect(!c.tick(now + 40));
    // Visible + multi-window: a second window.
    now += 500;
    c.handleReopen(now, true);
    now += 5;
    s = c.handleSecondInstance(now, true, false, false);
    try t.expectEqualSlices(windows.Relaunch, &.{.new_window}, s.slice());
    // Hidden + folder path: opens in the restored window.
    now += 500;
    c.handleReopen(now, false);
    now += 5;
    s = c.handleSecondInstance(now, false, false, true);
    try t.expectEqualSlices(windows.Relaunch, &.{.target_in_active}, s.slice());
    // Visible + single-window: show + new tab.
    now += 500;
    c.handleReopen(now, true);
    now += 5;
    s = c.handleSecondInstance(now, true, true, false);
    try t.expectEqualSlices(windows.Relaunch, &.{ .show, .new_tab }, s.slice());
    // Lag: second instance after the reopen fired still shows only.
    now += 500;
    c.handleReopen(now, false);
    try t.expect(c.tick(now + 40));
    now += 40;
    s = c.handleSecondInstance(now, true, false, false);
    try t.expectEqualSlices(windows.Relaunch, &.{.show}, s.slice());
    // A reopen right after a second instance is ignored.
    c.handleReopen(now + 10, false);
    try t.expect(!c.tick(now + 100));
    // Standalone reopen.
    now += 500;
    c.handleReopen(now, false);
    try t.expect(!c.tick(now + 10));
    try t.expect(c.tick(now + 25));
}
