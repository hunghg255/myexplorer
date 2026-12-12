//! StatusBar (h 28): item count (or "X of Y"), the selection's count and
//! size, cut / copied counts; the git branch slot; the view switcher, the
//! dual pane and details pane toggles.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const common = @import("../widgets/common.zig");
const menu_row = @import("../widgets/menu_row.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;

pub fn view(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const m = theme.metrics(c);
    const ts = &w.tabs;
    const ex = w.ex;
    const st: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .color = th.muted };
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = tk.sidebar_border }, .none, null);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.status_bar }, .padding = .xy(12, 0), .gap = 14, .align_items = .center, .background = th.background.alpha(theme.active(c).materials.background) }, "status-bar");
    defer c.end();
    const path = ts.currentPath();
    const id = ts.activePane();
    const pv = &ts.views[@backingInt(id)];
    if (!app.paths.isVirtualView(path)) {
        const shown = ts.visibleEntries(id).len;
        const total = if (pv.listing) |l| l.entries.len else shown;
        const pane = ts.currentPane();
        if (pane.search_query.len > 0 and !ts.isGlobalSearch(id)) {
            ui.text(c, L.statusBar.t(c, .filteredCount, .{ .shown = c.print("{d}", .{shown}), .total = c.print("{d}", .{total}) }), st);
        } else if (shown == 1) {
            ui.text(c, L.statusBar.text(.countSingle), st);
        } else ui.text(c, L.statusBar.t(c, .countMany, .{ .count = c.print("{d}", .{shown}) }), st);
        const n = pane.selected.items.len;
        if (n > 0) {
            var bytes: u64 = 0;
            var files: usize = 0;
            for (ts.visibleEntries(id)) |e| if (pane.isSelected(e.path)) {
                if (!e.is_dir) {
                    bytes += e.size;
                    files += 1;
                } else if (ex.sizes.sizeFor(e.path, e.modified_ms)) |sz| {
                    bytes += sz.bytes;
                    files += 1;
                }
            };
            var buf: [32]u8 = undefined;
            const sel = L.statusBar.t(c, .selectedCount, .{ .count = c.print("{d}", .{n}) });
            ui.text(c, if (files > 0) c.print("{s}  {s}", .{ sel, app.format.bytes(&buf, bytes) }) else sel, st);
        }
    }
    if (app.paths.isHomeView(path)) {
        // Home lists cards, not entries: count what it shows.
        const n = ex.prefs.quick_grid.items.len + ex.prefs.favorites.items.len + ex.shared.drives.len + ts.recent.items.len;
        ui.text(c, if (n == 1) L.statusBar.text(.countSingle) else L.statusBar.t(c, .countMany, .{ .count = c.print("{d}", .{n}) }), st);
    }
    const clip = ex.clipboard.paths.items.len;
    if (clip > 0 and ex.clipboard.hasInternal()) {
        const cut = ex.clipboard.mode == .cut;
        ui.text(c, if (cut) L.statusBar.t(c, .cutCount, .{ .count = c.print("{d}", .{clip}) }) else L.statusBar.t(c, .copiedCount, .{ .count = c.print("{d}", .{clip}) }), st);
    }
    ui.spacer(c);
    if (!app.paths.isNonDirectoryPath(path)) gitPill(w, c, path);
    shelfButton(w, c);
    if (app.paths.isHomeView(path)) {
        paneToggles(w, c);
        return;
    }
    if (app.paths.isVirtualView(path)) return;
    const lay = ts.layout(id);
    var mode: usize = @backingInt(lay.view_mode);
    const dual = ts.activeTab().dual_pane;
    const segs: []const menu_row.Segment = if (dual or app.paths.isArchiveView(path))
        &.{ .{ .icon = "list", .tip = L.statusBar.text(.detailsView) }, .{ .icon = "layout-grid", .tip = L.statusBar.text(.gridView) } }
    else
        &.{ .{ .icon = "list", .tip = L.statusBar.text(.detailsView) }, .{ .icon = "layout-grid", .tip = L.statusBar.text(.gridView) }, .{ .icon = "columns-3", .tip = L.statusBar.text(.columnsView) } };
    if (mode >= segs.len) mode = 0;
    if (menu_row.segmented(c, segs, &mode)) {
        ex.layouts.setViewMode(ts.paneState(id).path, std.enums.values(app.folder_layouts.ViewMode)[mode]) catch {};
    }
    paneToggles(w, c);
}

/// Dual pane and details pane toggles.
fn paneToggles(w: *Win, c: *ui.Context) void {
    const dual = w.tabs.activeTab().dual_pane;
    if (common.iconButton(c, "columns-2", .{ .size = 24, .icon_size = 14, .selected = dual, .label = L.statusBar.text(.dualPane) }).clicked) w.tabs.toggleDualPane() catch {};
    if (common.iconButton(c, "panel-right", .{ .size = 24, .icon_size = 14, .selected = w.ex.prefs.details_open, .label = L.statusBar.text(.toggleDetailsPane) }).clicked) w.ex.prefs.toggleDetailsPane();
}

/// The repository's branch, ahead / behind and change counts (click: refresh).
fn gitPill(w: *Win, c: *ui.Context, path: []const u8) void {
    const ex = w.ex;
    if (!ex.prefs.git_show_status_bar_branch or !ex.git.enabled(&ex.prefs)) return;
    const s = ex.git.summaryFor(path) orelse return;
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .height = .{ .px = 20 }, .padding = .xy(8, 0), .gap = 6, .align_items = .center, .radius = 10, .control = true, .background = th.accent.alpha(0.08) }, "statusbar-git-pill");
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    if (it.hovered) c.node(box).style.background = tk.hover;
    icons.icon(c, "git-branch", .{ .size = 12, .tone = .primary });
    const st: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .color = th.text };
    const branch = if (s.detached) c.print("({s})", .{s.branch}) else s.branch;
    ui.text(c, branch, .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = th.text });
    if (s.ahead > 0) ui.text(c, c.print("↑{d}", .{s.ahead}), st);
    if (s.behind > 0) ui.text(c, c.print("↓{d}", .{s.behind}), st);
    const muted: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .color = th.muted };
    if (s.conflicts > 0) ui.text(c, L.git.t(c, .statusBar_conflicts, .{ .count = c.print("{d}", .{s.conflicts}) }), .{ .size = theme.fontSize(c, 12), .color = th.danger });
    if (s.modified + s.staged > 0) ui.text(c, L.git.t(c, .statusBar_modified, .{ .count = c.print("{d}", .{s.modified + s.staged}) }), muted);
    if (s.untracked > 0) ui.text(c, L.git.t(c, .statusBar_untracked, .{ .count = c.print("{d}", .{s.untracked}) }), muted);
    c.end();
    const label = L.git.t(c, .statusBar_branch, .{ .branch = s.branch });
    c.describe(it.id, .{ .role = .button, .label = label });
    if (!it.pressed) common.tooltip(c, it, c.print("{s} — {s}", .{ label, L.git.text(.statusBar_clickToRefresh) }), "");
    if (it.clicked) ex.git.refresh(path);
}

/// Shows / hides the shelf, with its item count.
fn shelfButton(w: *Win, c: *ui.Context) void {
    const ex = w.ex;
    const n = ex.shelf.count();
    const open = ex.shelf.isOpen(w.id);
    if (n == 0 and !open) return;
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .height = .{ .px = 22 }, .padding = .xy(6, 0), .gap = 4, .align_items = .center, .radius = theme.metrics(c).radius, .control = true, .background = if (open) th.accent.alpha(0.12) else null }, "statusbar-shelf-btn");
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    if (it.hovered and !open) c.node(box).style.background = tk.hover;
    icons.icon(c, "inbox", .{ .size = 14, .tone = if (open) .primary else .default });
    if (n > 0) ui.text(c, c.print("{d}", .{n}), .{ .size = theme.fontSize(c, 12), .color = th.text });
    c.end();
    c.describe(it.id, .{ .role = .button, .label = L.shelf.text(.toggleTooltip) });
    if (!it.pressed) common.tooltip(c, it, L.shelf.text(.toggleTooltip), "Alt+Shift+S");
    if (it.clicked) glue.actions_extra.toggleShelf(w);
}
