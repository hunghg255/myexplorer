//! The service update banner and the release notes modal in a Tester.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const banners = @import("banners.zig");
const Harness = @import("../../glue/services_fixture.zig").Harness;
const Search = @import("../../glue/search_glue.zig").Search;

const t = std.testing;

const View = struct {
    h: *Harness,
    fn draw(v: *View, c: *ui.Context) void {
        root.applyTheme(v.h.f.ex, c);
        _ = c.open(.{ .width = .fill, .height = .fill, .background = c.theme.background }, null);
        banners.serviceUpdate(v.h.svc, c);
        c.end();
        banners.releaseNotes(v.h.svc, c);
    }
};

fn idle(s: *Search) bool {
    s.refreshStatus(false);
    return s.state() == .ready and !s.status_job;
}

test "service update banner shows and Later dismisses it" {
    defer theme.reset();
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    const s = &h.svc.search;
    try h.waitFor(s, idle);
    s.status.?.service_installed = true;
    s.status.?.service_update_available = true;
    s.next_status_ms = null;
    try t.expect(s.serviceUpdateBanner());
    var v: View = .{ .h = &h };
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(&v, View.draw), .{ .width = 900, .height = 600 });
    defer tr.deinit();
    tr.settle(0.2);
    try t.expect(tr.hasText("Update now"));
    try tr.clickText("Later");
    tr.settle(0.2);
    try t.expect(!s.serviceUpdateBanner());
    try t.expect(!tr.hasText("Update now"));
}

test "release notes modal shows the notes and closes" {
    defer theme.reset();
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    h.f.ex.prefs.quick_search_enabled = false;
    const up = &h.svc.updates;
    var v: View = .{ .h = &h };
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(&v, View.draw), .{ .width = 900, .height = 700 });
    defer tr.deinit();
    up.openReleaseNotes();
    tr.settle(0.4);
    try t.expect(tr.hasText("What's New in MyExplorer 0.5.0"));
    try t.expect(tr.containsText("No detailed release notes"));
    try tr.clickText("Close");
    tr.settle(0.4);
    try t.expect(!up.notes_open);
    try t.expect(!tr.hasText("What's New in MyExplorer 0.5.0"));

    up.u.available = .{ .version = "1.2.0", .notes = "## Bug Fixes\n\n- Fixed a crash when renaming", .url = "https://example.invalid/r", .can_install = false };
    up.openReleaseNotes();
    tr.settle(0.4);
    try t.expect(tr.hasText("What's New in MyExplorer 1.2.0"));
    try t.expect(tr.containsText("Fixed a crash when renaming"));
    try t.expect(tr.shortcut(.{ .key = ui.Shortcut.escape }));
    tr.settle(0.4);
    try t.expect(!up.notes_open);
}
