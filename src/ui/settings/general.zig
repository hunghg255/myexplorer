//! Settings > General: restore tabs, the startup and Windows integration
//! group (tray, launch at login, default folder handler, Win+E, single
//! window), the default open location and the shell integration note.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const L = @import("../../i18n/i18n.zig").L;
const w_ = @import("widgets.zig");

pub const kw_restore = "general restore tabs startup reopen session split panes";
pub const kw_startup = "general startup windows integration tray background minimize close login launch boot default folder handler explorer win+e file explorer icon single window";
pub const kw_location = "general default open location home desktop downloads documents user folder new tab";

pub fn draw(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    if (x.show(.general, kw_restore)) {
        if (w_.switchCard(c, L.settings.text(.restoreTabs_title), L.settings.text(.restoreTabs_desc), p.restore_tabs_on_startup, "settings-restore-tabs")) |v| p.set(.restore_tabs_on_startup, v);
    }
    if (x.show(.general, kw_startup)) startup(x, c);
    if (x.show(.general, kw_location)) location(x, c);
}

/// The tray / login group, shared with the launcher section's related cards.
pub fn trayRow(x: *w_.Ctx, c: *ui.Context, last: bool) void {
    const p = x.prefs();
    if (w_.switchRow(c, "panel-bottom", L.settings.text(.launcher_trayTitle), L.settings.text(.launcher_trayDesc), "", p.minimize_to_tray, false, last)) |v| p.set(.minimize_to_tray, v);
}

pub fn loginRow(x: *w_.Ctx, c: *ui.Context, last: bool) void {
    const p = x.prefs();
    const st = &x.svc.settings;
    const available = x.svc.packaged;
    const note = if (available) "" else L.settings.text(.launcher_loginUnavailable);
    const on = p.launch_at_login orelse false;
    if (w_.switchRow(c, "log-in", L.settings.text(.launcher_loginTitle), L.settings.text(.launcher_loginDesc), note, on, !available or p.launch_at_login_busy, last)) |v| st.setLaunchAtLogin(v);
}

fn startup(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const st = &x.svc.settings;
    const integ = st.integration;
    const can = x.svc.packaged and integ.available;
    ui.text(c, L.settings.text(.launcher_startupSectionTitle), .{ .size = @import("../theme.zig").fontSize(c, 13), .weight = .semibold, .color = c.theme.muted });
    w_.groupBegin(c, "settings-startup");
    trayRow(x, c, false);
    loginRow(x, c, false);
    if (w_.switchRow(c, "folder-open", L.settings.text(.launcher_defaultFolderTitle), L.settings.text(.launcher_defaultFolderDesc), "", integ.default_folder_handler, !can or st.integration_busy, false)) |v| st.setDefaultFolderHandler(v);
    if (w_.switchRow(c, "keyboard", L.settings.text(.launcher_winETitle), L.settings.text(.launcher_winEDesc), "", integ.win_e_handler, !can or st.integration_busy or !integ.default_folder_handler, false)) |v| st.setWinEHandler(v);
    if (w_.switchRow(c, "app-window", L.settings.text(.launcher_singleWindowTitle), L.settings.text(.launcher_singleWindowDesc), "", p.single_window_mode, false, true)) |v| p.set(.single_window_mode, v);
    w_.groupEnd(c);
    if (!can) w_.note(c, L.settings.text(.launcher_shellIntegrationUnavailable));
}

pub fn locationLabel(l: app.prefs.OpenLocation) []const u8 {
    return switch (l) {
        .home => L.settings.text(.launcher_openLocHome),
        .desktop => L.settings.text(.launcher_openLocDesktop),
        .downloads => L.settings.text(.launcher_openLocDownloads),
        .documents => L.settings.text(.launcher_openLocDocuments),
        .user => L.settings.text(.launcher_openLocUser),
    };
}

fn location(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const k = w_.card(c, L.settings.text(.launcher_defaultOpenLocationTitle), L.settings.text(.launcher_defaultOpenLocationDesc), "settings-open-location");
    k.body();
    const icons_ = [_][]const u8{ "house", "monitor", "download", "file-text", "user" };
    var items: [5]w_.Chip = undefined;
    for (std.enums.values(app.prefs.OpenLocation), &items, icons_) |l, *it, ic| it.* = .{ .label = locationLabel(l), .icon = ic };
    if (w_.enumChips(app.prefs.OpenLocation, c, &items, p.default_open_location, null)) |v| p.set(.default_open_location, v);
    k.end();
}
