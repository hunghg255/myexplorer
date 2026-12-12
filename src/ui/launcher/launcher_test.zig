//! The Quick Launcher in a Tester, over the window (not floating): the
//! calculator, Tab cycling the scope, the file index of the temp dir with
//! Shift+Enter revealing a hit, and Esc closing. No window, no launches.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const launcher = @import("launcher.zig");
const Harness = @import("../../glue/services_fixture.zig").Harness;
const Search = @import("../../glue/search_glue.zig").Search;

const t = std.testing;

const View = struct {
    h: *Harness,
    fn draw(v: *View, c: *ui.Context) void {
        root.applyTheme(v.h.f.ex, c);
        _ = c.open(.{ .width = .fill, .height = .fill, .background = c.theme.background }, null);
        c.end();
        launcher.modal(&v.h.svc.search, v.h.f.w, c);
    }
};

fn ready(s: *Search) bool {
    s.refreshStatus(false);
    return s.state() == .ready;
}

fn settled(s: *Search) bool {
    return !s.searching();
}

test "launcher calculates, cycles the scope and closes on Esc" {
    defer theme.reset();
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    h.f.ex.prefs.floating_launcher = false;
    const s = &h.svc.search;
    var v: View = .{ .h = &h };
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(&v, View.draw), .{ .width = 900, .height = 640 });
    defer tr.deinit();
    s.open(null);
    tr.settle(0.4);
    try t.expect(tr.hasText("All"));
    tr.typeText("=6*7");
    tr.settle(0.2);
    try t.expectEqualStrings("=6*7", s.launcher.query.items);
    try t.expect(tr.containsText("42"));
    tr.key(.tab);
    tr.settle(0.1);
    try t.expectEqual(.apps, s.launcher.scope);
    tr.key(.tab);
    tr.settle(0.1);
    try t.expectEqual(.files, s.launcher.scope);
    tr.key(.escape);
    tr.settle(0.4);
    try t.expect(!s.launcher.open);
}

test "launcher finds an indexed file and Shift+Enter reveals it" {
    defer theme.reset();
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    h.f.ex.prefs.floating_launcher = false;
    try h.f.tmp.dir.createDirPath(t.io, "reports");
    try h.f.tmp.dir.writeFile(t.io, .{ .sub_path = "reports/alpha_quarterly.txt", .data = "x" });
    const s = &h.svc.search;
    s.rebuildIndex();
    try h.waitFor(s, ready);
    var v: View = .{ .h = &h };
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(&v, View.draw), .{ .width = 900, .height = 640 });
    defer tr.deinit();
    s.open(.files);
    tr.settle(0.3);
    s.view.input.set("alpha_quarterly");
    s.setQuery("alpha_quarterly");
    try h.waitFor(s, settled);
    tr.settle(0.3);
    try t.expect(tr.hasText("alpha_quarterly.txt"));
    try t.expect(s.items().len > 0);
    try t.expect(tr.shortcut(.{ .key = ui.Shortcut.enter, .shift = true }));
    tr.settle(0.3);
    try t.expect(!s.launcher.open);
    // Revealed: the window shows the file's folder with it selected.
    try t.expect(std.mem.endsWith(u8, h.f.w.tabs.currentPath(), "reports"));
}
