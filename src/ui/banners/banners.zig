//! Banners over a window's content: the service update banner
//! (`service-update-banner`: the background index service has an update;
//! Update now / Later) and the release notes modal ("What's new":
//! `ui.dialog` + `ui.markdown`, Close / View on GitHub).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;
const Services = @import("../../glue/services.zig").Services;

/// The service update banner, when the service has an update (draw it at
/// the top of the content).
pub fn serviceUpdate(svc: *Services, c: *ui.Context) void {
    const s = &svc.search;
    if (!s.serviceUpdateBanner()) return;
    const th = c.theme;
    const busy = s.service_action == .updating;
    const box = c.open(.{ .direction = .row, .width = .fill, .gap = 10, .padding = .xy(14, 8), .align_items = .center, .background = th.accent.alpha(0.1), .border = th.accent.alpha(0.3) }, "service-update-banner");
    c.describe(box, .{ .role = .status, .label = L.launcher.text(.updateServiceBannerA11y) });
    icons.icon(c, "circle-arrow-up", .{ .size = 16, .tone = .primary });
    _ = c.open(.{ .grow = 1 }, null);
    ui.text(c, L.launcher.text(.updateServiceHint), .{ .size = theme.fontSize(c, 12), .wrap = true });
    c.end();
    _ = c.open(.{}, "service-update-banner-dismiss");
    if (ui.button(c, L.launcher.text(.updateServiceLater), .{ .size = 12, .variant = .ghost, .disabled = busy }).clicked) s.dismissServiceUpdate();
    c.end();
    _ = c.open(.{}, "service-update-banner-action");
    if (ui.button(c, if (busy) L.launcher.text(.updatingServiceBtn) else L.launcher.text(.updateServiceNow), .{ .size = 12, .disabled = busy }).clicked) s.installService();
    c.end();
    c.end();
}

/// The release notes modal (draw it last, over the window).
pub fn releaseNotes(svc: *Services, c: *ui.Context) void {
    const up = &svc.updates;
    const dlg = &up.notes_dialog;
    // Closed by Escape or a press outside.
    if (dlg.dismissed) {
        dlg.dismissed = false;
        if (up.notes_open) up.closeReleaseNotes();
    }
    if (!up.notes_open) {
        if (dlg.open) dlg.close();
        if (!dlg.shown) return;
    } else if (!dlg.open) dlg.show();
    const d = ui.dialog(c, dlg, .{ .width = .{ .px = 560 }, .padding = .all(24), .gap = 14 }) orelse return;
    const entry = up.notes orelse {
        d.end();
        return;
    };
    _ = c.open(.{ .width = .fill, .gap = 4 }, "release-notes-modal");
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    icons.icon(c, "sparkles", .{ .size = 18, .tone = .primary });
    ui.text(c, if (entry.version.len > 0) L.releaseNotes.t(c, .title, .{ .version = entry.version }) else L.releaseNotes.text(.fallbackTitle), .{ .size = theme.fontSize(c, 16), .weight = .semibold, .wrap = true });
    c.end();
    if (entry.date) |date| ui.text(c, L.releaseNotes.t(c, .releasedOn, .{ .date = date }), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted });
    c.end();
    _ = c.open(.{ .width = .fill, .max_height = 360, .scroll = true }, "release-notes-body");
    if (std.mem.trim(u8, entry.notes, " \r\n\t").len == 0)
        ui.text(c, L.releaseNotes.text(.empty), .{ .size = theme.fontSize(c, 13), .color = c.theme.muted, .wrap = true })
    else
        _ = ui.markdown(c, entry.notes, .{ .size = theme.fontSize(c, 13) });
    c.end();
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 4 } }, null);
    _ = c.open(.{}, "release-notes-github-btn");
    if (ui.button(c, L.releaseNotes.text(.viewOnGithub), .{ .size = 13, .icon = "github" }).clicked) _ = svc.ex.openPath(entry.url);
    c.end();
    _ = c.open(.{}, "release-notes-close-btn");
    if (ui.button(c, L.common.text(.close), .{ .size = 13 }).clicked) up.closeReleaseNotes();
    c.end();
    c.end();
    d.end();
}

test {
    _ = @import("banners_test.zig");
}
