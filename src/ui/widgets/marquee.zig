//! Rubber-band selection over a virtual list or grid: a press on blank
//! space that moves more than 5 points draws a rectangle and selects the
//! items it touches (Shift adds to, Ctrl toggles against, what was chosen
//! as it began). Near an edge the list scrolls along; the rectangle keeps
//! its start in the content. Call after the list's `end`:
//!
//!     var r = vl.end();
//!     _ = marquee.update(c, &s.marquee, &s.list, &s.sel, &r, .{});
//!     r.apply(&s.sel, &s.list);
//!     marquee.draw(c, &s.marquee, &s.list);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const vlist = @import("virtual_list.zig");
const layout = @import("virtual_layout.zig");
const Selection = @import("selection.zig").Selection;

pub const Mode = enum { replace, add, toggle };

pub const Options = struct {
    threshold: f32 = 5,
    /// The band along each edge that scrolls the list.
    edge: f32 = 30,
    /// Points a second the list scrolls at the edge.
    speed: f32 = 900,
    /// The right strip where the scroll bar is: no marquee starts there.
    scrollbar_guard: f32 = 14,
    /// After a marquee, a click on blank space is ignored this long.
    suppress: f32 = 0.15,
};

pub const State = struct {
    gpa: ?std.mem.Allocator = null,
    /// The button is down on blank space; not yet past the threshold.
    pending: bool = false,
    active: bool = false,
    mode: Mode = .replace,
    /// Where it began: in window points, and in the list's content.
    start_window: ui.Point = .{},
    start: ui.Point = .{},
    /// The pointer, in the list's content (follows the scrolling).
    current: ui.Point = .{},
    base: std.bit_set.Dynamic = .{},
    ended_at: f64 = -1,

    pub fn deinit(m: *State) void {
        if (m.gpa) |g| m.base.deinit(g);
        m.* = .{};
    }

    /// The rectangle in content coordinates.
    pub fn rect(m: *const State) layout.Rect {
        return .{
            .x = @min(m.start.x, m.current.x),
            .y = @min(m.start.y, m.current.y),
            .w = @abs(m.current.x - m.start.x),
            .h = @abs(m.current.y - m.start.y),
        };
    }

    /// Whether a marquee ended a moment ago (blank clicks then are not).
    pub fn justEnded(m: *const State, c: *const ui.Context, opts: Options) bool {
        return m.ended_at >= 0 and c.time - m.ended_at < opts.suppress;
    }
};

pub const Result = struct {
    /// The selection changed in this frame.
    changed: bool = false,
    active: bool = false,
    ended: bool = false,
};

/// Follows the pointer: starts, selects, scrolls and ends the marquee.
/// Takes the list's blank click (and its selection rules) while it runs.
pub fn update(c: *ui.Context, m: *State, list: *vlist.State, sel: *Selection, r: *vlist.Result, opts: Options) Result {
    var out: Result = .{};
    const mouse = c.input.mouse;
    if (r.blank_pressed) {
        const in_bar = mouse.x > list.view.x + list.view.w - opts.scrollbar_guard;
        if (!in_bar) {
            m.pending = true;
            m.start_window = mouse;
            m.start = list.toContent(mouse);
            m.current = m.start;
            m.mode = if (r.mods.ctrl) .toggle else if (r.mods.shift) .add else .replace;
        }
    }
    if (m.justEnded(c, opts)) r.blank_clicked = false;
    if (!m.pending and !m.active) return out;
    if (!c.input.down) {
        if (m.active) {
            out.ended = true;
            m.ended_at = c.time;
            r.blank_clicked = false;
        }
        m.pending = false;
        m.active = false;
        return out;
    }
    if (m.pending and !m.active) {
        if (@abs(mouse.x - m.start_window.x) < opts.threshold and @abs(mouse.y - m.start_window.y) < opts.threshold) return out;
        m.pending = false;
        m.active = true;
        const gpa = m.gpa orelse c.gpa;
        if (m.gpa) |g| m.base.deinit(g);
        m.gpa = gpa;
        m.base = sel.snapshot(gpa) catch .{};
        if (m.mode == .replace) m.base.unsetAll();
    }
    // The items no longer chosen by a blank click.
    r.blank_clicked = false;
    autoscroll(c, list, opts);
    m.current = list.toContent(mouse);
    select(m, list, sel);
    out.changed = true;
    out.active = true;
    c.wants_moves = true;
    c.changed = true;
    return out;
}

fn select(m: *State, list: *const vlist.State, sel: *Selection) void {
    if (sel.bits.bit_length != m.base.bit_length) return;
    @memcpy(sel.bits.masks[0..maskCount(sel.bits.bit_length)], m.base.masks[0..maskCount(m.base.bit_length)]);
    const Ctx = struct {
        sel: *Selection,
        mode: Mode,
        fn hit(x: @This(), i: usize) void {
            switch (x.mode) {
                .replace, .add => x.sel.bits.set(i),
                .toggle => x.sel.bits.toggle(i),
            }
        }
    };
    list.geometry.itemsIn(m.rect(), Ctx{ .sel = sel, .mode = m.mode }, Ctx.hit);
}

fn maskCount(bits: usize) usize {
    const w = @bitSizeOf(usize);
    return (bits + w - 1) / w;
}

fn autoscroll(c: *ui.Context, list: *const vlist.State, opts: Options) void {
    const v = list.view;
    const y = c.input.mouse.y;
    var dy: f32 = 0;
    if (y < v.y + opts.edge) dy = -opts.speed * c.dt * std.math.clamp((v.y + opts.edge - y) / opts.edge, 0.2, 2);
    if (y > v.y + v.h - opts.edge) dy = opts.speed * c.dt * std.math.clamp((y - (v.y + v.h - opts.edge)) / opts.edge, 0.2, 2);
    if (dy == 0) return;
    const max = @max(0, list.geometry.total() + list.padding.top + list.padding.bottom - v.h);
    const at = c.scroll.get(list.id) orelse 0;
    const to = std.math.clamp(at + dy, 0, max);
    if (to == at) return;
    c.scroll.put(c.gpa, list.id, to) catch {};
    c.animationFrame();
}

/// Draws the rectangle over the list, clipped to it.
pub fn draw(c: *ui.Context, m: *const State, list: *const vlist.State) void {
    if (!m.active) return;
    const th = c.theme;
    const r = m.rect();
    const v = list.view;
    const at = c.scroll.get(list.id) orelse list.offset;
    var x0 = v.x + list.padding.left + r.x;
    var y0 = v.y + list.padding.top + r.y - at;
    var x1 = x0 + r.w;
    var y1 = y0 + r.h;
    x0 = @max(x0, v.x);
    y0 = @max(y0, v.y);
    x1 = @min(x1, v.x + v.w);
    y1 = @min(y1, v.y + v.h);
    if (x1 <= x0 or y1 <= y0) return;
    _ = ui.overlays.overlay(c, .{
        .absolute = true,
        .offset = .{ .x = x0, .y = y0 },
        .width = .{ .px = x1 - x0 },
        .height = .{ .px = y1 - y0 },
        .background = th.accent.alpha(0.12),
        .border = th.accent.alpha(0.8),
        .radius = 2,
    }, @intFromPtr(m));
    c.end();
    _ = theme;
}

const testing = std.testing;

const Demo = struct {
    gpa: std.mem.Allocator,
    list: vlist.State = .{},
    sel: Selection = .{},
    marquee: State = .{},
    mode: vlist.Mode = .rows,
    ended: bool = false,

    fn view(d: *Demo, c: *ui.Context) void {
        d.sel.resize(d.gpa, 1000) catch {};
        ui.row(c, .{ .width = .fill, .height = .fill, .padding = .all(10) });
        defer ui.end(c);
        var vl = vlist.begin(c, &d.list, .{ .count = 1000, .mode = d.mode, .cell_width = 80, .cell_height = 80, .selection = &d.sel, .padding = .{ .right = 200 } });
        while (vl.next()) |item| ui.text(c, c.print("n{d}", .{item.index}), .{ .size = 12 });
        var r = vl.end();
        const mr = update(c, &d.marquee, &d.list, &d.sel, &r, .{});
        if (mr.ended) d.ended = true;
        r.apply(&d.sel, &d.list);
        draw(c, &d.marquee, &d.list);
    }
};

test "a drag on blank space selects the rows it covers" {
    var d: Demo = .{ .gpa = testing.allocator };
    defer d.sel.deinit(testing.allocator);
    defer d.marquee.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 500, .height = 300 });
    defer t.deinit();
    t.frame();
    // Rows span x 10..290 (padding right 200 leaves blank room to the right).
    t.drag(400, 20, 420, 100);
    try testing.expect(d.ended);
    try testing.expect(d.sel.count() == 0);
    // From blank space across the rows' x range: x 400 -> 100 crosses them.
    t.drag(400, 20, 100, 100);
    try testing.expect(d.sel.isSelected(0) and d.sel.isSelected(3));
    try testing.expect(!d.sel.isSelected(4));
    const before = d.sel.count();
    // Ctrl toggles against what was chosen.
    t.ctx.input.ctrl = true;
    t.drag(400, 20, 100, 40);
    t.ctx.input.ctrl = false;
    try testing.expect(!d.sel.isSelected(0));
    try testing.expect(d.sel.count() < before);
}

test "the marquee scrolls the list at its edge" {
    var d: Demo = .{ .gpa = testing.allocator };
    defer d.sel.deinit(testing.allocator);
    defer d.marquee.deinit();
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 500, .height = 300 });
    defer t.deinit();
    t.frame();
    t.moveTo(400, 30);
    t.ctx.pointerDown();
    t.frame();
    t.ctx.input.mouse = .{ .x = 100, .y = 285 };
    t.advance(0.5);
    try testing.expect(d.list.offset > 50);
    try testing.expect(d.sel.count() > 10);
    t.ctx.pointerUp();
    t.frame();
    try testing.expect(!d.marquee.active);
}
