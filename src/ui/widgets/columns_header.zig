//! A details view's column header: click sorts (again reverses), the
//! active column shows a chevron; each column's right edge drags to resize
//! it within its bounds, and a double click there restores its default.
//! Widths live in the caller's columns, persisted when `committed`.
//!
//!     const r = columns_header.header(c, &s.columns, &s.sort, .{});
//!     if (r.sorted) s.resort();
//!     if (r.committed) |i| s.prefs.saveColumnWidth(i, s.columns[i].width);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");

pub const Align = enum { start, end };

pub const Column = struct {
    title: []const u8,
    width: f32,
    min: f32 = 48,
    max: f32 = 1200,
    /// What a double click on its edge restores.
    default: f32 = 160,
    alignment: Align = .start,
    sortable: bool = true,
    resizable: bool = true,
};

pub const Sort = struct { column: usize, descending: bool = false };

pub const Options = struct {
    height: f32 = 28,
    /// The resize handle's width over a column's right edge.
    grip: f32 = 9,
    /// Room before the first column (a row's gutter).
    inset: f32 = 0,
    key: ?[]const u8 = null,
};

pub const Result = struct {
    sorted: bool = false,
    /// A column being resized in this frame.
    resizing: ?usize = null,
    /// A column whose width the user settled: persist it.
    committed: ?usize = null,
    reset: ?usize = null,
    /// The header was right-clicked (a menu of columns).
    menu: bool = false,
    menu_at: ui.Point = .{},
};

/// The sort after a click on column `i`.
pub fn toggled(sort: ?Sort, i: usize) Sort {
    if (sort) |s| if (s.column == i) return .{ .column = i, .descending = !s.descending };
    return .{ .column = i };
}

pub fn header(c: *ui.Context, columns: []Column, sort: *?Sort, opts: Options) Result {
    const th = c.theme;
    var r: Result = .{};
    const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = opts.height }, .padding = .{ .left = opts.inset }, .align_items = .stretch }, opts.key);
    defer c.end();
    const row_it = c.interact(row, .{});
    if (common.rightClicked(c, row_it) or (row_it.hovered and c.input.right_pressed)) {
        r.menu = true;
        r.menu_at = c.input.mouse;
    }
    const style: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = th.muted };
    for (columns, 0..) |col, i| {
        c.next_key_int = i;
        const cell = c.open(.{ .direction = .row, .width = .{ .px = col.width }, .padding = .xy(8, 0), .gap = 4, .align_items = .center, .justify = if (col.alignment == .end) .end else .start, .control = true }, null);
        const it = c.interact(cell, .{ .focusable = col.sortable, .keys = col.sortable });
        const hover = c.animate(it.id, 0, if (it.hovered and col.sortable) 1 else 0, theme.Motion.speed(theme.Motion.fast));
        if (hover > 0.01) c.node(cell).style.background = theme.tokens(c).hover.alpha(hover * 0.7);
        if (it.focused and c.focus_visible) c.node(cell).style.border = th.ring;
        const active = if (sort.*) |s| s.column == i else false;
        const chevron_w: f32 = if (active) 16 else 0;
        const room = col.width - 16 - chevron_w;
        common.fitText(c, col.title, if (active) .{ .size = style.size, .weight = .semibold, .color = th.text } else style, room);
        if (active) icons.icon(c, if (sort.*.?.descending) "chevron-down" else "chevron-up", .{ .size = 12, .tone = .muted });
        c.end();
        if (it.clicked and col.sortable) {
            sort.* = toggled(sort.*, i);
            r.sorted = true;
            c.changed = true;
        }
        c.describe(it.id, .{ .role = .column_header, .label = col.title, .selected = active });
    }
    // The handles, over the edges, last: on top of the cells.
    var x: f32 = 0;
    for (columns, 0..) |*col, i| {
        x += col.width;
        if (!col.resizable) continue;
        c.next_key_int = 1000 + i;
        const h = c.leaf(.{ .absolute = true, .offset = .{ .x = x - opts.grip / 2, .y = 0 }, .width = .{ .px = opts.grip }, .height = .fill }, .none, null);
        const it = c.interact(h, .{});
        if (it.pressed and c.input.pressed) {
            common.memoSet(c, it.id, 0, col.width);
            common.memoSet(c, it.id, 1, c.input.mouse.x);
            common.memoSet(c, it.id, 2, 0);
        }
        const start_w = common.memoGet(c, it.id, 0, 0);
        const start_x = common.memoGet(c, it.id, 1, 0);
        const moved = common.memoGet(c, it.id, 2, 0);
        if (it.pressed) {
            const w = std.math.clamp(@round(start_w + c.input.mouse.x - start_x), col.min, col.max);
            if (w != col.width) {
                col.width = w;
                common.memoSet(c, it.id, 2, 1);
                c.changed = true;
            }
            r.resizing = i;
        } else if (c.input.released and moved == 1) {
            common.memoSet(c, it.id, 2, 0);
            r.committed = i;
        }
        if (it.double_clicked) {
            col.width = std.math.clamp(col.default, col.min, col.max);
            r.reset = i;
            r.committed = i;
            c.changed = true;
        }
        if (it.hovered or it.pressed) {
            c.cursor = .resize_left_right;
            _ = c.leaf(.{ .absolute = true, .offset = .{ .x = x - 0.5, .y = 6 }, .width = .{ .px = 1 }, .height = .{ .px = opts.height - 12 }, .background = th.border.mix(th.text, 0.25) }, .none, "edge");
        }
    }
    return r;
}

const testing = std.testing;

test "sort toggles" {
    try testing.expectEqual(Sort{ .column = 2 }, toggled(null, 2));
    try testing.expectEqual(Sort{ .column = 2, .descending = true }, toggled(.{ .column = 2 }, 2));
    try testing.expectEqual(Sort{ .column = 1 }, toggled(.{ .column = 2, .descending = true }, 1));
}

const Demo = struct {
    columns: [4]Column = .{
        .{ .title = "Name", .width = 240, .default = 240, .min = 120 },
        .{ .title = "Date modified", .width = 150, .default = 150 },
        .{ .title = "Type", .width = 120, .default = 120 },
        .{ .title = "Size", .width = 90, .default = 90, .alignment = .end },
    },
    sort: ?Sort = .{ .column = 0 },
    sorted: usize = 0,
    committed: ?usize = null,

    fn view(d: *Demo, c: *ui.Context) void {
        ui.column(c, .{ .width = .fill });
        defer ui.end(c);
        const r = header(c, &d.columns, &d.sort, .{});
        if (r.sorted) d.sorted += 1;
        if (r.committed) |i| d.committed = i;
    }
};

test "clicks sort, edges resize within bounds, double click resets" {
    icons.install();
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 700, .height = 60 });
    defer t.deinit();
    try t.clickText("Name");
    try testing.expect(d.sort.?.descending);
    try t.clickText("Type");
    try testing.expectEqual(@as(usize, 2), d.sort.?.column);
    try testing.expect(!d.sort.?.descending);
    try testing.expectEqual(@as(usize, 2), d.sorted);
    // The Name column's edge at x = 240.
    t.drag(240, 14, 300, 14);
    try testing.expectEqual(@as(f32, 300), d.columns[0].width);
    try testing.expectEqual(@as(?usize, 0), d.committed);
    t.drag(300, 14, 0, 14);
    try testing.expectEqual(@as(f32, 120), d.columns[0].width);
    t.doubleClick(120, 14);
    try testing.expectEqual(@as(f32, 240), d.columns[0].width);
}
