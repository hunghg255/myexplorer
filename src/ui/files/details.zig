//! Details view: the sortable, resizable column header and virtualized
//! rows (icon, name or rename field, tag dots, modified, kind, size), with
//! group headers and marquee selection.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const vlist = @import("../widgets/virtual_list.zig");
const marquee = @import("../widgets/marquee.zig");
const columns_header = @import("../widgets/columns_header.zig");
const entry = @import("entry.zig");
const select = @import("select.zig");
const drag = @import("drag.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const PaneId = app.pane.PaneId;
const Column = app.prefs.Column;

const order = [_]Column{ .name, .modified, .kind, .size };

fn sortKeyOf(col: Column) app.ordering.SortKey {
    return switch (col) {
        .name => .name,
        .modified => .modified,
        .kind => .kind,
        .size => .size,
    };
}

/// The columns shown: Kind is hidden in a dual pane and in global search.
fn shown(w: *Win, id: PaneId) []const Column {
    if (w.tabs.activeTab().dual_pane or w.tabs.isGlobalSearch(id)) return &.{ .name, .modified, .size };
    return &order;
}

pub fn view(w: *Win, c: *ui.Context, id: PaneId) void {
    const ts = &w.tabs;
    const ex = w.ex;
    const idx = @backingInt(id);
    const p = &w.view.panes[idx];
    const cols = shown(w, id);
    const lay = ts.layout(id);
    // The header's columns from the preferences' widths.
    var hc: [4]columns_header.Column = undefined;
    for (cols, 0..) |col, i| {
        const b = app.prefs.ColumnWidths.bounds(col);
        hc[i] = .{
            .title = switch (col) {
                .name => L.common.text(.name),
                .modified => L.common.text(.dateModified),
                .kind => L.common.text(.type),
                .size => L.common.text(.size),
            },
            .width = ex.prefs.details_columns.get(col),
            .min = b[0],
            .max = b[1],
            .default = (app.prefs.ColumnWidths{}).get(col),
            .alignment = if (col == .size) .end else .start,
        };
    }
    // The name column gives way so the others fit (min 120).
    const avail = p.list.view.w - 12;
    if (avail > 0) {
        var others: f32 = 0;
        for (hc[1..cols.len]) |h| others += h.width;
        const fit = @max(120, avail - others);
        if (fit < hc[0].width) hc[0].width = fit;
    }
    var sort: ?columns_header.Sort = null;
    for (cols, 0..) |col, i| if (sortKeyOf(col) == lay.sort_key) {
        sort = .{ .column = i, .descending = lay.sort_dir == .desc };
    };
    const before = sort;
    const hr = columns_header.header(c, hc[0..cols.len], &sort, .{ .inset = 4, .key = "columns-header" });
    if (hr.resizing) |i| if (i < cols.len) ex.prefs.setColumnWidth(cols[i], hc[i].width, false);
    if (hr.committed) |i| if (i < cols.len) ex.prefs.setColumnWidth(cols[i], hc[i].width, true);
    if (hr.sorted) if (sort) |s| {
        const path = ts.paneState(id).path;
        const key = sortKeyOf(cols[s.column]);
        if (before == null or before.?.column != s.column) {
            ex.layouts.setSort(path, key) catch {};
            ex.layouts.setSortDirection(path, if (key == .name or key == .kind) .asc else .desc) catch {};
        } else ex.layouts.setSortDirection(path, if (s.descending) .desc else .asc) catch {};
    };
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = c.theme.border }, .none, null);

    const list = ts.visibleEntries(id);
    select.sync(w, c, id);
    select.reveal(w, id);
    const m = theme.metrics(c);
    var vl = vlist.begin(c, &p.list, .{
        .count = list.len,
        .groups = entry.groups(w, id),
        .selection = &p.sel,
        .padding = .{ .left = 4, .right = 4, .top = 2, .bottom = 8 },
        .row_height = m.row,
        .key = "details-list",
    });
    while (vl.next()) |item| row(w, c, id, list[item.index], hc[0..cols.len], cols, item);
    var r = vl.end();
    select.focus(w, c, id, p.list.id);
    if (r.header_toggled) |gi| entry.toggleGroup(w, id, gi);
    select.handle(w, c, id, &r, true);
    marquee.draw(c, &p.marquee, &p.list);
}

fn row(w: *Win, c: *ui.Context, id: PaneId, e: fs.FileEntry, hc: []const columns_header.Column, cols: []const Column, item: vlist.Item) void {
    const th = c.theme;
    const prefs = &w.ex.prefs;
    if (entry.faded(w, e)) c.node(item.box).style.opacity = theme.metrics(c).faded;
    drag.folderTarget(w, c, item.box, e);
    const fi = entry.icon(e);
    const st: ui.TextStyle = .{ .size = theme.fontSize(c, 13) };
    for (cols, hc) |col, h| switch (col) {
        .name => {
            // The row's gap (8) between cells comes off each cell.
            _ = c.open(.{ .direction = .row, .width = .{ .px = h.width - 16 }, .gap = 8, .align_items = .center }, null);
            icons.withGitBadge(c, fi.name, .{ .size = theme.metrics(c).file_icon, .tone = fi.tone, .frame = 16 }, entry.gitStatus(w, e));
            if (!entry.renameField(w, c, id, e, .fill, false)) {
                const tags = entry.tagColors(w, c, e.path);
                const tag_w: f32 = if (tags.len > 0) @as(f32, @floatFromInt(tags.len)) * 10 + 4 else 0;
                common.fitText(c, app.format.displayName(e, prefs.show_file_extensions), st, h.width - 40 - tag_w);
                if (tags.len > 0) icons.tagDots(c, tags, 8);
            }
            c.end();
        },
        .modified => cell(c, entry.dateText(w, c, e), h.width, false),
        .kind => cell(c, entry.kindText(c, e), h.width, false),
        .size => cell(c, entry.sizeText(w, c, e), h.width + 8, true),
    };
    _ = th;
}

fn cell(c: *ui.Context, s: []const u8, width: f32, end: bool) void {
    _ = c.open(.{ .direction = .row, .width = .{ .px = width - 8 }, .padding = .xy(8, 0), .justify = if (end) .end else .start }, null);
    common.fitText(c, s, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted }, width - 24);
    c.end();
}
