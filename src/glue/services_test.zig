//! Services without an app: the launcher toggles over the window, Settings
//! opens at a section, close requests pass through, the tray actions and
//! the timers.
const std = @import("std");
const app = @import("../app/app.zig");
const Harness = @import("services_fixture.zig").Harness;

const t = std.testing;

test "launcher toggles over the window and settings open at a section" {
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    const s = h.svc;
    h.f.ex.prefs.floating_launcher = false;
    s.toggleLauncher(null);
    try t.expect(s.search.launcher.open);
    s.toggleLauncher(h.f.w);
    try t.expect(!s.search.launcher.open);

    h.f.ex.prefs.quick_search_enabled = false;
    s.sync();
    s.toggleLauncher(null);
    try t.expect(!s.search.launcher.open);

    s.openSettings(.git);
    try t.expectEqualStrings(app.paths.settings_view, h.f.w.tabs.currentPath());
    try t.expectEqual(@as(?@import("../ui/settings/state.zig").Section, .git), s.settings.view.requested);

    // No app: closing is never held back for the tray.
    h.f.ex.prefs.minimize_to_tray = true;
    try t.expect(s.closeRequest(h.f.w));
    try t.expectEqual(@as(?u64, null), s.nextDelay(h.f.ex.now()));
    s.onQuit();
}

test "every service compiles" {
    const services = @import("services.zig");
    inline for (.{
        services,
        services.Services,
        services.search_glue,
        services.search_glue.Search,
        @import("search_run.zig"),
        services.settings_glue,
        services.settings_glue.Settings,
        services.updater_glue,
        services.updater_glue.Updates,
        services.hotkey_glue,
        services.hotkey_glue.Hotkeys,
        services.tray_glue,
        services.tray_glue.TrayGlue,
        services.launcher_window,
        services.launcher_window.LauncherWindow,
        @import("git_hooks.zig"),
        @import("../ui/settings/settings.zig"),
        @import("../ui/launcher/launcher.zig"),
        @import("../ui/banners/banners.zig"),
    }) |T| std.testing.refAllDecls(T);
}
