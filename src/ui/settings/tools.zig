//! Settings > Shortcuts (the key reference), Search & Launcher (enable with
//! the index summary and service buttons, floating window, global hotkey
//! with its combos and in-use error, the related tray / login rows) and
//! Disk Space Analyzer (enable, metric, sort, scope, depth, workers).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const search = @import("../../core/search/search.zig");
const theme = @import("../theme.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const w_ = @import("widgets.zig");
const general = @import("general.zig");
const settings_glue = @import("../../glue/settings_glue.zig");
const hotkey_glue = @import("../../glue/hotkey_glue.zig");
const P = app.prefs;

pub const kw_shortcuts = "shortcuts keyboard keys hotkeys keybindings ctrl alt reference";
pub const kw_launcher = "launcher quick search index service ntfs refs mft install uninstall rebuild full disk ctrl+k";
pub const kw_floating = "launcher floating window popup borderless quick launcher";
pub const kw_hotkey = "launcher global wake hotkey alt+space shortcut combo";
pub const kw_related = "launcher tray background login startup minimize";
pub const kw_disk = "disktree disk space analyzer treemap enable";
pub const kw_disk_metric = "disktree metric size files sort largest oldest newest default view";
pub const kw_disk_scope = "disktree hidden apparent size allocated scan scope depth treemap workers threads battery";

fn shortcutRow(c: *ui.Context, keys: []const []const u8, what: []const u8, last: bool) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12, .padding = .xy(16, 10), .align_items = .center }, null);
    _ = c.open(.{ .direction = .row, .width = .{ .px = 210 }, .gap = 4, .align_items = .center }, null);
    for (keys, 0..) |k, i| {
        if (i > 0 and !std.mem.eql(u8, k, "/")) ui.text(c, "+", .{ .size = theme.fontSize(c, 11), .color = th.muted });
        if (std.mem.eql(u8, k, "/")) ui.text(c, "/", .{ .size = theme.fontSize(c, 11), .color = th.muted }) else w_.badge(c, k);
    }
    c.end();
    _ = c.open(.{ .grow = 1 }, null);
    ui.text(c, what, .{ .size = theme.fontSize(c, 12), .wrap = true });
    c.end();
    c.end();
    if (!last) _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border.alpha(0.5) }, .none, null);
}

pub fn shortcuts(x: *w_.Ctx, c: *ui.Context) void {
    if (!x.show(.shortcuts, kw_shortcuts)) return;
    const k = w_.card(c, L.settings.text(.shortcuts_title), L.settings.text(.shortcuts_desc), "settings-shortcuts");
    k.body();
    w_.groupBegin(c, null);
    const S = L.settings;
    const rows = .{
        .{ &[_][]const u8{ "Ctrl", "K" }, S.text(.shortcuts_fullDiskSearch) },
        .{ &[_][]const u8{ "Alt", "Space" }, S.text(.shortcuts_quickLauncher) },
        .{ &[_][]const u8{"Space"}, S.text(.shortcuts_quickLook) },
        .{ &[_][]const u8{ "Alt", "Enter" }, S.text(.shortcuts_properties) },
        .{ &[_][]const u8{ "Alt", "Shift", "P" }, S.text(.shortcuts_dualPane) },
        .{ &[_][]const u8{ "Alt", "Shift", "S" }, S.text(.shortcuts_fileShelf) },
        .{ &[_][]const u8{ "Ctrl", "N" }, S.text(.shortcuts_newWindow) },
        .{ &[_][]const u8{ "Ctrl", "T", "/", "Ctrl", "W", "/", "Ctrl", "Shift", "T" }, S.text(.shortcuts_tabs) },
        .{ &[_][]const u8{ "Ctrl", "L", "/", "Ctrl", "F" }, S.text(.shortcuts_addressAndFilter) },
        .{ &[_][]const u8{ "Ctrl", "," }, S.text(.shortcuts_settings) },
        .{ &[_][]const u8{ "Ctrl", "`" }, S.text(.shortcuts_terminal) },
        .{ &[_][]const u8{ "F2", "/", "Del", "/", "Shift", "Del" }, S.text(.shortcuts_renameDelete) },
        .{ &[_][]const u8{ "Ctrl", "Shift", "C" }, S.text(.shortcuts_copyPath) },
        .{ &[_][]const u8{ "Ctrl", "Z", "/", "Ctrl", "Y" }, S.text(.shortcuts_undoRedo) },
        .{ &[_][]const u8{ "Ctrl", "Click", "/", "Shift", "Click" }, S.text(.shortcuts_multiSelect) },
        .{ &[_][]const u8{ "↑ ↓ ← →", "/", "Shift", "Arrows" }, S.text(.shortcuts_keyboardNav) },
        .{ &[_][]const u8{ "Alt", "← → ↑" }, S.text(.shortcuts_historyNav) },
        .{ &[_][]const u8{ "F5", "/", "Ctrl", "R" }, S.text(.shortcuts_refresh) },
    };
    inline for (rows, 0..) |r, i| shortcutRow(c, r[0], r[1], i + 1 == rows.len);
    w_.groupEnd(c);
    k.end();
}

/// The launcher card's summary line from the index status.
pub fn summary(c: *ui.Context, st: ?search.IndexStatus) []const u8 {
    const s = st orelse return L.settings.text(.launcher_summaryLocalScanning);
    if (s.state == .indexing) return if (s.service_connected) L.settings.text(.launcher_summaryServiceScanning) else L.settings.text(.launcher_summaryLocalScanning);
    const files = c.print("{d}", .{s.indexed_files});
    const apps = c.print("{d}", .{s.indexed_apps});
    return switch (s.mode) {
        .service, .ntfs_mft => blk: {
            const label = if (s.mode == .service) L.settings.text(.launcher_summaryService) else L.settings.text(.launcher_summaryMft);
            const vols = std.mem.join(c.alloc(), ", ", s.indexed_volumes) catch "";
            break :blk if (s.usn_watching)
                L.settings.t(c, .launcher_summaryReadyLive, .{ .label = label, .vols = vols, .files = files, .apps = apps })
            else
                L.settings.t(c, .launcher_summaryReady, .{ .label = label, .vols = vols, .files = files, .apps = apps });
        },
        .fallback => L.settings.t(c, .launcher_summaryFallback, .{ .files = files, .apps = apps }),
        .idle => L.launcher.text(.statusIdle),
    };
}

pub fn launcher(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const s = &x.svc.search;
    if (x.show(.launcher, kw_launcher)) {
        const k = w_.card(c, L.settings.text(.launcher_title), L.settings.text(.launcher_desc), "settings-launcher");
        if (w_.switchControl(c, p.quick_search_enabled, false, L.settings.text(.launcher_enableA11y))) |v| {
            p.set(.quick_search_enabled, v);
            s.sync();
        }
        k.body();
        if (p.quick_search_enabled) service(x, c);
        k.end();
    }
    if (x.show(.launcher, kw_floating)) {
        if (w_.switchCard(c, L.settings.text(.launcher_floatingTitle), L.settings.text(.launcher_floatingDesc), p.floating_launcher, "settings-launcher-floating")) |v| p.set(.floating_launcher, v);
    }
    if (x.show(.launcher, kw_hotkey)) hotkey(x, c);
    if (x.show(.launcher, kw_related)) {
        w_.groupBegin(c, "settings-launcher-related");
        general.trayRow(x, c, false);
        general.loginRow(x, c, true);
        w_.groupEnd(c);
    }
}

fn service(x: *w_.Ctx, c: *ui.Context) void {
    const s = &x.svc.search;
    const st = s.status;
    const busy = s.service_action != .none;
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center, .padding = .all(10), .radius = 8, .background = theme.tokens(c).secondary }, "settings-launcher-summary");
    if (st) |v| {
        if (v.state == .indexing) ui.spinner(c, .{ .size = 12 }) else if (v.service_connected) w_.badge(c, L.settings.text(.launcher_serviceActive));
    }
    _ = c.open(.{ .grow = 1 }, null);
    w_.note(c, summary(c, st));
    c.end();
    c.end();
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8 }, null);
    if (w_.action(c, "refresh-cw", L.launcher.text(.rebuildIndex), .normal, busy or s.engine == null, "settings-rebuild-index")) s.rebuildIndex();
    const installed = if (st) |v| v.service_installed else false;
    if (!installed) {
        if (w_.action(c, "shield-check", if (s.service_action == .installing) L.common.text(.working) else L.launcher.text(.installService), .primary, busy, "settings-install-service")) s.installService();
    } else {
        if (st.?.service_update_available) {
            if (w_.action(c, "circle-arrow-up", if (s.service_action == .updating) L.launcher.text(.updatingServiceBtn) else L.launcher.text(.updateService), .primary, busy, "settings-update-service")) s.installService();
        }
        if (w_.action(c, "trash-2", L.settings.text(.launcher_uninstallService), .danger, busy, "settings-uninstall-service")) s.uninstallService();
    }
    c.end();
    if (s.launcher.notice) |n| w_.note(c, n);
}

pub fn comboLabel(combo: P.HotkeyCombo) []const u8 {
    return hotkey_glue.keys(combo);
}

fn hotkey(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const h = &x.svc.hotkeys;
    const desc = if (p.floating_launcher) L.settings.text(.launcher_hotkeyDescFloating) else L.settings.text(.launcher_hotkeyDescMain);
    const k = w_.card(c, L.settings.text(.launcher_hotkeyTitle), desc, "settings-hotkey");
    if (w_.switchControl(c, p.global_hotkey_enabled, !p.quick_search_enabled, L.settings.text(.launcher_hotkeyA11y))) |v| {
        p.set(.global_hotkey_enabled, v);
        h.sync(p);
    }
    k.body();
    if (p.global_hotkey_enabled and p.quick_search_enabled) {
        var items: [4]w_.Chip = undefined;
        for (std.enums.values(P.HotkeyCombo), &items) |v, *it| it.* = .{ .label = comboLabel(v), .icon = "keyboard" };
        if (w_.enumChips(P.HotkeyCombo, c, &items, p.global_hotkey_combo, "settings-hotkey-combo")) |v| {
            p.set(.global_hotkey_combo, v);
            h.sync(p);
        }
        if (h.err) |e| {
            const msg = switch (e) {
                .in_use => |cb| L.settings.t(c, .launcher_hotkeyInUse, .{ .combo = comboLabel(cb) }),
                .raw => |m| m,
            };
            ui.text(c, msg, .{ .size = theme.fontSize(c, 12), .color = c.theme.danger, .wrap = true });
        }
    }
    k.end();
}

pub fn diskTree(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const D = L.diskTree;
    if (x.show(.disktree, kw_disk)) {
        if (w_.switchCard(c, L.settings.text(.diskTree_title), L.settings.text(.diskTree_desc), p.disk_tree_enabled, "settings-disktree")) |v| p.set(.disk_tree_enabled, v);
    }
    if (x.show(.disktree, kw_disk_metric)) {
        const k = w_.card(c, L.settings.text(.diskTree_metricTitle), L.settings.text(.diskTree_metricDesc), "settings-disktree-metric");
        k.body();
        w_.note(c, L.settings.text(.diskTree_metricLabel));
        const metrics = [_]w_.Chip{ .{ .label = D.text(.metricSize), .icon = "hard-drive" }, .{ .label = D.text(.metricFiles), .icon = "files" } };
        if (w_.enumChips(P.DiskTreeMetric, c, &metrics, p.disk_tree_metric, "settings-disktree-metrics")) |v| p.set(.disk_tree_metric, v);
        w_.note(c, L.settings.text(.diskTree_sortLabel));
        const first = if (p.disk_tree_metric == .files) D.text(.sortMostFiles) else D.text(.sortLargest);
        const sorts = [_]w_.Chip{ .{ .label = first, .icon = "arrow-down-wide-narrow" }, .{ .label = D.text(.sortOldestShort), .icon = "history" }, .{ .label = D.text(.sortNewestShort), .icon = "clock" } };
        if (w_.enumChips(P.DiskTreeSort, c, &sorts, p.disk_tree_sort, "settings-disktree-sorts")) |v| p.set(.disk_tree_sort, v);
        k.end();
    }
    if (x.show(.disktree, kw_disk_scope)) {
        w_.groupBegin(c, "settings-disktree-scope");
        if (w_.switchRow(c, "eye", L.settings.text(.diskTree_includeHiddenTitle), L.settings.text(.diskTree_includeHiddenDesc), "", p.disk_tree_show_hidden, false, false)) |v| p.set(.disk_tree_show_hidden, v);
        if (w_.switchRow(c, "ruler", L.settings.text(.diskTree_apparentTitle), L.settings.text(.diskTree_apparentDesc), "", p.disk_tree_apparent_size, false, false)) |v| p.set(.disk_tree_apparent_size, v);
        {
            const r = w_.groupRow(c, "layers", L.settings.text(.diskTree_depthTitle), L.settings.text(.diskTree_depthDesc), "", false);
            _ = c.open(.{ .direction = .row, .gap = 6, .align_items = .center }, "settings-disktree-depth");
            if (common.iconButton(c, "minus", .{ .size = 26, .icon_size = 13, .disabled = p.disk_tree_depth <= 1, .label = L.settings.t(c, .diskTree_depthA11y, .{ .depth = c.print("{d}", .{p.disk_tree_depth -| 1}) }) }).clicked) p.setDiskTreeDepth(@as(f64, @floatFromInt(p.disk_tree_depth)) - 1);
            _ = c.open(.{ .width = .{ .px = 28 }, .align_items = .center }, null);
            ui.text(c, c.print("{d}", .{p.disk_tree_depth}), .{ .size = theme.fontSize(c, 13), .weight = .semibold });
            c.end();
            if (common.iconButton(c, "plus", .{ .size = 26, .icon_size = 13, .label = L.settings.t(c, .diskTree_depthA11y, .{ .depth = c.print("{d}", .{p.disk_tree_depth + 1}) }) }).clicked) p.setDiskTreeDepth(@as(f64, @floatFromInt(p.disk_tree_depth)) + 1);
            c.end();
            r.end();
        }
        {
            const r = w_.groupRow(c, "cpu", L.settings.text(.diskTree_workersTitle), L.settings.text(.diskTree_workersDesc), "", true);
            r.end();
        }
        w_.groupEnd(c);
        const cpus = settings_glue.cpuCount();
        var items: [4]w_.Chip = undefined;
        const names = [_][]const u8{ D.text(.workerMiser), D.text(.workerBalanced), D.text(.workerAggressive), D.text(.workerMax) };
        for (std.enums.values(P.WorkerPreset), &items, names) |v, *it, n| it.* = .{ .label = c.print("{s} · {d}", .{ n, P.diskTreeWorkers(v, cpus) }) };
        if (w_.enumChips(P.WorkerPreset, c, &items, p.disk_tree_worker_preset, "settings-disktree-workers")) |v| p.set(.disk_tree_worker_preset, v);
    }
}
