//! A squarified treemap (Bruls, Huizing, van Wijk): rectangles sized by
//! value, as near square as the room allows, nested 1 to 3 levels with a
//! labelled band atop each parent. Colours come from a palette by top
//! level item, lighter with depth. Hover lifts a tile and shows its
//! tooltip; a click or a right click reports the node.
//!
//!     const r = treemap.treemap(c, roots, .{ .depth = 2, .palette = &theme.tokens(c).disk.items });
//!     if (r.clicked) |n| s.drillInto(n);
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const common = @import("common.zig");

pub const Node = struct {
    label: []const u8,
    value: f64,
    /// Shown under the label and in the tooltip (a size).
    detail: []const u8 = "",
    children: []const Node = &.{},
    /// Drawn in the palette's "other" colour (the rest, lumped).
    other: bool = false,
    /// A colour of its own over the palette's (a category's).
    color: ?ui.Color = null,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Placed = struct {
    node: *const Node,
    rect: Rect,
    depth: u8,
    /// The top-level item it is under (its colour slot).
    slot: usize,
    /// Has children laid out inside it.
    parent: bool,
};

pub const Options = struct {
    /// Levels drawn, 1 to 3.
    depth: u8 = 2,
    palette: ?[]const ui.Color = null,
    other_color: ?ui.Color = null,
    width: ui.Length = .fill,
    height: ui.Length = .fill,
    /// A parent's label band.
    band: f32 = 18,
    /// Room between tiles.
    gap: f32 = 2,
    /// Tiles smaller than this (either side) are not drawn.
    min_side: f32 = 3,
    key: ?[]const u8 = null,
};

pub const Result = struct {
    clicked: ?*const Node = null,
    hovered: ?*const Node = null,
    menu: ?*const Node = null,
    menu_at: ui.Point = .{},
};

/// Lays `nodes` (any order) out in `r`, squarified, appending to `out`:
/// one rectangle per node of positive value, in the order given.
pub fn squarify(gpa: std.mem.Allocator, nodes: []const Node, r: Rect, out: *std.ArrayList(Rect)) !void {
    const base = out.items.len;
    try out.appendNTimes(gpa, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, nodes.len);
    var total: f64 = 0;
    for (nodes) |n| total += @max(0, n.value);
    if (total <= 0 or r.w <= 0 or r.h <= 0) return;
    // Biggest first; rectangles go back to the caller's order.
    const order = try gpa.alloc(usize, nodes.len);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, nodes, struct {
        fn lt(ns: []const Node, a: usize, b: usize) bool {
            return ns[a].value > ns[b].value;
        }
    }.lt);
    const scale: f64 = @as(f64, r.w) * @as(f64, r.h) / total;
    var rest = r;
    var i: usize = 0;
    while (i < order.len and nodes[order[i]].value > 0) {
        const side: f64 = @min(rest.w, rest.h);
        var j = i + 1;
        var sum: f64 = nodes[order[i]].value * scale;
        var worst_now = worst(sum, nodes[order[i]].value * scale, nodes[order[i]].value * scale, side);
        while (j < order.len and nodes[order[j]].value > 0) : (j += 1) {
            const a = nodes[order[j]].value * scale;
            const next_sum = sum + a;
            const w = worst(next_sum, nodes[order[i]].value * scale, a, side);
            if (w > worst_now) break;
            sum = next_sum;
            worst_now = w;
        }
        // Row [i, j) along the shorter side.
        const horizontal = rest.w >= rest.h; // a column at the left
        const thick: f32 = @floatCast(sum / side);
        var at: f32 = if (horizontal) rest.y else rest.x;
        for (order[i..j]) |k| {
            const len: f32 = @floatCast(nodes[k].value * scale / (sum / side));
            out.items[base + k] = if (horizontal)
                .{ .x = rest.x, .y = at, .w = thick, .h = len }
            else
                .{ .x = at, .y = rest.y, .w = len, .h = thick };
            at += len;
        }
        if (horizontal) {
            rest.x += thick;
            rest.w -= thick;
        } else {
            rest.y += thick;
            rest.h -= thick;
        }
        i = j;
    }
}

/// The worst aspect ratio of a row of total area `sum` along `side`, with
/// largest and smallest areas `big` and `small`.
fn worst(sum: f64, big: f64, small: f64, side: f64) f64 {
    const s2 = sum * sum;
    const w2 = side * side;
    return @max(w2 * big / s2, s2 / (w2 * small));
}

/// Every tile to draw, nested to `depth`.
pub fn place(gpa: std.mem.Allocator, roots: []const Node, r: Rect, opts: Options, out: *std.ArrayList(Placed)) !void {
    try placeLevel(gpa, roots, r, opts, 1, null, out);
}

fn placeLevel(gpa: std.mem.Allocator, nodes: []const Node, r: Rect, opts: Options, depth: u8, slot: ?usize, out: *std.ArrayList(Placed)) !void {
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(gpa);
    try squarify(gpa, nodes, r, &rects);
    for (nodes, rects.items, 0..) |*n, rect, i| {
        const g = opts.gap / 2;
        const inner: Rect = .{ .x = rect.x + g, .y = rect.y + g, .w = rect.w - opts.gap, .h = rect.h - opts.gap };
        if (inner.w < opts.min_side or inner.h < opts.min_side) continue;
        const nests = depth < opts.depth and n.children.len > 0 and inner.h > opts.band + 12 and inner.w > 24;
        try out.append(gpa, .{ .node = n, .rect = inner, .depth = depth, .slot = slot orelse i, .parent = nests });
        if (nests) {
            const body: Rect = .{ .x = inner.x + 2, .y = inner.y + opts.band, .w = inner.w - 4, .h = inner.h - opts.band - 2 };
            try placeLevel(gpa, n.children, body, opts, depth + 1, slot orelse i, out);
        }
    }
}

pub fn treemap(c: *ui.Context, roots: []const Node, opts_in: Options) Result {
    var opts = opts_in;
    opts.depth = std.math.clamp(opts.depth, 1, 3);
    const th = c.theme;
    const tk = theme.tokens(c);
    const palette = opts.palette orelse &tk.disk.items;
    const other = opts.other_color orelse tk.disk.other;
    var res: Result = .{};
    const id = c.peekId(opts.key);
    _ = c.open(.{ .width = opts.width, .height = opts.height, .clip = true }, opts.key);
    defer c.end();
    const area = c.rects.get(id) orelse {
        c.animationFrame();
        return res;
    };
    var tiles: std.ArrayList(Placed) = .empty;
    place(c.alloc(), roots, .{ .x = 0, .y = 0, .w = area.w, .h = area.h }, opts, &tiles) catch return res;
    const label_style: ui.TextStyle = .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = .white };
    for (tiles.items, 0..) |t, i| {
        const base = t.node.color orelse if (t.node.other) other else palette[t.slot % palette.len];
        const lift: f32 = 0.16 * @as(f32, @floatFromInt(t.depth - 1));
        const fill = base.mix(if (th.dark) ui.Color.black else ui.Color.white, lift);
        c.next_key_int = i;
        const box = c.open(.{
            .absolute = true,
            .offset = .{ .x = t.rect.x, .y = t.rect.y },
            .width = .{ .px = t.rect.w },
            .height = .{ .px = t.rect.h },
            .radius = if (t.depth == 1) 6 else 4,
            .background = if (t.parent) fill.mix(th.background, 0.55) else fill,
            .padding = .{ .left = 6, .top = 3, .right = 4 },
            .gap = 0,
            .clip = true,
        }, null);
        const it = c.interact(box, .{});
        const top = c.hot == it.id;
        const hover = c.animate(it.id, 0, if (top) 1 else 0, theme.Motion.speed(theme.Motion.instant));
        const n = c.node(box);
        if (hover > 0.01) {
            n.style.background = n.style.background.?.mix(ui.Color.white, 0.18 * hover);
            n.style.border = ui.Color.white.alpha(0.8 * hover);
            n.style.border_width = 1.5;
        }
        if (top) res.hovered = t.node;
        if (it.clicked) res.clicked = t.node;
        if (top and c.input.right_pressed) {
            res.menu = t.node;
            res.menu_at = c.input.mouse;
        }
        const show_label = t.rect.w > 40 and t.rect.h > 16;
        if (show_label) {
            var st = label_style;
            if (t.parent) st.color = th.text;
            common.fitText(c, t.node.label, st, t.rect.w - 10);
            if (!t.parent and t.node.detail.len > 0 and t.rect.h > 36)
                common.fitText(c, t.node.detail, .{ .size = theme.fontSize(c, 11), .color = ui.Color.white.alpha(0.85) }, t.rect.w - 10);
        }
        c.end();
        c.describe(it.id, .{ .role = .button, .label = t.node.label, .description = t.node.detail });
        if (top) common.tooltip(c, it, t.node.label, t.node.detail);
    }
    return res;
}

const testing = std.testing;

test "squarify covers the room in proportion" {
    const gpa = testing.allocator;
    const nodes = [_]Node{ .{ .label = "a", .value = 6 }, .{ .label = "b", .value = 6 }, .{ .label = "c", .value = 4 }, .{ .label = "d", .value = 3 }, .{ .label = "e", .value = 2 }, .{ .label = "f", .value = 2 }, .{ .label = "g", .value = 1 } };
    var out: std.ArrayList(Rect) = .empty;
    defer out.deinit(gpa);
    try squarify(gpa, &nodes, .{ .x = 0, .y = 0, .w = 600, .h = 400 }, &out);
    var area: f64 = 0;
    for (nodes, out.items) |n, r| {
        area += r.w * r.h;
        try testing.expectApproxEqRel(n.value / 24.0 * 240_000, r.w * r.h, 0.01);
        try testing.expect(r.x >= -0.01 and r.y >= -0.01 and r.x + r.w <= 600.01 and r.y + r.h <= 400.01);
        // Squarified: no sliver worse than 1:4 here.
        try testing.expect(@max(r.w / r.h, r.h / r.w) < 4);
    }
    try testing.expectApproxEqRel(@as(f64, 240_000), area, 0.001);
}

test "zero values and empty input place nothing" {
    const gpa = testing.allocator;
    var out: std.ArrayList(Rect) = .empty;
    defer out.deinit(gpa);
    const nodes = [_]Node{ .{ .label = "a", .value = 0 }, .{ .label = "b", .value = 5 } };
    try squarify(gpa, &nodes, .{ .x = 0, .y = 0, .w = 10, .h = 10 }, &out);
    try testing.expectEqual(@as(f32, 0), out.items[0].w);
    try testing.expectApproxEqAbs(@as(f32, 100), out.items[1].w * out.items[1].h, 0.01);
}

pub const demo_tree = [_]Node{
    .{ .label = "Videos", .value = 420, .detail = "42 GB", .children = &.{ .{ .label = "Trips", .value = 260, .detail = "26 GB" }, .{ .label = "Family", .value = 160, .detail = "16 GB" } } },
    .{ .label = "Games", .value = 300, .detail = "30 GB", .children = &.{ .{ .label = "Steam", .value = 220, .detail = "22 GB" }, .{ .label = "Saves", .value = 80, .detail = "8 GB" } } },
    .{ .label = "Projects", .value = 180, .detail = "18 GB", .children = &.{ .{ .label = "myexplorer", .value = 90, .detail = "9 GB" }, .{ .label = "zig", .value = 60, .detail = "6 GB" }, .{ .label = "notes", .value = 30, .detail = "3 GB" } } },
    .{ .label = "Music", .value = 120, .detail = "12 GB" },
    .{ .label = "Pictures", .value = 90, .detail = "9 GB" },
    .{ .label = "Documents", .value = 40, .detail = "4 GB" },
    .{ .label = "Other", .value = 30, .detail = "3 GB", .other = true },
};

const Demo = struct {
    depth: u8 = 2,
    clicked: ?*const Node = null,
    hovered: ?*const Node = null,
    fn view(d: *Demo, c: *ui.Context) void {
        const r = treemap(c, &demo_tree, .{ .depth = d.depth });
        if (r.clicked) |n| d.clicked = n;
        d.hovered = r.hovered;
    }
};

test "tiles label, hover and click" {
    var d: Demo = .{};
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 600, .height = 400 });
    defer t.deinit();
    t.frame();
    try testing.expect(t.hasText("Videos"));
    try testing.expect(t.hasText("Trips"));
    try t.clickText("Steam");
    try testing.expectEqualStrings("Steam", d.clicked.?.label);
    const m = t.findText("Music").?;
    t.moveTo(m.x + 2, m.y + 2);
    try testing.expectEqualStrings("Music", d.hovered.?.label);
    d.depth = 1;
    t.frame();
    t.frame();
    try testing.expect(!t.hasText("Trips"));
}
