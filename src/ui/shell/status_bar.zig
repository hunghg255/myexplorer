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
            for (ts.visibleEntries(id)) |e| if (!e.is_dir and pane.isSelected(e.path)) {
                bytes += e.size;
                files += 1;
            };
            var buf: [32]u8 = undefined;
            const sel = L.statusBar.t(c, .selectedCount, .{ .count = c.print("{d}", .{n}) });
            ui.text(c, if (files > 0) c.print("{s}  {s}", .{ sel, app.format.bytes(&buf, bytes) }) else sel, st);
        }
    }
    const clip = ex.clipboard.paths.items.len;
    if (clip > 0 and ex.clipboard.hasInternal()) {
        const cut = ex.clipboard.mode == .cut;
        ui.text(c, if (cut) L.statusBar.t(c, .cutCount, .{ .count = c.print("{d}", .{clip}) }) else L.statusBar.t(c, .copiedCount, .{ .count = c.print("{d}", .{clip}) }), st);
    }
    ui.spacer(c);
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
    if (common.iconButton(c, "columns-2", .{ .size = 24, .icon_size = 14, .selected = dual, .label = L.statusBar.text(.dualPane) }).clicked) ts.toggleDualPane() catch {};
    if (common.iconButton(c, "panel-right", .{ .size = 24, .icon_size = 14, .selected = ex.prefs.details_open, .label = L.statusBar.text(.toggleDetailsPane) }).clicked) ex.prefs.toggleDetailsPane();
}
