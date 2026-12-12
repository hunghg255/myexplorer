//! The explorer window's view: applies the theme from the preferences,
//! then lays out the title bar, the address bar, the sidebar beside the
//! main area (command bar, panes, details pane, status bar) and the
//! overlays (dialogs, toasts, drag ghost). Each frame starts with
//! `Win.sync`, which starts listing loads and reorders entries.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../app/app.zig");
const glue = @import("../glue/glue.zig");
const theme = @import("theme.zig");
const shell = @import("shell/shell.zig");
const sidebar = @import("sidebar/sidebar.zig");
const files = @import("files/files.zig");
const split = @import("widgets/split.zig");
const disktree = @import("disktree/disktree.zig");
const settings_ui = @import("settings/settings.zig");
const launcher_ui = @import("launcher/launcher.zig");
const banners = @import("banners/banners.zig");
const settings_glue = @import("../glue/settings_glue.zig");
const sys_icon = @import("files/sys_icon.zig");
const trash_view = @import("trash/trash.zig");
const Win = glue.Win;

pub const shell_mod = shell;
pub const files_mod = files;
pub const sidebar_mod = sidebar;

/// The theme options of the preferences.
pub fn themeOptions(ex: *const glue.Explorer) theme.Options {
    const p = &ex.prefs;
    return .{
        .preference = switch (p.theme) {
            .system => .system,
            .light => .light,
            .dark => .dark,
            .@"dark-gray" => .dark_gray,
        },
        .accent = switch (p.accent) {
            inline else => |a| @field(theme.Accent, @tagName(a)),
        },
        .system_dark = ex.system_dark,
        .font_size = @floatFromInt(p.font_size),
        .backdrop = switch (p.window_backdrop) {
            .none => .solid,
            .window => .mica,
            .sidebar => .mica_alt,
        },
        .density = if (p.compact_view) .compact else .normal,
    };
}

var look: theme.Active = .{};
var look_sig: u64 = 0;

/// Applies the look of the preferences (rebuilt when they change).
pub fn applyTheme(ex: *const glue.Explorer, c: *ui.Context) void {
    const o = themeOptions(ex);
    const sig = std.hash.Wyhash.hash(0, std.mem.asBytes(&o));
    if (sig != look_sig or look_sig == 0) {
        look = theme.build(o);
        look_sig = sig;
    }
    look.theme.font = settings_glue.fontFamily(&ex.prefs);
    theme.apply(c, &look);
}

/// The window's whole view.
pub fn view(w: *Win, c: *ui.Context) void {
    w.sync();
    applyTheme(w.ex, c);
    if (w.ex.services) |s| s.sync();
    const th = c.theme;
    w.view.beginTargets();
    _ = c.open(.{ .width = .fill, .height = .fill, .background = th.background.alpha(theme.active(c).materials.background) }, "window");
    shell.title_bar.view(w, c);
    shell.address_bar.view(w, c);
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = theme.tokens(c).sidebar_border }, .none, null);
    const ex = w.ex;
    var sp = split.split(c, &ex.prefs.sidebar_width, .{ .min = 180, .max = 360, .other_min = 420, .default = 224, .collapsed = !ex.prefs.sidebar_open, .key = "sidebar-split" });
    if (sp.visible) sidebar.view(w, c);
    sp.second();
    main(w, c);
    const sr = sp.end();
    if (sr.committed or sr.reset) ex.prefs.setSidebarWidth(ex.prefs.sidebar_width);
    c.end();
    files.drag.finish(w, c);
    shell.tab_drag.followPane(w, c);
    shell.tab_drag.overlay(w, c);
    shell.overlays.view(w, c);
    if (w.ex.services) |s| {
        launcher_ui.modal(&s.search, w, c);
        banners.releaseNotes(s, c);
    }
    shell.keymap.handle(w, c);
    sys_icon.flush(w);
}

fn main(w: *Win, c: *ui.Context) void {
    const path = w.tabs.currentPath();
    _ = c.open(.{ .width = .fill, .height = .fill }, "main");
    defer c.end();
    w.view.dock_height = 0;
    if (!app.paths.isVirtualView(path)) {
        shell.command_bar.view(w, c);
    }
    if (w.ex.services) |s| {
        banners.serviceUpdate(s, c);
        if (app.paths.isSettingsView(path)) return settings_ui.view(s, w, c);
    }
    const ex = w.ex;
    if (app.paths.isTrashView(path)) {
        trash_view.view(w, c);
        dock(w, c, false);
        return;
    }
    if (app.paths.isDiskTreeView(path)) {
        disktree.view(w, c);
        dock(w, c, true);
        return;
    }
    var inner = split.split(c, &ex.prefs.details_width, .{ .side = .end, .min = 220, .max = 420, .other_min = 320, .default = 268, .collapsed = !ex.prefs.details_open, .key = "details-split" });
    const ws_id = c.peekId("workspace");
    w.view.tab_drag.workspace = c.rects.get(ws_id);
    _ = c.open(.{ .width = .fill, .height = .fill }, "workspace");
    files.view(w, c);
    c.end();
    inner.second();
    if (inner.visible) files.details_pane.view(w, c);
    const ir = inner.end();
    if (ir.committed or ir.reset) ex.prefs.setDetailsWidth(ex.prefs.details_width);
    dock(w, c, true);
}

/// The shelf, banners and status bar, measured so toasts stay above them.
fn dock(w: *Win, c: *ui.Context, shelf: bool) void {
    const id = c.peekId("bottom-dock");
    w.view.dock_height = if (c.rects.get(id)) |r| r.h else theme.metrics(c).status_bar;
    _ = c.open(.{ .width = .fill }, "bottom-dock");
    if (shelf) shell.shelf_panel.view(w, c);
    shell.overlays.banner(w, c);
    shell.status_bar.view(w, c);
    c.end();
}

test {
    _ = disktree;
    _ = shell;
    _ = sidebar;
    _ = files;
    _ = trash_view;
}
