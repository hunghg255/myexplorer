//! The File Shelf (`shelf-panel`): a collapsible dock above the status bar
//! that collects items across folders. Header with the count and total
//! size, "Copy here" / "Move here" into the active folder, clear, hide;
//! the items as chips with a remove button; a drop target (`__shelf__`).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const drag = @import("../files/drag.zig");
const entry = @import("../files/entry.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const extra = glue.actions_extra;

pub fn view(w: *Win, c: *ui.Context) void {
    const ex = w.ex;
    if (!ex.shelf.isOpen(w.id)) return;
    const th = c.theme;
    const tk = theme.tokens(c);
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = tk.sidebar_border }, .none, null);
    const hover = w.view.hovered(app.drag_drop.shelf_sentinel);
    const box = c.open(.{ .width = .fill, .padding = .xy(12, 8), .gap = 8, .background = if (hover) th.accent.alpha(0.1) else th.surface.alpha(theme.active(c).materials.surface) }, "shelf-panel");
    drag.target(w, c, box, .{ .id = app.drag_drop.shelf_sentinel, .kind = .shelf, .dest_path = app.drag_drop.shelf_sentinel, .label = L.shelf.text(.title), .priority = 20, .rect = undefined });
    header(w, c);
    items(w, c, hover);
    c.end();
}

fn header(w: *Win, c: *ui.Context) void {
    const ex = w.ex;
    const th = c.theme;
    const n = ex.shelf.count();
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center }, null);
    icons.icon(c, "inbox", .{ .size = 15, .tone = .primary });
    ui.text(c, L.shelf.text(.title), .{ .size = theme.fontSize(c, 13), .weight = .semibold });
    if (n > 0) {
        var b: [32]u8 = undefined;
        ui.text(c, c.print("{d}  ·  {s}", .{ n, app.format.bytes(&b, ex.shelf.totalBytes()) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    }
    ui.spacer(c);
    const can = n > 0 and app.shelf.canTransferTo(w.tabs.currentPath());
    _ = c.open(.{ .direction = .row, .gap = 6 }, "shelf-copy-here-btn");
    if (ui.button(c, L.shelf.text(.copyHere), .{ .size = 12, .icon = "copy", .disabled = !can }).clicked) extra.shelfToCurrent(w, .copy);
    c.end();
    _ = c.open(.{ .direction = .row, .gap = 6 }, "shelf-move-here-btn");
    if (ui.button(c, L.shelf.text(.moveHere), .{ .size = 12, .icon = "folder-input", .variant = .primary, .disabled = !can }).clicked) extra.shelfToCurrent(w, .move);
    c.end();
    _ = c.open(.{ .direction = .row, .gap = 6 }, "shelf-clear-btn");
    if (ui.button(c, L.shelf.text(.clear), .{ .size = 12, .variant = .ghost, .disabled = n == 0 }).clicked) extra.clearShelf(w);
    c.end();
    _ = c.open(.{}, "shelf-close-btn");
    if (common.iconButton(c, "x", .{ .size = 24, .icon_size = 13, .label = L.shelf.text(.hide) }).clicked) extra.toggleShelf(w);
    c.end();
    c.end();
}

fn items(w: *Win, c: *ui.Context, hover: bool) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const list = w.ex.shelf.items.items;
    if (list.len == 0) {
        _ = c.open(.{ .width = .fill, .padding = .xy(8, 10), .align_items = .center, .radius = theme.metrics(c).radius, .border = if (hover) th.accent else th.border, .border_width = 1 }, "shelf-empty-hint");
        ui.text(c, if (hover) L.shelf.text(.dropHere) else L.shelf.text(.emptyHint), .{ .size = theme.fontSize(c, 12), .color = th.muted, .wrap = true });
        c.end();
        return;
    }
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 6, .scroll = true, .padding = .{ .bottom = 4 } }, "shelf-items");
    var remove: ?[]const u8 = null;
    for (list, 0..) |it, i| {
        const e = it.entry;
        c.next_key_int = i;
        const chip = c.open(.{ .direction = .row, .height = .{ .px = 26 }, .padding = .{ .left = 8, .right = 2 }, .gap = 6, .align_items = .center, .radius = theme.metrics(c).radius, .background = tk.hover, .control = true }, "shelf-item");
        const ci = c.interact(chip, .{});
        const fi = entry.icon(e);
        icons.icon(c, fi.name, .{ .size = 14, .tone = fi.tone });
        common.fitText(c, e.name, .{ .size = theme.fontSize(c, 12) }, 180);
        const rm = common.iconButton(c, "x", .{ .size = 20, .icon_size = 11, .label = L.shelf.t(c, .removeItem, .{ .name = e.name }) });
        if (rm.clicked) remove = e.path;
        c.end();
        if (!ci.pressed) common.tooltip(c, ci, e.path, "");
        if (ci.double_clicked) glue.actions.openEntry(w, e, null);
    }
    c.end();
    if (remove) |p| {
        var buf: [4096]u8 = undefined;
        if (p.len <= buf.len) {
            @memcpy(buf[0..p.len], p);
            extra.removeFromShelf(w, buf[0..p.len]);
        }
    }
}
