//! Settings > Git: status badges, the git CLI (detected version and path,
//! Detect, a custom path with Apply / Auto), clean / ignored badges, the
//! branch in the status bar, the badge legend, live watch, child repos,
//! local drives only, timeout / child repo / worker options, Clear cache.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;
const w_ = @import("widgets.zig");

pub const kw_enable = "git status badges tortoisegit icons enable";
pub const kw_cli = "git cli executable path detect version auto custom install";
pub const kw_badges = "git badges clean checkmark ignored gitignore status bar branch legend";
pub const kw_perf = "git performance live watch child repositories parent folders local drives network timeout workers threads concurrency";
pub const kw_cache = "git cache clear refresh";

pub const timeouts = [_]u8{ 2, 5, 10, 20 };
pub const child_limits = [_]u16{ 16, 32, 64, 128 };
pub const workers = [_]u8{ 1, 2, 3, 4 };
/// "Cleared" / "Copied" show this long (ms).
pub const flash_ms = 1_600;

pub fn draw(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    if (x.show(.git, kw_enable)) {
        if (w_.switchCard(c, L.settings.text(.git_enableTitle), L.settings.text(.git_enableDesc), p.git_status_enabled, "settings-git-enable")) |v| p.set(.git_status_enabled, v);
    }
    if (x.show(.git, kw_cli)) cli(x, c);
    if (x.show(.git, kw_badges)) badges(x, c);
    if (x.show(.git, kw_perf)) performance(x, c);
    if (x.show(.git, kw_cache)) {
        const now: f64 = @floatFromInt(x.svc.ex.now());
        const cleared = x.st.git_cleared_until > now;
        const k = w_.card(c, L.settings.text(.git_cacheTitle), L.settings.text(.git_cacheDesc), "settings-git-cache");
        if (w_.action(c, if (cleared) "check" else "eraser", if (cleared) L.settings.text(.git_cacheCleared) else L.settings.text(.git_clearCache), .normal, false, "settings-git-clear-cache")) {
            x.svc.settings.clearGitCache();
            x.st.git_cleared_until = now + flash_ms;
        }
        k.body();
        k.end();
    }
}

fn cli(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const st = &x.svc.settings;
    const v = x.st;
    const info = st.gitInfo();
    if (!v.git_path_loaded) {
        v.git_path.set(p.git_executable_path);
        v.git_path_loaded = true;
    }
    const k = w_.card(c, L.settings.text(.git_cliStatus), "", "settings-git-cli");
    if (w_.action(c, "search", L.settings.text(.git_redetect), .normal, false, "settings-git-detect")) st.redetectGit();
    k.body();
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center }, null);
    const found = info.available orelse false;
    icons.icon(c, if (found) "circle-check" else "circle-alert", .{ .size = 14, .tone = if (found) .success else .warning });
    ui.text(c, if (found) L.settings.t(c, .git_detectedVersion, .{ .version = info.version }) else L.settings.text(.git_notDetected), .{ .size = theme.fontSize(c, 13), .weight = .medium });
    c.end();
    if (found and info.path.len > 0) w_.note(c, L.settings.t(c, .git_resolvedPath, .{ .path = info.path }));
    if (info.available != null and !found) w_.note(c, L.settings.text(.git_fallbackHint));
    ui.text(c, L.settings.text(.git_executablePathLabel), .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center }, null);
    _ = c.open(.{ .grow = 1 }, "settings-git-path");
    const r = ui.textField(c, &v.git_path, .{ .width = .fill, .size = theme.fontSize(c, 12), .placeholder = L.settings.text(.git_executablePathPlaceholder), .label = L.settings.text(.git_executablePathA11y) });
    c.end();
    const dirty = !std.mem.eql(u8, std.mem.trim(u8, v.git_path.text(), " "), p.git_executable_path);
    if (w_.action(c, "check", L.settings.text(.git_applyPath), .primary, !dirty, "settings-git-apply") or (r.submitted and dirty)) st.applyGitPath(v.git_path.text());
    if (w_.action(c, "wand-sparkles", L.settings.text(.git_autoDetect), .normal, p.git_executable_path.len == 0 and v.git_path.text().len == 0, "settings-git-auto")) {
        v.git_path.clear();
        st.applyGitPath("");
    }
    c.end();
    k.end();
}

fn badges(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    w_.groupBegin(c, "settings-git-badges");
    if (w_.switchRow(c, "circle-check", L.settings.text(.git_showCleanTitle), L.settings.text(.git_showCleanDesc), "", p.git_show_clean_badge, false, false)) |b| p.set(.git_show_clean_badge, b);
    if (w_.switchRow(c, "circle-slash", L.settings.text(.git_showIgnoredTitle), L.settings.text(.git_showIgnoredDesc), "", p.git_show_ignored_badge, false, false)) |b| p.set(.git_show_ignored_badge, b);
    if (w_.switchRow(c, "git-branch", L.settings.text(.git_statusBarBranchTitle), L.settings.text(.git_statusBarBranchDesc), "", p.git_show_status_bar_branch, false, true)) |b| p.set(.git_show_status_bar_branch, b);
    w_.groupEnd(c);
    // The legend.
    const k = w_.card(c, L.settings.text(.git_legendTitle), "", "settings-git-legend");
    k.body();
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 16 }, null);
    const all = [_]struct { icons.GitStatus, []const u8 }{
        .{ .clean, L.git.text(.status_clean) },
        .{ .modified, L.git.text(.status_modified) },
        .{ .added, L.git.text(.status_added) },
        .{ .deleted, L.git.text(.status_deleted) },
        .{ .untracked, L.git.text(.status_untracked) },
        .{ .conflict, L.git.text(.status_conflict) },
        .{ .ignored, L.git.text(.status_ignored) },
    };
    for (all) |e| {
        _ = c.open(.{ .direction = .row, .gap = 6, .align_items = .center }, null);
        icons.gitBadge(c, e[0], 14);
        ui.text(c, e[1], .{ .size = theme.fontSize(c, 12) });
        c.end();
    }
    c.end();
    k.end();
}

fn performance(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const k = w_.card(c, L.settings.text(.git_performanceTitle), L.settings.text(.git_performanceDesc), "settings-git-performance");
    k.body();
    w_.groupBegin(c, null);
    if (w_.switchRow(c, "radio", L.settings.text(.git_liveWatchTitle), L.settings.text(.git_liveWatchDesc), "", p.git_live_watch_enabled, false, false)) |b| p.set(.git_live_watch_enabled, b);
    if (w_.switchRow(c, "folder-git-2", L.settings.text(.git_scanChildReposTitle), L.settings.text(.git_scanChildReposDesc), "", p.git_scan_child_repos, false, false)) |b| p.set(.git_scan_child_repos, b);
    if (w_.switchRow(c, "hard-drive", L.settings.text(.git_localDrivesOnlyTitle), L.settings.text(.git_localDrivesOnlyDesc), "", p.git_local_drives_only, false, true)) |b| p.set(.git_local_drives_only, b);
    w_.groupEnd(c);

    ui.text(c, L.settings.text(.git_timeoutTitle), .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
    var t_items: [timeouts.len]w_.Chip = undefined;
    for (timeouts, &t_items) |v, *it| it.* = .{ .label = L.settings.t(c, .git_secondsValue, .{ .secs = c.print("{d}", .{v}) }) };
    if (w_.chips(c, &t_items, std.mem.findScalar(u8, &timeouts, p.git_timeout_secs), "settings-git-timeout")) |i| p.setGitTimeoutSecs(@floatFromInt(timeouts[i]));

    ui.text(c, L.settings.text(.git_maxChildReposTitle), .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
    var r_items: [child_limits.len]w_.Chip = undefined;
    for (child_limits, &r_items) |v, *it| it.* = .{ .label = L.settings.t(c, .git_reposValue, .{ .count = c.print("{d}", .{v}) }) };
    if (w_.chips(c, &r_items, std.mem.findScalar(u16, &child_limits, p.git_max_child_repos), "settings-git-repos")) |i| p.setGitMaxChildRepos(@floatFromInt(child_limits[i]));

    ui.text(c, L.settings.text(.git_concurrencyTitle), .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
    var c_items: [workers.len]w_.Chip = undefined;
    for (workers, &c_items) |v, *it| it.* = .{ .label = L.settings.t(c, .git_workersValue, .{ .count = c.print("{d}", .{v}) }) };
    if (w_.chips(c, &c_items, std.mem.findScalar(u8, &workers, p.git_max_concurrency), "settings-git-workers")) |i| p.setGitMaxConcurrency(@floatFromInt(workers[i]));
    k.end();
}
