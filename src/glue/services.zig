//! The app's services beside the explorer model: quick search and the
//! launcher (search_glue), Settings effects (settings_glue), updates
//! (updater_glue), the global hotkey, the tray and the floating launcher
//! window. One per app, made by main after the Explorer; views reach it
//! through `Explorer.services`. `sync` follows the prefs (each frame),
//! `tick` / `nextDelay` drive their timers from the Explorer's tick.
const std = @import("std");
const myzig = @import("myzig");
const app = @import("../app/app.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
pub const search_glue = @import("search_glue.zig");
pub const settings_glue = @import("settings_glue.zig");
pub const updater_glue = @import("updater_glue.zig");
pub const hotkey_glue = @import("hotkey_glue.zig");
pub const tray_glue = @import("tray_glue.zig");
pub const launcher_window = @import("launcher_window.zig");
const Section = @import("../ui/settings/state.zig").Section;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Null in tests: no tray, hotkeys or popup window.
    app: ?*myzig.App = null,
    /// The running version ("0.5.0").
    version: []const u8 = "0.0.0",
    /// A release build: updates and shell integration apply.
    packaged: bool = false,
    update_source: ?updater_glue.Source = null,
    search: search_glue.Options = .{},
    settings: settings_glue.Options = .{},
    /// The tray icon (PNG bytes); the app's icon when empty.
    tray_icon: []const u8 = "",
};

pub const Services = struct {
    gpa: Allocator,
    ex: *Explorer,
    app: ?*myzig.App,
    version: []const u8,
    packaged: bool,
    search: search_glue.Search,
    settings: settings_glue.Settings,
    updates: updater_glue.Updates,
    hotkeys: hotkey_glue.Hotkeys,
    tray: tray_glue.TrayGlue,
    launcher_window: launcher_window.LauncherWindow,
    /// A window hidden to the tray (minimize to tray).
    hidden: bool = false,

    pub fn create(ex: *Explorer, o: Options) !*Services {
        const s = try ex.gpa.create(Services);
        s.* = .{
            .gpa = ex.gpa,
            .ex = ex,
            .app = o.app,
            .version = o.version,
            .packaged = o.packaged,
            .search = undefined,
            .settings = undefined,
            .updates = undefined,
            .hotkeys = .{ .backend = if (o.app) |a| hotkey_glue.Backend.ofApp(a) else null },
            .tray = .init(ex.gpa, o.app),
            .launcher_window = undefined,
        };
        s.search.init(ex, o.search);
        s.settings.init(ex, o.settings);
        s.updates.init(ex, .{ .current = o.version, .packaged = o.packaged, .source = o.update_source });
        s.launcher_window = .init(o.app, &s.search);
        s.tray.icon = o.tray_icon;
        s.tray.handler = .{ .ctx = s, .func = trayAction };
        s.hotkeys.on_press = .of(s, hotkeyPressed);
        if (o.app != null) s.search.focus = .{ .func = launcher_window.LauncherWindow.focusWin };
        s.updates.start();
        s.sync();
        return s;
    }

    pub fn destroy(s: *Services) void {
        s.launcher_window.deinit();
        s.tray.deinit();
        s.hotkeys.deinit();
        s.updates.deinit();
        s.settings.deinit();
        s.search.deinit();
        s.gpa.destroy(s);
    }

    /// Follows the prefs: indexing, the language, the hotkey, the tray,
    /// the popup window. Cheap when nothing changed.
    pub fn sync(s: *Services) void {
        const p = &s.ex.prefs;
        s.search.sync();
        s.settings.sync();
        s.hotkeys.sync(p);
        const up = s.updates.tray();
        s.tray.sync(p.minimize_to_tray, .{
            .quick_search = p.quick_search_enabled,
            .launcher_keys = hotkey_glue.keys(p.global_hotkey_combo),
            .update = up,
            .version = if (s.updates.u.available) |a| a.version else "",
        });
        s.launcher_window.sync();
    }

    pub fn nextDelay(s: *const Services, now: i64) ?u64 {
        const a = s.search.nextDelay(now);
        const b = s.updates.nextDelay(now);
        if (a == null) return b;
        if (b == null) return a;
        return @min(a.?, b.?);
    }

    /// The timer fired: true when something shown changed.
    pub fn tick(s: *Services, now: i64) bool {
        var changed = s.search.tick(now);
        changed = s.updates.tick(now) or changed;
        s.sync();
        return changed;
    }

    /// The app quits: a queued update goes in place, the MRU is saved.
    pub fn onQuit(s: *Services) void {
        s.updates.onQuit();
        s.search.saveMru();
    }

    // The launcher ---------------------------------------------------------------

    /// Alt+Space in a window, the tray, the hotkey: the popup toggles, or
    /// the window `w` (null: the primary) comes forward with the launcher.
    pub fn toggleLauncher(s: *Services, w: ?*Win) void {
        if (!s.ex.prefs.quick_search_enabled) return;
        if (s.launcher_window.floating() or s.search.launcher.open) {
            s.search.toggle();
        } else {
            if (w orelse search_glue.primaryWin(s.ex)) |x| s.showWin(x);
            s.search.open(null);
        }
        s.sync();
    }

    fn hotkeyPressed(s: *Services, _: void) void {
        s.toggleLauncher(null);
    }

    // Windows and the tray -----------------------------------------------------

    fn showWin(s: *Services, w: *Win) void {
        if (s.hidden) {
            s.hidden = false;
            s.search.setIdle(false);
        }
        launcher_window.LauncherWindow.focusWin(null, w);
    }

    /// Asked as window `w` closes: false keeps it (hidden to the tray when
    /// `minimize_to_tray` is on and it is the last window).
    pub fn closeRequest(s: *Services, w: *Win) bool {
        if (!s.ex.prefs.minimize_to_tray or s.ex.wins.items.len > 1 or s.app == null) return true;
        const native = w.native orelse return true;
        const nw: *myzig.Window = @ptrCast(@alignCast(native));
        nw.hide();
        s.hidden = true;
        s.search.setIdle(true);
        return false;
    }

    /// Opens Settings (at `section`) in the primary window.
    pub fn openSettings(s: *Services, section: ?Section) void {
        const w = search_glue.primaryWin(s.ex) orelse {
            s.ex.openWindow(.{ .initial_path = app.paths.settings_view }) catch {};
            if (section) |x| s.settings.request(x);
            return;
        };
        w.tabs.openSettings() catch {};
        if (section) |x| s.settings.request(x);
        s.showWin(w);
        s.ex.redraw();
    }

    fn trayAction(ctx: ?*anyopaque, a: tray_glue.Action) void {
        const s: *Services = @ptrCast(@alignCast(ctx.?));
        switch (a) {
            .open_app => if (search_glue.primaryWin(s.ex)) |w| s.showWin(w) else s.ex.openWindow(.{}) catch {},
            .new_window => s.ex.openWindow(.{}) catch {},
            .launcher => s.toggleLauncher(null),
            .update => switch (s.updates.tray().action) {
                .check => s.updates.checkNow(),
                .open_about => s.openSettings(.about),
                .install => s.updates.installNow(),
            },
            .settings => s.openSettings(null),
            .quit => if (s.ex.hooks.quit) |q| q(s.ex.hooks.ctx),
        }
        s.ex.redraw();
    }
};

test {
    _ = @import("services_test.zig");
    _ = @import("git_hooks.zig");
}
