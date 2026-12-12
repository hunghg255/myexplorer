//! Grid view: icon cells in four sizes (xl, lg, md, sm) with the name
//! under the icon, group headers and marquee selection.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const vlist = @import("../widgets/virtual_list.zig");
const common = @import("../widgets/common.zig");
const marquee = @import("../widgets/marquee.zig");
const entry = @import("entry.zig");
const sys_icon = @import("sys_icon.zig");
const select = @import("select.zig");
const drag = @import("drag.zig");
const Win = glue.Win;
const PaneId = app.pane.PaneId;

pub const Cell = struct { width: f32, icon: f32, height: f32 };

pub fn cellOf(size: app.folder_layouts.GridSize, compact: bool) Cell {
    const k: f32 = if (compact) 12 else 0;
    return switch (size) {
        .xl => .{ .width = 192, .icon = 104, .height = 244 - k },
        .lg => .{ .width = 148, .icon = 72, .height = 196 - k },
        .md => .{ .width = 116, .icon = 48, .height = 164 - k },
        .sm => .{ .width = 92, .icon = 32, .height = 124 - k },
    };
}

pub fn view(w: *Win, c: *ui.Context, id: PaneId) void {
    const ts = &w.tabs;
    const p = &w.view.panes[@backingInt(id)];
    const lay = ts.layout(id);
    const compact = w.ex.prefs.compact_view;
    const cs = cellOf(lay.grid_size, compact);
    const list = ts.visibleEntries(id);
    select.sync(w, c, id);
    select.reveal(w, id);
    var vl = vlist.begin(c, &p.list, .{
        .count = list.len,
        .mode = .grid,
        .groups = entry.groups(w, id),
        .selection = &p.sel,
        .cell_width = cs.width,
        .cell_height = cs.icon + 72,
        .gap = if (compact) 6 else 8,
        .padding = .all(if (compact) 8 else 12),
        .key = "grid-list",
    });
    while (vl.next()) |item| cell(w, c, id, list[item.index], cs, item);
    var r = vl.end();
    select.focus(w, c, id, p.list.id);
    if (r.header_toggled) |gi| entry.toggleGroup(w, id, gi);
    select.handle(w, c, id, &r, true);
    marquee.draw(c, &p.marquee, &p.list);
    ts.setGridColumns(id, @intCast(@max(1, p.list.geometry.cols)));
}

fn cell(w: *Win, c: *ui.Context, id: PaneId, e: fs.FileEntry, cs: Cell, item: vlist.Item) void {
    if (entry.faded(w, e)) c.node(item.box).style.opacity = theme.metrics(c).faded;
    drag.folderTarget(w, c, item.box, e);
    // xl and lg cells show pictures' thumbnails (VeloFiles: thumb h 160 / 112).
    const thumb: ?u32 = if (!sys_icon.systemFor(w, e)) null else if (cs.icon >= 104) 256 else if (cs.icon >= 72) 192 else null;
    const box_h: f32 = if (cs.icon >= 104) 160 else if (cs.icon >= 72) 112 else cs.icon + 8;
    _ = c.open(.{ .width = .fill, .height = .{ .px = if (thumb != null) box_h else cs.icon + 8 }, .align_items = .center, .justify = .end }, null);
    sys_icon.draw(w, c, e, .{ .size = cs.icon, .git = entry.gitStatus(w, e), .thumbnail = thumb, .thumb_box = .{ .w = cs.width - 16, .h = box_h } });
    c.end();
    if (entry.renameField(w, c, id, e, .fill, true)) return;
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 4, .justify = .center, .align_items = .start }, null);
    const tags = entry.tagColors(w, c, e.path);
    if (tags.len > 0) icons.tagDots(c, tags, 7);
    const name = app.format.displayName(e, w.ex.prefs.show_file_extensions);
    const st: ui.TextStyle = .{ .size = theme.fontSize(c, if (cs.icon <= 32) 12 else 13) };
    const room = cs.width - 12 - @as(f32, if (tags.len > 0) 12 else 0);
    // Short names centered on one line; long ones wrap.
    if (common.textWidth(c, name, st) <= room) ui.text(c, name, st) else {
        var wst = st;
        wst.wrap = true;
        ui.text(c, name, wst);
    }
    c.end();
}
