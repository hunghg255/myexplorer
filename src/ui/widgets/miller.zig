//! Miller columns: a row of fixed-width columns, each a virtual list of
//! one folder's entries, scrolling sideways; a new column glides into
//! view. Up and Down move in the focused column, Right opens, Left goes
//! back, Enter activates. The app keeps the columns and their choices.
//!
//!     var m = miller.begin(c, &s.miller, s.column_specs, .{});
//!     while (m.nextColumn()) |col| while (m.next()) |row| entryRow(c, s.cols[col][row]);
//!     const r = m.end();
//!     if (r.select) |p| s.choose(p.column, p.row); // shows the next column
//!     if (r.back) |col| s.focusColumn(col - 1);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");

pub const Column = struct {
    count: usize,
    selected: ?usize = null,
};

pub const Options = struct {
    column_width: f32 = 220,
    row_height: f32 = 28,
    key: ?[]const u8 = null,
};

pub const State = struct {
    /// The column the keyboard moves in.
    focus_column: usize = 0,
    last_count: usize = 0,
    last_width: f32 = 0,
    scroll_target: ?f32 = null,
};

pub const Pos = struct { column: usize, row: usize };

pub const Result = struct {
    /// A row was chosen (a click or Up and Down).
    select: ?Pos = null,
    /// Right on a row, or a click on a folder: open it.
    open: ?Pos = null,
    /// Left in a column: back to the one before it.
    back: ?usize = null,
    /// Enter or a double click.
    activated: ?Pos = null,
    menu: ?Pos = null,
    menu_at: ui.Point = .{},
};

pub const Miller = struct {
    c: *ui.Context,
    s: *State,
    columns: []const Column,
    opts: Options,
    id: u64,
    col: usize = 0,
    in_column: bool = false,
    rows: ?ui.ListRows = null,
    in_row: bool = false,
    result: Result = .{},

    /// The next column's index, its list open.
    pub fn nextColumn(m: *Miller) ?usize {
        const c = m.c;
        m.closeColumn();
        if (m.col >= m.columns.len) return null;
        const ci = m.col;
        m.col += 1;
        const th = c.theme;
        c.next_key_int = ci;
        _ = c.open(.{ .width = .{ .px = m.opts.column_width }, .height = .fill, .border = th.border, .padding = .{ .right = 1 } }, null);
        m.in_column = true;
        const col = m.columns[ci];
        const list_id = c.peekId(null);
        // A column appearing shows its chosen row.
        var to: ?f32 = null;
        if (c.rects.get(list_id) == null) if (col.selected) |sel| {
            to = @max(0, @as(f32, @floatFromInt(sel)) * m.opts.row_height - 80);
        };
        m.rows = ui.list(c, .{ .count = col.count, .row_height = m.opts.row_height, .padding = .all(4), .scroll_to = to });
        return ci;
    }

    fn closeColumn(m: *Miller) void {
        m.closeRow();
        if (m.rows) |*r| r.end();
        m.rows = null;
        if (m.in_column) m.c.end();
        m.in_column = false;
    }

    fn closeRow(m: *Miller) void {
        if (m.in_row) m.c.end();
        m.in_row = false;
    }

    /// The next row of the open column, its box open for its content.
    pub fn next(m: *Miller) ?usize {
        const c = m.c;
        m.closeRow();
        const rows = &(m.rows orelse return null);
        const i = rows.next() orelse return null;
        const ci = m.col - 1;
        const col = m.columns[ci];
        const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.opts.row_height }, .padding = .xy(8, 0), .gap = 8, .align_items = .center, .radius = 4 }, null);
        m.in_row = true;
        const it = c.interact(box, .{});
        const tk = theme.tokens(c);
        const chosen = col.selected == i;
        const focused_col = m.s.focus_column == ci;
        const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.instant));
        if (chosen) {
            c.node(box).style.background = if (focused_col) tk.selection else c.theme.surface_hover;
        } else if (hover > 0.01) c.node(box).style.background = tk.hover.alpha(tk.hover.a * hover);
        if (it.pressed and c.input.pressed) {
            m.result.select = .{ .column = ci, .row = i };
            m.s.focus_column = ci;
            c.focus = m.id;
            c.changed = true;
        }
        if (it.double_clicked) m.result.activated = .{ .column = ci, .row = i };
        if (it.hovered and c.hot == it.id and c.input.right_pressed) {
            m.result.menu = .{ .column = ci, .row = i };
            m.result.menu_at = c.input.mouse;
        }
        c.describe(it.id, .{ .role = .list_item, .selected = chosen });
        return i;
    }

    pub fn end(m: *Miller) Result {
        const c = m.c;
        while (m.nextColumn()) |_| {}
        m.closeColumn();
        c.end();
        m.keys();
        m.follow();
        return m.result;
    }

    fn keys(m: *Miller) void {
        const c = m.c;
        if (c.focus != m.id or m.columns.len == 0) return;
        const ci = @min(m.s.focus_column, m.columns.len - 1);
        const col = m.columns[ci];
        const k = c.input.key orelse return;
        switch (k) {
            .down, .up, .home, .end => {
                if (col.count == 0) return;
                const cur = col.selected;
                const to: usize = switch (k) {
                    .down => if (cur) |i| @min(i + 1, col.count - 1) else 0,
                    .up => if (cur) |i| i -| 1 else 0,
                    .home => 0,
                    else => col.count - 1,
                };
                m.result.select = .{ .column = ci, .row = to };
            },
            .right => if (col.selected) |i| {
                m.result.open = .{ .column = ci, .row = i };
                if (ci + 1 < m.columns.len) m.s.focus_column = ci + 1;
            },
            .left => if (ci > 0) {
                m.result.back = ci;
                m.s.focus_column = ci - 1;
            },
            .enter => if (col.selected) |i| {
                m.result.activated = .{ .column = ci, .row = i };
            },
            else => return,
        }
        c.input.key = null;
        c.changed = true;
    }

    /// Glides to the last column when columns come, and keeps it in view
    /// when the view narrows (a pane opening beside it).
    fn follow(m: *Miller) void {
        const c = m.c;
        const total = m.opts.column_width * @as(f32, @floatFromInt(m.columns.len));
        // Until laid out, the view's width is unknown: decide next frame.
        const view_w = (c.rects.get(m.id) orelse {
            c.animationFrame();
            return;
        }).w;
        const max = @max(0, total - view_w);
        if (m.columns.len != m.s.last_count or view_w != m.s.last_width) {
            if (m.columns.len > m.s.last_count or view_w < m.s.last_width) m.s.scroll_target = max;
            m.s.last_count = m.columns.len;
            m.s.last_width = view_w;
        }
        const target = @min(m.s.scroll_target orelse return, max);
        const at = c.scroll.get(m.id) orelse 0;
        var nx = target;
        if (!ui.motion.reduced(c)) nx = at + (target - at) * (1 - @exp(-theme.Motion.speed(theme.Motion.base) * @min(c.dt, 0.1)));
        if (@abs(target - nx) < 0.5) {
            nx = target;
            m.s.scroll_target = null;
        } else c.animationFrame();
        c.scroll.put(c.gpa, m.id, nx) catch {};
    }
};

pub fn begin(c: *ui.Context, s: *State, columns: []const Column, opts: Options) Miller {
    const id = c.peekId(opts.key);
    const box = c.open(.{ .direction = .row, .width = .fill, .height = .fill, .scroll = true }, opts.key);
    _ = c.interact(box, .{ .focusable = true });
    if (s.focus_column >= columns.len and columns.len > 0) s.focus_column = columns.len - 1;
    return .{ .c = c, .s = s, .columns = columns, .opts = opts, .id = id };
}

const testing = std.testing;

const Demo = struct {
    m: State = .{},
    cols: [6]Column = undefined,
    n: usize = 1,
    opened: ?Pos = null,

    fn init() Demo {
        var d: Demo = .{};
        for (&d.cols) |*col| col.* = .{ .count = 40 };
        return d;
    }

    fn view(d: *Demo, c: *ui.Context) void {
        var m = begin(c, &d.m, d.cols[0..d.n], .{});
        while (m.nextColumn()) |ci| while (m.next()) |row| ui.text(c, c.print("c{d} r{d}", .{ ci, row }), .{ .size = 12 });
        const r = m.end();
        if (r.select) |p| {
            d.cols[p.column].selected = p.row;
            // Choosing a folder shows its column.
            d.n = @min(p.column + 2, d.cols.len);
            d.cols[p.column + 1 .. d.n][0].selected = null;
        }
        if (r.open) |p| d.opened = p;
        if (r.back) |ci| {
            d.n = ci + 1;
        }
    }
};

test "choosing opens the next column, keys move between columns" {
    var d = Demo.init();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 500, .height = 300 });
    defer t.deinit();
    try t.clickText("c0 r2");
    try testing.expectEqual(@as(?usize, 2), d.cols[0].selected);
    try testing.expectEqual(@as(usize, 2), d.n);
    try testing.expect(t.hasText("c1 r0"));
    t.key(.down);
    try testing.expectEqual(@as(?usize, 3), d.cols[0].selected);
    t.key(.right);
    try testing.expectEqual(@as(usize, 1), d.m.focus_column);
    t.key(.down);
    try testing.expectEqual(@as(?usize, 0), d.cols[1].selected);
    try testing.expectEqual(@as(usize, 3), d.n);
    t.key(.left);
    try testing.expectEqual(@as(usize, 0), d.m.focus_column);
}

test "new columns scroll into view" {
    var d = Demo.init();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 500, .height = 300 });
    defer t.deinit();
    try t.clickText("c0 r1");
    try t.clickText("c1 r1");
    try t.clickText("c2 r1");
    t.settle(2);
    try testing.expectEqual(@as(usize, 4), d.n);
    const r = t.findText("c3 r0") orelse return error.TextNotFound;
    try testing.expect(r.x + r.w <= 500);
    try testing.expect(t.findText("c0 r1") == null or t.findText("c0 r1").?.x < 0);
}

test "the last column shows from the first frame" {
    var d = Demo.init();
    d.n = 5;
    for (d.cols[0..4]) |*col| col.selected = 1;
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 500, .height = 300 });
    defer t.deinit();
    t.settle(2);
    const r = t.findText("c4 r0") orelse return error.TextNotFound;
    try testing.expect(r.x >= 0 and r.x + r.w <= 500);
}
