//! Tests of session.zig.
const std = @import("std");
const t = std.testing;
const tabs = @import("tabs.zig");
const session = @import("session.zig");
const Fixture = @import("tabs_test.zig").Fixture;

test "payload skips transient tabs and maps transient sides home" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .is_primary = true, .initial_path = "C:\\a" });
    defer s.deinit();
    try s.openNewTab("archive://C:\\x.zip|", null);
    try s.openNewTab("C:\\b", null);
    try s.toggleDualPane();
    try s.navigate("tag://red", .right, .{});
    s.setActivePane(.left);
    const text = (try session.buildPayload(t.allocator, &s)).?;
    defer t.allocator.free(text);
    try t.expectEqualStrings(
        \\{"tabs":[{"pinned":false,"dualPane":false,"activePane":"left","leftPath":"C:\\a","rightPath":"C:\\Users\\me"},{"pinned":false,"dualPane":true,"activePane":"left","leftPath":"C:\\b","rightPath":"tag://red"}],"activeIndex":1}
    , text);
}

test "pending write follows the restore pref" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .is_primary = true, .initial_path = "archive://C:\\x.zip|" });
    defer s.deinit();
    try t.expect(try session.pendingWrite(t.allocator, &s) == .skip);
    f.prefs.restore_tabs_on_startup = false;
    try t.expect(try session.pendingWrite(t.allocator, &s) == .remove);
    try t.expect((try session.flush(t.allocator, &s)).? == .remove);
}

test "flush writes only after user changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .is_primary = true });
    defer s.deinit();
    try t.expect((try session.flush(t.allocator, &s)) == null);
    try s.openNewTab("C:\\b", null);
    const w = (try session.flush(t.allocator, &s)).?;
    defer t.allocator.free(w.text);
    try t.expect(std.mem.indexOf(u8, w.text, "C:\\\\b") != null);
}

test "restore validates folders, caps and clamps" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .is_primary = true });
    defer s.deinit();
    const text =
        \\{"activeIndex":9.7,"tabs":[
        \\ {"leftPath":"C:\\a","pinned":true},
        \\ {"leftPath":"C:\\gone"},
        \\ {"leftPath":"trash://","dualPane":true,"activePane":"right","rightPath":"c:\\B"},
        \\ {"leftPath":"archive://C:\\x.zip|","rightPath":"C:\\b"},
        \\ {"leftPath":"   "}, 7]}
    ;
    try t.expect(try session.restoreBlocking(&s, text));
    try t.expectEqual(@as(usize, 6), s.tabs.items.len);
    const want = [_][]const u8{ "C:\\a", "home://", "trash://", "home://", "home://", "home://" };
    for (want, s.tabs.items) |w, tab| try t.expectEqualStrings(w, tab.left.path);
    try t.expect(s.tabs.items[0].pinned);
    try t.expectEqualStrings("c:\\B", s.tabs.items[2].right.path);
    try t.expectEqual(tabs.PaneId.right, s.tabs.items[2].active_pane);
    try t.expectEqualStrings("C:\\Users\\me", s.tabs.items[3].right.path);
    try t.expectEqual(s.tabs.items[5].id, s.active_tab_id);
}

test "restore is skipped after user changes, bad text, or non-primary" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .is_primary = true });
    defer s.deinit();
    try t.expect(!try session.restoreBlocking(&s, "nope"));
    try t.expect(!try session.restoreBlocking(&s, "{\"tabs\":[]}"));
    try s.openNewTab("C:\\b", null);
    try t.expect(!try session.restoreBlocking(&s, "{\"tabs\":[{\"leftPath\":\"C:\\\\a\"}]}"));
    var w = try tabs.TabsStore.init(f.env(), .{});
    defer w.deinit();
    try t.expect(!try session.restoreBlocking(&w, "{\"tabs\":[{\"leftPath\":\"C:\\\\a\"}]}"));
}

test "restore caps at 24 tabs" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try tabs.TabsStore.init(f.env(), .{ .is_primary = true });
    defer s.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(t.allocator);
    try buf.appendSlice(t.allocator, "{\"tabs\":[");
    for (0..30) |i| try buf.appendSlice(t.allocator, if (i == 0) "{}" else ",{}");
    try buf.appendSlice(t.allocator, "]}");
    try t.expect(try session.restoreBlocking(&s, buf.items));
    try t.expectEqual(@as(usize, 24), s.tabs.items.len);
    try t.expectEqual(s.tabs.items[0].id, s.active_tab_id);
}
