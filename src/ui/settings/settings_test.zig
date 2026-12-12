//! Settings in a Tester: the nav switches sections, chips and buttons
//! change the prefs, "Find a setting" filters across sections, and a
//! requested section opens. No window, no shell probes.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const settings = @import("settings.zig");
const Harness = @import("../../glue/services_fixture.zig").Harness;
const settings_glue = @import("../../glue/settings_glue.zig");

const t = std.testing;

const View = struct {
    h: *Harness,
    fn draw(v: *View, c: *ui.Context) void {
        root.applyTheme(v.h.f.ex, c);
        settings.view(v.h.svc, v.h.f.w, c);
    }
};

const FakeGit = struct {
    cleared: usize = 0,
    probed: usize = 0,
    fn info(_: ?*anyopaque) settings_glue.GitInfo {
        return .{ .available = true, .version = "2.45.1", .path = "C:\\Git\\cmd\\git.exe" };
    }
    fn reprobe(ctx: ?*anyopaque, _: []const u8) void {
        const g: *FakeGit = @ptrCast(@alignCast(ctx.?));
        g.probed += 1;
    }
    fn clear(ctx: ?*anyopaque) void {
        const g: *FakeGit = @ptrCast(@alignCast(ctx.?));
        g.cleared += 1;
    }
};

fn setup(h: *Harness, git: *FakeGit) !void {
    try h.init(.{ .settings = .{ .git = .{ .ctx = git, .info = FakeGit.info, .reprobe = FakeGit.reprobe, .clear_cache = FakeGit.clear } } });
    h.svc.ex.prefs.quick_search_enabled = false;
    h.svc.search.sync();
}

test "settings nav shows each section and chips change the prefs" {
    defer theme.reset();
    var git: FakeGit = .{};
    var h: Harness = undefined;
    try setup(&h, &git);
    defer h.deinit();
    var v: View = .{ .h = &h };
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(&v, View.draw), .{ .width = 1100, .height = 1800 });
    defer tr.deinit();
    tr.settle(0.3);
    try t.expect(tr.hasText("Restore tabs on startup"));
    try tr.clickText("Desktop");
    tr.settle(0.2);
    try t.expectEqual(.desktop, h.f.ex.prefs.default_open_location);

    try tr.clickText("Appearance");
    tr.settle(0.3);
    try t.expect(tr.hasText("Accent color"));
    try tr.clickText("Dark");
    tr.settle(0.2);
    try t.expectEqual(.dark, h.f.ex.prefs.theme);
    try tr.clickText("Solid");
    tr.settle(0.2);
    try t.expectEqual(.none, h.f.ex.prefs.window_backdrop);
    try tr.clickText("16");
    tr.settle(0.2);
    try t.expectEqual(@as(u8, 16), h.f.ex.prefs.font_size);
    try tr.clickText("System default");
    tr.settle(0.2);
    try t.expectEqualStrings("system", h.f.ex.prefs.font_family);
    try t.expectEqual(@as(?[]const u8, null), settings_glue.fontFamily(&h.f.ex.prefs));

    try tr.clickText("Files & folders");
    tr.settle(0.3);
    try t.expect(tr.hasText("Windows Quick Access sync"));
    try t.expect(tr.containsText("No pinned extensions yet"));

    try tr.clickText("Shortcuts");
    tr.settle(0.3);
    try t.expect(tr.hasText("Keyboard shortcuts"));

    try tr.clickText("Search & Launcher");
    tr.settle(0.3);
    try t.expect(tr.hasText("Floating launcher window"));

    try tr.clickText("Disk Space Analyzer");
    tr.settle(0.3);
    try tr.clickText("Files");
    tr.settle(0.2);
    try t.expectEqual(.files, h.f.ex.prefs.disk_tree_metric);
    try t.expect(tr.hasText("Most files"));

    try tr.clickText("Git");
    tr.settle(0.3);
    try t.expect(tr.hasText("Git 2.45.1"));
    try tr.clickText("10s");
    tr.settle(0.2);
    try t.expectEqual(@as(u8, 10), h.f.ex.prefs.git_timeout_secs);
    try tr.clickText("Clear cache");
    tr.settle(0.2);
    try t.expectEqual(@as(usize, 1), git.cleared);
    try tr.clickText("Detect");
    try t.expectEqual(@as(usize, 1), git.probed);

    try tr.clickText("About");
    tr.settle(0.3);
    try t.expect(tr.hasText("Software updates"));
    try t.expect(tr.hasText("Automatic updates are only available in packaged release builds."));
}

test "find a setting filters across sections and shows the empty state" {
    defer theme.reset();
    var git: FakeGit = .{};
    var h: Harness = undefined;
    try setup(&h, &git);
    defer h.deinit();
    var v: View = .{ .h = &h };
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(&v, View.draw), .{ .width = 1100, .height = 900 });
    defer tr.deinit();
    tr.settle(0.3);
    h.svc.settings.view.query.set("tray");
    tr.settle(0.3);
    try t.expect(tr.hasText("Search results"));
    // The tray row shows in General and in Search & Launcher.
    try t.expect(tr.hasText("Keep running in background after closing window"));
    try t.expect(!tr.hasText("Accent color"));
    h.svc.settings.view.query.set("zzzz nothing");
    tr.settle(0.3);
    try t.expect(tr.hasText("No matching settings"));
    h.svc.settings.view.query.clear();
    h.svc.openSettings(.about);
    tr.settle(0.3);
    try t.expectEqual(settings.Section.about, h.svc.settings.view.section);
    try t.expect(tr.hasText("Application & environment"));
}
