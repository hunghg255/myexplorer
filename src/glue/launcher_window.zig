//! The floating Quick Launcher (`floating_launcher`): a borderless popup
//! window of its own (712 x 562, on top, out of the taskbar) showing the
//! launcher above any app without the explorer window. It shows while the
//! launcher is open and hides when it closes, loses the keyboard (blur)
//! or Esc is pressed; it is made once and kept hidden after.
const std = @import("std");
const myzig = @import("myzig");
const L = @import("../i18n/i18n.zig").L;
const Search = @import("search_glue.zig").Search;
const Win = @import("window.zig").Win;
const launcher_ui = @import("../ui/launcher/launcher.zig");

pub const LauncherWindow = struct {
    app: ?*myzig.App = null,
    search: *Search,
    win: ?*myzig.Window = null,
    shown: bool = false,

    pub fn init(a: ?*myzig.App, s: *Search) LauncherWindow {
        return .{ .app = a, .search = s };
    }

    pub fn deinit(lw: *LauncherWindow) void {
        if (lw.win) |w| {
            lw.win = null;
            w.close();
        }
    }

    /// Whether the launcher goes to its own window (else the modal).
    pub fn floating(lw: *const LauncherWindow) bool {
        return lw.search.ex.prefs.floating_launcher and lw.app != null;
    }

    /// Shows or hides the window as the launcher opens and closes.
    pub fn sync(lw: *LauncherWindow) void {
        const want = lw.search.launcher.open and lw.floating();
        if (want == lw.shown) {
            if (lw.win) |w| if (want) w.redraw();
            return;
        }
        if (want) lw.show() else lw.hide();
    }

    fn show(lw: *LauncherWindow) void {
        const a = lw.app orelse return;
        if (lw.win) |w| {
            w.center();
            w.show();
            w.focus();
            lw.shown = true;
            return;
        }
        lw.win = a.newWindow(.{
            .title = L.app.text(.quickLauncherTitle),
            .width = launcher_ui.window_width,
            .height = launcher_ui.window_height,
            .min_width = launcher_ui.window_width,
            .min_height = launcher_ui.window_height,
            .resizable = false,
            .title_bar = .hidden,
            .hide_window_buttons = true,
            .skip_taskbar = true,
            .always_on_top = true,
            .on_event = .of(lw, onEvent),
            .on_close = .{ .ctx = lw, .func = onClose },
            .content = .{ .view = .init(lw.search, launcher_ui.windowView) },
        }) catch |e| {
            std.log.warn("launcher window: {s}", .{@errorName(e)});
            // No popup: the launcher opens over the window instead.
            return;
        };
        lw.shown = true;
        if (lw.win) |w| w.focus();
    }

    fn hide(lw: *LauncherWindow) void {
        lw.shown = false;
        if (lw.win) |w| w.hide();
    }

    fn onEvent(lw: *LauncherWindow, _: *myzig.Window, e: myzig.WindowEvent) void {
        if (e == .blur and lw.shown) lw.search.close();
    }

    fn onClose(ctx: *anyopaque, _: *myzig.Window) void {
        const lw: *LauncherWindow = @ptrCast(@alignCast(ctx));
        lw.win = null;
        lw.shown = false;
        lw.search.close();
    }

    /// Brings an explorer window forward after a launcher action.
    pub fn focusWin(ctx: ?*anyopaque, w: *Win) void {
        const native = w.native orelse return;
        const nw: *myzig.Window = @ptrCast(@alignCast(native));
        _ = ctx;
        nw.show();
        nw.focus();
    }
};
