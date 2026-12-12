//! Resizable split panes: one pane of a size the user drags (a sidebar, a
//! details pane), bounded by `min` and `max`, the other taking the rest
//! but never less than `other_min`. The sized pane may be at the start or
//! the end, and collapses (animated) to nothing. The size reports when a
//! drag ends, to persist it; a double click on the handle restores
//! `default`.
//!
//!     var sp = split.split(c, &s.sidebar_w, .{ .min = 196, .max = 340, .other_min = 420 });
//!     sidebar(c);
//!     sp.second();
//!     main(c);
//!     if (sp.end().committed) s.prefs.saveSidebarWidth(s.sidebar_w);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const common = @import("common.zig");

pub const Side = enum { start, end };

pub const Options = struct {
    /// Which pane has the size: the first (`start`) or the second.
    side: Side = .start,
    vertical: bool = false,
    min: f32 = 0,
    max: f32 = std.math.inf(f32),
    /// The least room the other pane keeps.
    other_min: f32 = 0,
    /// The sized pane is hidden (it eases to nothing).
    collapsed: bool = false,
    /// What a double click on the handle restores.
    default: ?f32 = null,
    width: ui.Length = .fill,
    height: ui.Length = .fill,
    grip: f32 = 8,
    step: f32 = 10,
    key: ?[]const u8 = null,
};

pub const Result = struct {
    /// The size changed in this frame (a drag, a key, a reset).
    changed: bool = false,
    dragging: bool = false,
    /// A drag or a key move finished: the size to persist.
    committed: bool = false,
    reset: bool = false,
};

/// `v` kept within the bounds, and leaving `other_min` of `total` (0:
/// unknown yet).
pub fn clampSize(v: f32, total: f32, o: Options) f32 {
    var x = @min(v, o.max);
    if (total > 0) x = @min(x, total - 1 - o.other_min);
    return @max(x, o.min);
}

pub const Split = struct {
    c: *ui.Context,
    size: *f32,
    opts: Options,
    /// The sized pane's size as drawn in this frame.
    shown: f32,
    total: f32,
    origin: f32,
    in_second: bool = false,
    divider: u32 = 0,
    /// Whether the sized pane shows at all (not fully collapsed): skip
    /// building its content when false.
    visible: bool,

    pub fn second(sp: *Split) void {
        const c = sp.c;
        std.debug.assert(!sp.in_second);
        sp.in_second = true;
        c.end();
        const line: f32 = if (sp.visible) 1 else 0;
        sp.divider = c.leaf(sp.along(.{ .background = theme.tokens(c).sidebar_border }, line, line), .none, "divider");
        _ = c.open(sp.paneStyle(sp.opts.side == .end), "second");
    }

    pub fn end(sp: *Split) Result {
        const c = sp.c;
        if (!sp.in_second) sp.second();
        c.end();
        var result: Result = .{};
        const o = sp.opts;
        if (!sp.visible or o.collapsed) {
            c.end();
            return result;
        }
        // The divider's place along the axis.
        const first_len = if (o.side == .start) sp.shown else sp.total - 1 - sp.shown;
        var hs: ui.Style = .{ .absolute = true };
        const at = first_len + 0.5 - o.grip / 2;
        if (o.vertical) {
            hs.width = .fill;
            hs.height = .{ .px = o.grip };
            hs.offset.y = at;
        } else {
            hs.height = .fill;
            hs.width = .{ .px = o.grip };
            hs.offset.x = at;
        }
        const handle = c.leaf(hs, .none, "handle");
        const it = c.interact(handle, .{ .focusable = true });
        c.describe(it.id, .{ .role = .splitter, .vertical = !o.vertical });
        const mouse = if (o.vertical) c.input.mouse.y else c.input.mouse.x;
        if (it.pressed and c.input.pressed) {
            common.memoSet(c, it.id, 0, mouse - (sp.origin + first_len));
            common.memoSet(c, it.id, 1, 0);
        }
        // Read every frame, so they are kept while the handle is.
        const grab = common.memoGet(c, it.id, 0, 0);
        const moved = common.memoGet(c, it.id, 1, 0);
        if (it.pressed) {
            result.dragging = true;
            const line = mouse - sp.origin - grab;
            const want = if (o.side == .start) line else sp.total - 1 - line;
            if (@abs(want - sp.shown) >= 0.5) {
                result.changed = sp.set(want);
                if (result.changed) common.memoSet(c, it.id, 1, 1);
            }
        } else if (c.input.released and moved == 1) {
            common.memoSet(c, it.id, 1, 0);
            result.committed = true;
        }
        if (it.double_clicked) if (o.default) |d| {
            result.reset = sp.set(d);
            result.changed = result.reset;
            result.committed = true;
        };
        if (it.focused) if (c.input.key) |k| {
            const back = if (o.vertical) k == .up else k == .left;
            const forth = if (o.vertical) k == .down else k == .right;
            if (back or forth) {
                c.input.key = null;
                const sign: f32 = if (forth == (o.side == .start)) 1 else -1;
                result.changed = sp.set(sp.shown + sign * o.step);
                result.committed = result.changed;
            }
        };
        if (it.hovered or it.pressed) c.cursor = if (o.vertical) .resize_up_down else .resize_left_right;
        const lit = c.animate(it.id, 0, if (it.hovered or it.pressed or it.focused) 1 else 0, theme.Motion.speed(theme.Motion.fast));
        c.end();
        if (lit > 0.01) c.node(sp.divider).style.background = theme.tokens(c).sidebar_border.mix(c.theme.accent, lit);
        return result;
    }

    fn set(sp: *Split, v: f32) bool {
        const nv = @round(clampSize(v, sp.total, sp.opts));
        if (nv == sp.size.*) return false;
        sp.size.* = nv;
        sp.c.changed = true;
        return true;
    }

    fn paneStyle(sp: *const Split, sized: bool) ui.Style {
        var st: ui.Style = .{ .clip = true, .direction = .column };
        if (sized) return sp.along(st, sp.shown, 0);
        st = sp.along(st, null, 0);
        if (sp.opts.vertical) st.min_height = sp.opts.other_min else st.min_width = sp.opts.other_min;
        return st;
    }

    fn along(sp: *const Split, base: ui.Style, len: ?f32, min: f32) ui.Style {
        var s = base;
        const l: ui.Length = if (len) |v| .{ .px = v } else .fill;
        if (sp.opts.vertical) {
            s.height = l;
            s.min_height = min;
        } else {
            s.width = l;
            s.min_width = min;
        }
        return s;
    }
};

/// Opens a split and its first pane.
pub fn split(c: *ui.Context, size: *f32, opts: Options) Split {
    const id = c.peekId(opts.key);
    _ = c.open(.{ .direction = if (opts.vertical) .column else .row, .width = opts.width, .height = opts.height, .align_items = .stretch }, opts.key);
    const last = c.rects.get(id);
    const total: f32 = if (last) |r| (if (opts.vertical) r.h else r.w) else 0;
    const origin: f32 = if (last) |r| (if (opts.vertical) r.y else r.x) else 0;
    // Collapsing and expanding ease the pane's size; drags follow at once.
    const open = c.animate(id, 0x5917, if (opts.collapsed) 0 else 1, theme.Motion.speed(theme.Motion.base));
    const shown = @round(clampSize(size.*, total, opts)) * open;
    var sp: Split = .{ .c = c, .size = size, .opts = opts, .shown = @round(shown), .total = total, .origin = origin, .visible = shown >= 0.5 };
    _ = c.open(sp.paneStyle(opts.side == .start), "first");
    return sp;
}

const testing = std.testing;

test "clamp keeps the bounds and the other pane's room" {
    const o: Options = .{ .min = 196, .max = 340, .other_min = 420 };
    try testing.expectEqual(@as(f32, 196), clampSize(100, 1000, o));
    try testing.expectEqual(@as(f32, 340), clampSize(500, 1000, o));
    try testing.expectEqual(@as(f32, 279), clampSize(300, 700, o));
    try testing.expectEqual(@as(f32, 196), clampSize(300, 500, o));
}

const Demo = struct {
    left: f32 = 240,
    right: f32 = 260,
    collapsed: bool = false,
    committed: usize = 0,

    fn view(d: *Demo, c: *ui.Context) void {
        var sp = split(c, &d.left, .{ .min = 196, .max = 340, .other_min = 200, .default = 240 });
        ui.text(c, "Sidebar", .{});
        sp.second();
        {
            var inner = split(c, &d.right, .{ .side = .end, .min = 220, .max = 380, .collapsed = d.collapsed, .key = "details" });
            ui.text(c, "Files", .{});
            inner.second();
            if (inner.visible) ui.text(c, "Details", .{});
            if (inner.end().committed) d.committed += 1;
        }
        if (sp.end().committed) d.committed += 1;
    }
};

test "dragging resizes within bounds and commits on release" {
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 1000, .height = 300 });
    defer t.deinit();
    t.frame();
    t.drag(240, 150, 300, 150);
    try testing.expectEqual(@as(f32, 300), d.left);
    try testing.expectEqual(@as(usize, 1), d.committed);
    t.drag(300, 150, 900, 150);
    try testing.expectEqual(@as(f32, 340), d.left);
    // The end pane grows as its handle moves left.
    t.drag(740, 150, 700, 150);
    try testing.expectEqual(@as(f32, 300), d.right);
    // A double click restores the default.
    t.doubleClick(340, 150);
    try testing.expectEqual(@as(f32, 240), d.left);
}

test "collapsing hides the pane, eased" {
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 1000, .height = 300 });
    defer t.deinit();
    try testing.expect(t.hasText("Details"));
    d.collapsed = true;
    t.frame();
    t.advance(0.05);
    try testing.expect(t.hasText("Details"));
    t.settle(2);
    try testing.expect(!t.hasText("Details"));
    try testing.expectEqual(@as(f32, 260), d.right);
}
