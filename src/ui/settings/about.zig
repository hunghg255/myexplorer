//! Settings > About: the tagline, the environment rows, Copy version info,
//! Open logs folder, the GitHub link, the software updates card (every
//! updater state with its buttons, the auto-download switch) and "What's
//! new" (the release notes modal).
const std = @import("std");
const builtin = @import("builtin");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;
const w_ = @import("widgets.zig");
const settings_glue = @import("../../glue/settings_glue.zig");
const updater_glue = @import("../../glue/updater_glue.zig");
const launcher_view = @import("../launcher/launcher.zig");
const Updates = updater_glue.Updates;

pub const kw_env = "about version app id platform processor cpu search engine architecture copy logs github";
pub const kw_updates = "about software updates check download install restart auto release notes what's new changelog";
const flash_ms = 1_600;

pub fn draw(x: *w_.Ctx, c: *ui.Context) void {
    if (x.show(.about, kw_env)) env(x, c);
    if (x.show(.about, kw_updates)) updates(x, c);
}

fn env(x: *w_.Ctx, c: *ui.Context) void {
    const svc = x.svc;
    const now: f64 = @floatFromInt(svc.ex.now());
    // Brand row.
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 14, .align_items = .center, .padding = .{ .bottom = 4 } }, "settings-about-brand");
    _ = c.open(.{ .width = .{ .px = 44 }, .height = .{ .px = 44 }, .radius = 12, .background = c.theme.accent, .align_items = .center, .justify = .center }, null);
    icons.icon(c, "folder-open", .{ .size = 24, .tone = .primary_text });
    c.end();
    _ = c.open(.{ .grow = 1, .gap = 2 }, null);
    ui.text(c, c.print("MyExplorer {s}", .{svc.version}), .{ .size = theme.fontSize(c, 16), .weight = .semibold });
    w_.note(c, L.settings.text(.about_tagline));
    c.end();
    c.end();

    const k = w_.card(c, L.settings.text(.about_envTitle), L.settings.text(.about_envDesc), "settings-about-env");
    k.body();
    const engine = launcher_view.statusText(c, svc.search.status);
    _ = c.open(.{ .width = .fill }, null);
    w_.infoRow(c, L.settings.text(.about_versionLabel), svc.version, false);
    w_.infoRow(c, L.settings.text(.about_appIdLabel), settings_glue.app_id, false);
    w_.infoRow(c, L.settings.text(.about_platformLabel), c.print("{s} · {s}", .{ @tagName(builtin.target.os.tag), @tagName(builtin.target.cpu.arch) }), false);
    w_.infoRow(c, L.settings.text(.about_cpuLabel), L.settings.t(c, .about_cpuValue, .{ .count = c.print("{d}", .{settings_glue.cpuCount()}) }), false);
    w_.infoRow(c, L.settings.text(.about_searchEngineLabel), engine, false);
    w_.infoRow(c, L.settings.text(.about_stackLabel), L.settings.text(.about_stackValue), true);
    c.end();
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8 }, null);
    const copied = x.st.copied_until > now;
    if (w_.action(c, if (copied) "check" else "copy", if (copied) L.settings.text(.about_copied) else L.settings.text(.about_copyInfo), .normal, false, "settings-copy-version")) {
        svc.settings.copyVersionInfo(svc.version, engine);
        x.st.copied_until = now + flash_ms;
    }
    if (w_.action(c, "folder-open", L.settings.text(.about_openLogs), .normal, false, "settings-open-logs")) svc.settings.openLogsFolder();
    if (w_.action(c, "github", L.settings.text(.about_openGithub), .normal, false, "settings-open-github")) _ = svc.ex.openPath(updater_glue.repo_url);
    c.end();
    k.end();
}

/// The updates card's state line (empty: none).
pub fn stateText(c: *ui.Context, up: *const Updates) []const u8 {
    const u = &up.u;
    const v = if (u.available) |a| a.version else "";
    if (!up.packaged and u.status != .checking) return L.settings.text(.about_updateDevNotice);
    return switch (u.status) {
        .idle => "",
        .checking => L.settings.text(.about_updateChecking),
        .downloading => if (u.cancelling) L.settings.text(.about_updateCancelling) else if (u.progressPercent()) |pct|
            c.print("{s} {d}%", .{ L.settings.t(c, .about_updateDownloadingVersion, .{ .version = v }), pct })
        else
            L.settings.t(c, .about_updateDownloadingVersion, .{ .version = v }),
        .available => L.settings.t(c, .about_updateAvailable, .{ .version = v }),
        .ready => if (u.install_queued_on_quit) L.settings.t(c, .about_updateQueuedOnQuit, .{ .version = v }) else L.settings.t(c, .about_updateReady, .{ .version = v }),
        .up_to_date => L.settings.t(c, .about_updateUpToDate, .{ .version = up.current }),
        .dev => L.settings.text(.about_updateDevNotice),
        .@"error" => L.settings.t(c, .about_updateError, .{ .@"error" = u.error_message orelse L.common.text(.unknownError) }),
    };
}

fn updates(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const up = &x.svc.updates;
    const u = &up.u;
    const k = w_.card(c, L.settings.text(.about_updateTitle), L.settings.text(.about_updateDesc), "settings-updates");
    const busy = u.status == .checking or u.status == .downloading;
    if (w_.action(c, if (u.status == .checking) "loader" else "refresh-cw", L.settings.text(.about_updateCheckBtn), .normal, busy or !up.packaged, "settings-update-check")) up.checkNow();
    k.body();
    const line = stateText(c, up);
    if (line.len > 0) {
        _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center, .padding = .all(10), .radius = 8, .background = theme.tokens(c).secondary }, "settings-update-state");
        if (busy) ui.spinner(c, .{ .size = 12 }) else icons.icon(c, switch (u.status) {
            .available, .ready => "circle-arrow-down",
            .up_to_date => "circle-check",
            .@"error" => "circle-alert",
            else => "info",
        }, .{ .size = 14, .tone = switch (u.status) {
            .@"error" => .destructive,
            .up_to_date => .success,
            .available, .ready => .primary,
            else => .muted,
        } });
        _ = c.open(.{ .grow = 1 }, null);
        ui.text(c, line, .{ .size = theme.fontSize(c, 12), .wrap = true, .color = if (u.status == .@"error") c.theme.danger else c.theme.text });
        c.end();
        c.end();
    }
    if (u.status == .downloading) {
        const pct: f32 = if (u.progressPercent()) |v| @as(f32, @floatFromInt(v)) / 100 else 0;
        ui.progress(c, pct, .fill);
    }
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8 }, "settings-update-actions");
    switch (u.status) {
        .downloading => if (w_.action(c, "x", L.common.text(.cancel), .normal, u.cancelling, "settings-update-cancel")) up.cancelDownload(),
        .available => {
            const can = if (u.available) |a| a.can_install else false;
            if (can) {
                if (w_.action(c, "download", L.settings.text(.about_updateDownloadBtn), .primary, false, "settings-update-download")) up.download(.{});
            }
            if (w_.action(c, "external-link", L.settings.text(.about_updateOpenDownload), .normal, false, "settings-update-open")) up.openDownloadPage();
        },
        .ready => {
            if (w_.action(c, "rotate-cw", L.settings.text(.about_updateInstallNow), .primary, false, "settings-update-install")) up.installNow();
            if (!u.install_queued_on_quit) {
                if (w_.action(c, "log-out", L.settings.text(.about_updateInstallOnQuit), .normal, false, "settings-update-on-quit")) up.installOnQuit();
            }
        },
        else => {},
    }
    if (w_.action(c, "sparkles", L.settings.text(.about_viewReleaseNotes), .normal, false, "settings-whats-new")) up.openReleaseNotes();
    c.end();
    w_.groupBegin(c, null);
    if (w_.switchRow(c, "download", L.settings.text(.about_updateAutoDownloadTitle), L.settings.text(.about_updateAutoDownloadDesc), "", p.auto_download_updates, false, true)) |v| p.set(.auto_download_updates, v);
    w_.groupEnd(c);
    k.end();
}
