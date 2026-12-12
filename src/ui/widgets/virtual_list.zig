//! A virtual list for folders of 100k entries: rows (details) or a grid
//! (tiles, as many columns as fit), optionally in groups whose headers
//! collapse. Only what is in view is built. It has a keyboard cursor
//! (arrows by row or by cell, Home, End, Page keys, Enter, Ctrl+A),
//! scrolls an index into view, and reports clicks, presses (to start a
//! drag), double clicks, right clicks and presses on blank space (to start
//! a marquee). `Result.apply` runs VeloFiles' selection rules.
//!
//!     var vl = virtual_list.begin(c, &s.list, .{ .count = n, .mode = .grid, .selection = &s.sel });
//!     while (vl.next()) |item| fileCell(c, s.entries[item.index]);
//!     const r = vl.end();
//!     r.apply(&s.sel, &s.list);
//!     if (r.activated) |i| s.open(i);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const layout = @import("virtual_layout.zig");
const selection = @import("selection.zig");

pub const Mode = layout.Mode;
pub const Group = layout.Group;
pub const Geometry = layout.Geometry;
pub const Selection = selection.Selection;
pub const Mods = selection.Mods;

pub const Options = struct {
    count: usize,
    mode: Mode = .rows,
    groups: []const Group = &.{},
    row_height: f32 = 28,
    header_height: f32 = 32,
    /// A grid cell's size.
    cell_width: f32 = 116,
    cell_height: f32 = 164,
    /// Between grid cells, both ways.
    gap: f32 = 8,
    padding: ui.Edges = .{},
    min_columns: usize = 2,
    max_columns: usize = 14,
    width: ui.Length = .fill,
    height: ui.Length = .fill,
    /// Points built beyond each edge of the view.
    overscan: f32 = 120,
    /// Draws the chosen items and the cursor.
    selection: ?*const Selection = null,
    key: ?[]const u8 = null,
};

/// Kept by the app.
pub const State = struct {
    cursor: ?usize = null,
    /// Scrolls this item into view in the next frame.
    reveal: ?usize = null,
    /// Scrolls to this offset in the next frame.
    scroll_to: ?f32 = null,
    // The last frame's, for hit tests (the marquee).
    geometry: Geometry = .{ .count = 0 },
    view: ui.Rect = .{},
    offset: f32 = 0,
    padding: ui.Edges = .{},
    id: u64 = 0,

    /// Content coordinates of a window point.
    pub fn toContent(s: *const State, p: ui.Point) ui.Point {
        return .{ .x = p.x - s.view.x - s.padding.left, .y = p.y - s.view.y - s.padding.top + s.offset };
    }

    /// The item under a window point.
    pub fn itemAt(s: *const State, p: ui.Point) ?usize {
        const q = s.toContent(p);
        return s.geometry.itemAt(q.x, q.y);
    }
};

pub const Result = struct {
    /// Pressed and released on an item.
    clicked: ?usize = null,
    /// The button went down on an item (a drag may follow).
    pressed: ?usize = null,
    double_clicked: ?usize = null,
    menu: ?usize = null,
    menu_at: ui.Point = .{},
    /// The button went down on blank space (a marquee may follow).
    blank_pressed: bool = false,
    blank_clicked: bool = false,
    blank_menu: bool = false,
    /// The keyboard moved the cursor (`State.cursor`).
    moved: bool = false,
    /// Enter on the cursor, or a double click.
    activated: ?usize = null,
    select_all: bool = false,
    mods: Mods = .{},
    header_toggled: ?usize = null,
    header_menu: ?usize = null,
    focused: bool = false,

    /// VeloFiles' rules: a press on an item not chosen chooses it, a click
    /// on a chosen one (no drag) chooses it alone, Ctrl toggles, Shift
    /// extends; a right click on an item not chosen chooses it; a click on
    /// blank space clears; keys move and extend.
    pub fn apply(r: Result, sel: *Selection, s: *State) void {
        if (r.pressed) |i| {
            if (!sel.isSelected(i) or r.mods.ctrl or r.mods.shift) sel.click(i, r.mods);
            s.cursor = i;
        }
        if (r.clicked) |i| if (sel.isSelected(i) and !r.mods.ctrl and !r.mods.shift and r.pressed == null) sel.selectOnly(i);
        if (r.menu) |i| if (!sel.isSelected(i)) {
            sel.selectOnly(i);
            s.cursor = i;
        };
        if (r.blank_clicked and !r.mods.ctrl and !r.mods.shift) sel.clear();
        if (r.moved) if (s.cursor) |i| sel.moveCursor(i, r.mods);
        if (r.select_all) sel.selectAll();
    }
};

pub const Item = struct {
    index: usize,
    /// The item's box, to style further.
    box: u32,
    hovered: bool,
};

pub const VirtualList = struct {
    c: *ui.Context,
    s: *State,
    opts: Options,
    geo: Geometry,
    lines: layout.Lines,
    id: u64,
    result: Result = .{},
    /// The open grid row's remaining items.
    row_next: usize = 0,
    row_end: usize = 0,
    in_row: bool = false,
    in_item: bool = false,
    last_bottom: f32 = 0,

    /// The next item in view, its box open for its content.
    pub fn next(vl: *VirtualList) ?Item {
        const c = vl.c;
        vl.closeItem();
        while (true) {
            if (vl.in_row and vl.row_next < vl.row_end) {
                const i = vl.row_next;
                vl.row_next += 1;
                return vl.openItem(i);
            }
            if (vl.in_row) {
                c.end();
                vl.in_row = false;
            }
            const line = vl.lines.next() orelse return null;
            vl.last_bottom = line.y + line.h;
            switch (line.kind) {
                .header => |gi| vl.header(gi, line.h),
                .items => |run| {
                    if (vl.opts.mode == .rows) {
                        return vl.openItem(run.first);
                    }
                    c.next_key_int = 0x6000_0000 + run.first;
                    _ = c.open(.{ .direction = .row, .gap = vl.geo.gap, .height = .{ .px = line.h }, .padding = .{ .bottom = vl.geo.gap } }, null);
                    vl.in_row = true;
                    vl.row_next = run.first;
                    vl.row_end = run.first + run.count;
                },
            }
        }
    }

    fn closeItem(vl: *VirtualList) void {
        if (!vl.in_item) return;
        vl.c.end();
        vl.in_item = false;
    }

    fn openItem(vl: *VirtualList, i: usize) Item {
        const c = vl.c;
        const th = c.theme;
        const tk = theme.tokens(c);
        const m = theme.metrics(c);
        const grid = vl.opts.mode == .grid;
        c.next_key_int = i;
        const box = c.open(if (grid) .{
            .width = .{ .px = vl.geo.cell_w },
            .height = .{ .px = vl.geo.item_h },
            .padding = .all(6),
            .gap = 4,
            .align_items = .center,
            .radius = m.radius,
        } else .{
            .direction = .row,
            .width = .fill,
            .height = .{ .px = vl.geo.item_h },
            .padding = .xy(8, 0),
            .gap = 8,
            .align_items = .center,
            .radius = 4,
        }, null);
        vl.in_item = true;
        const it = c.interact(box, .{});
        const r = &vl.result;
        if (it.pressed and c.input.pressed) {
            r.pressed = i;
            vl.takeMods();
            // The list keeps the keyboard's focus.
            c.focus = vl.id;
        }
        if (it.clicked) {
            r.clicked = i;
            vl.takeMods();
        }
        if (it.double_clicked) {
            r.double_clicked = i;
            r.activated = i;
        }
        if (it.hovered and c.hot == it.id and c.input.right_pressed) {
            r.menu = i;
            r.menu_at = c.input.mouse;
        }
        const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.instant));
        const chosen = if (vl.opts.selection) |sel| sel.isSelected(i) else false;
        const n = c.node(box);
        if (chosen) {
            n.style.background = tk.selection.mix(th.accent, 0.08 * hover);
        } else if (hover > 0.01) n.style.background = tk.hover.alpha(tk.hover.a * hover);
        const multi = if (vl.opts.selection) |sel| sel.count() > 1 else false;
        if (vl.s.cursor == i and c.focus == vl.id and (multi or c.focus_visible)) n.style.border = th.accent;
        c.describe(it.id, .{ .role = .list_item, .selected = chosen, .pos_in_set = @intCast(i + 1), .set_size = @intCast(vl.opts.count) });
        return .{ .index = i, .box = box, .hovered = it.hovered };
    }

    fn takeMods(vl: *VirtualList) void {
        const in = vl.c.input;
        vl.result.mods = .{ .shift = in.shift, .ctrl = in.adding() };
    }

    fn header(vl: *VirtualList, gi: usize, h: f32) void {
        const c = vl.c;
        const th = c.theme;
        const gr = vl.geo.group(gi);
        c.next_key_int = 0x7000_0000 + gi;
        const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = h }, .padding = .xy(6, 0), .gap = 6, .align_items = .center, .radius = 4, .control = true }, null);
        defer c.end();
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.instant));
        if (hover > 0.01) c.node(box).style.background = theme.tokens(c).hover.alpha(0.5 * hover);
        if (it.clicked) {
            vl.result.header_toggled = gi;
            c.changed = true;
        }
        if (it.hovered and c.input.right_pressed) {
            vl.result.header_menu = gi;
            vl.result.menu_at = c.input.mouse;
        }
        icons.icon(c, if (gr.collapsed) "chevron-right" else "chevron-down", .{ .size = 12, .tone = .muted });
        ui.text(c, gr.label, .{ .size = theme.fontSize(c, 13), .weight = .semibold, .color = th.accentInk() });
        ui.text(c, c.print("{d}", .{gr.count}), .{ .size = theme.fontSize(c, 12), .color = th.muted });
        _ = c.leaf(.{ .grow = 1, .height = .{ .px = 1 }, .background = th.border }, .none, null);
        c.describe(it.id, .{ .role = .button, .label = gr.label, .expanded = !gr.collapsed });
    }

    pub fn end(vl: *VirtualList) Result {
        const c = vl.c;
        vl.closeItem();
        while (vl.next()) |_| vl.closeItem();
        const total = vl.geo.total();
        const after = total - vl.last_bottom;
        if (after > 0.01) _ = c.leaf(.{ .height = .{ .px = after } }, .none, "vl-after");
        c.end();
        vl.keys();
        vl.result.focused = c.focus == vl.id;
        return vl.result;
    }

    fn keys(vl: *VirtualList) void {
        const c = vl.c;
        if (c.focus != vl.id or vl.opts.count == 0) return;
        const g = vl.geo;
        if (c.shortcut(.{ .key = 'a', .cmd = true })) {
            vl.result.select_all = true;
            return;
        }
        const k = c.input.key orelse return;
        const n = vl.opts.count;
        const cur = vl.s.cursor;
        const page_rows: isize = @intFromFloat(@max(1, @floor(vl.s.view.h / g.pitch()) - 1));
        const grid = vl.opts.mode == .grid;
        const to: ?usize = switch (k) {
            .down => if (cur) |i| g.stepRows(i, 1) else 0,
            .up => if (cur) |i| g.stepRows(i, -1) else 0,
            .right => if (!grid) null else if (cur) |i| @min(n - 1, i + 1) else 0,
            .left => if (!grid) null else if (cur) |i| i -| 1 else 0,
            .home => 0,
            .end => n - 1,
            .page_down => if (cur) |i| g.stepRows(i, page_rows) else 0,
            .page_up => if (cur) |i| g.stepRows(i, -page_rows) else 0,
            .enter => {
                c.input.key = null;
                vl.result.activated = cur;
                return;
            },
            else => null,
        };
        const i = to orelse return;
        c.input.key = null;
        vl.s.cursor = i;
        vl.s.reveal = i;
        vl.result.moved = true;
        vl.result.mods = .{ .shift = c.input.shift };
        c.changed = true;
    }
};

pub fn begin(c: *ui.Context, s: *State, opts: Options) VirtualList {
    const id = c.peekId(opts.key);
    const last = c.rects.get(id);
    const view: ui.Rect = last orelse .{ .w = c.size.w, .h = c.size.h };
    const content_w = @max(0, view.w - opts.padding.left - opts.padding.right);
    const grid = opts.mode == .grid;
    const cols = if (grid) layout.columnsFor(content_w, opts.cell_width, opts.gap, opts.min_columns, opts.max_columns) else 1;
    const geo: Geometry = .{
        .mode = opts.mode,
        .count = opts.count,
        .groups = opts.groups,
        .item_h = if (grid) opts.cell_height else opts.row_height,
        .header_h = opts.header_height,
        .cols = cols,
        .cell_w = if (grid) opts.cell_width else content_w,
        .gap = if (grid) opts.gap else 0,
    };
    const view_h = @max(0, view.h - opts.padding.top - opts.padding.bottom);
    const max_scroll = @max(0, geo.total() + opts.padding.top + opts.padding.bottom - view.h);
    if (s.scroll_to) |y| {
        c.scroll.put(c.gpa, id, y) catch {};
        s.scroll_to = null;
    }
    if (s.reveal) |i| {
        s.reveal = null;
        if (geo.itemRect(i)) |r| {
            const at = c.scroll.get(id) orelse 0;
            const top = r.y;
            var to = at;
            if (top < at) to = top else if (top + r.h > at + view_h) to = top + r.h - view_h;
            if (to != at) c.scroll.put(c.gpa, id, to) catch {};
        }
    }
    if (c.scroll.getPtr(id)) |sc| sc.* = std.math.clamp(sc.*, 0, max_scroll);
    const offset = c.scroll.get(id) orelse 0;
    const box = c.open(.{ .width = opts.width, .height = opts.height, .padding = opts.padding, .scroll = true }, opts.key);
    std.debug.assert(c.node(box).id == id);
    const it = c.interact(box, .{ .focusable = true });
    var result: Result = .{};
    if (c.hot == id) {
        if (it.pressed and c.input.pressed) {
            result.blank_pressed = true;
            result.mods = .{ .shift = c.input.shift, .ctrl = c.input.adding() };
        }
        if (it.clicked) result.blank_clicked = true;
        if (c.input.right_pressed) {
            result.blank_menu = true;
            result.menu_at = c.input.mouse;
        }
    }
    c.describe(id, .{ .role = .list, .set_size = @intCast(opts.count), .multiselectable = opts.selection != null });
    s.geometry = geo;
    s.view = view;
    s.offset = offset;
    s.padding = opts.padding;
    s.id = id;
    const y0 = @max(0, offset - opts.padding.top - opts.overscan);
    const lines = geo.lines(y0, offset + view_h + opts.overscan);
    // The room of the lines above the first in view.
    var peek = lines;
    const first_y = if (peek.next()) |l| l.y else geo.total();
    if (first_y > 0.01) _ = c.leaf(.{ .height = .{ .px = first_y } }, .none, "vl-before");
    return .{ .c = c, .s = s, .opts = opts, .geo = geo, .lines = lines, .id = id, .result = result, .last_bottom = first_y };
}
