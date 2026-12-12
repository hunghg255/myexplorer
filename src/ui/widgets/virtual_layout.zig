//! Where the items of a virtual list go, without building anything: rows
//! (details) or a grid (tiles), in groups with headers that collapse.
//! Everything is arithmetic over the groups, so 100k items cost what the
//! groups do: the lines in view, an item's rectangle, the item at a point,
//! the items a rectangle covers (the marquee).
const std = @import("std");

pub const Mode = enum { rows, grid };

pub const Group = struct {
    label: []const u8,
    /// The group's first item and how many: groups follow one another.
    start: usize,
    count: usize,
    collapsed: bool = false,
};

pub const Rect = struct { x: f32 = 0, y: f32 = 0, w: f32 = 0, h: f32 = 0 };

pub const Line = struct {
    y: f32,
    h: f32,
    kind: union(enum) {
        header: usize,
        /// Items `first` to `first + count`, one row of the grid (or one
        /// item in rows).
        items: struct { first: usize, count: usize },
    },
};

/// How many columns of `cell_w` fit `width` with `gap` between them.
pub fn columnsFor(width: f32, cell_w: f32, gap: f32, min: usize, max: usize) usize {
    if (cell_w <= 0) return min;
    const n: usize = @intFromFloat(@max(0, @floor((width + gap) / (cell_w + gap))));
    return std.math.clamp(n, min, max);
}

pub const Geometry = struct {
    mode: Mode = .rows,
    count: usize,
    /// None: the items in one group without a header.
    groups: []const Group = &.{},
    /// An item's height (a row's, or a cell's).
    item_h: f32 = 28,
    header_h: f32 = 32,
    cols: usize = 1,
    /// A grid cell's width (the content's width shared out in rows).
    cell_w: f32 = 0,
    /// Between grid cells, both ways.
    gap: f32 = 0,

    pub fn pitch(g: Geometry) f32 {
        return g.item_h + g.gap;
    }

    pub fn groupCount(g: Geometry) usize {
        return if (g.groups.len == 0) 1 else g.groups.len;
    }

    pub fn group(g: Geometry, gi: usize) Group {
        if (g.groups.len == 0) return .{ .label = "", .start = 0, .count = g.count };
        return g.groups[gi];
    }

    fn headerH(g: Geometry) f32 {
        return if (g.groups.len == 0) 0 else g.header_h;
    }

    pub fn rowsOf(g: Geometry, n: usize) usize {
        const cols = @max(g.cols, 1);
        return (n + cols - 1) / cols;
    }

    pub fn groupHeight(g: Geometry, gi: usize) f32 {
        const gr = g.group(gi);
        const body: f32 = if (gr.collapsed) 0 else @as(f32, @floatFromInt(g.rowsOf(gr.count))) * g.pitch();
        return g.headerH() + body;
    }

    pub fn total(g: Geometry) f32 {
        var h: f32 = 0;
        for (0..g.groupCount()) |gi| h += g.groupHeight(gi);
        return h;
    }

    /// The group holding item `i`.
    pub fn groupOf(g: Geometry, i: usize) usize {
        if (g.groups.len == 0) return 0;
        var lo: usize = 0;
        var hi: usize = g.groups.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (g.groups[mid].start <= i) lo = mid else hi = mid;
        }
        return lo;
    }

    pub fn groupTop(g: Geometry, gi: usize) f32 {
        var y: f32 = 0;
        for (0..gi) |k| y += g.groupHeight(k);
        return y;
    }

    /// Item `i`'s rectangle, x from the content's left; null while its
    /// group is collapsed.
    pub fn itemRect(g: Geometry, i: usize) ?Rect {
        if (i >= g.count) return null;
        const gi = g.groupOf(i);
        const gr = g.group(gi);
        if (gr.collapsed) return null;
        const k = i - gr.start;
        const cols = @max(g.cols, 1);
        const row: f32 = @floatFromInt(k / cols);
        const col: f32 = @floatFromInt(k % cols);
        const y = g.groupTop(gi) + g.headerH() + row * g.pitch();
        if (g.mode == .rows) return .{ .x = 0, .y = y, .w = g.cell_w, .h = g.item_h };
        return .{ .x = col * (g.cell_w + g.gap), .y = y, .w = g.cell_w, .h = g.item_h };
    }

    /// The item under content point (x, y), if any.
    pub fn itemAt(g: Geometry, x: f32, y: f32) ?usize {
        if (y < 0 or x < 0) return null;
        var top: f32 = 0;
        for (0..g.groupCount()) |gi| {
            const h = g.groupHeight(gi);
            if (y < top + h) {
                const gr = g.group(gi);
                const in_body = y - top - g.headerH();
                if (in_body < 0 or gr.collapsed) return null;
                const row: usize = @intFromFloat(@floor(in_body / g.pitch()));
                if (in_body - @as(f32, @floatFromInt(row)) * g.pitch() > g.item_h) return null;
                var col: usize = 0;
                if (g.mode == .rows and x > g.cell_w) return null;
                if (g.mode == .grid) {
                    col = @intFromFloat(@floor(x / (g.cell_w + g.gap)));
                    if (col >= g.cols or x - @as(f32, @floatFromInt(col)) * (g.cell_w + g.gap) > g.cell_w) return null;
                }
                const k = row * @max(g.cols, 1) + col;
                return if (k < gr.count) gr.start + k else null;
            }
            top += h;
        }
        return null;
    }

    /// Calls `f(ctx, i)` for every item rectangle `r` touches.
    pub fn itemsIn(g: Geometry, r: Rect, ctx: anytype, comptime f: fn (@TypeOf(ctx), usize) void) void {
        const pitch_ = g.pitch();
        var top: f32 = 0;
        for (0..g.groupCount()) |gi| {
            const h = g.groupHeight(gi);
            defer top += h;
            if (top + h <= r.y or top >= r.y + r.h) continue;
            const gr = g.group(gi);
            if (gr.collapsed or gr.count == 0) continue;
            const body = top + g.headerH();
            const rows = g.rowsOf(gr.count);
            const r0: usize = @intFromFloat(@max(0, @floor((r.y - body) / pitch_)));
            var row = r0;
            while (row < rows) : (row += 1) {
                const y = body + @as(f32, @floatFromInt(row)) * pitch_;
                if (y >= r.y + r.h) break;
                if (y + g.item_h <= r.y) continue;
                const cols = @max(g.cols, 1);
                for (0..cols) |col| {
                    const k = row * cols + col;
                    if (k >= gr.count) break;
                    const x = @as(f32, @floatFromInt(col)) * (g.cell_w + g.gap);
                    if (x >= r.x + r.w or x + g.cell_w <= r.x) continue;
                    f(ctx, gr.start + k);
                }
            }
        }
    }

    /// The lines that cross content y from `y0` to `y1`.
    pub fn lines(g: Geometry, y0: f32, y1: f32) Lines {
        return .{ .g = g, .y0 = y0, .y1 = y1 };
    }

    /// The item `rows` rows above (negative) or below `i` in the same
    /// column, kept within the items: Up and Down in a grid.
    pub fn stepRows(g: Geometry, i: usize, rows: isize) usize {
        const cols: isize = @intCast(@max(g.cols, 1));
        const n: isize = @intCast(g.count);
        if (n == 0) return 0;
        const at: isize = @intCast(i);
        return @intCast(std.math.clamp(at + rows * cols, 0, n - 1));
    }
};

pub const Lines = struct {
    g: Geometry,
    y0: f32,
    y1: f32,
    gi: usize = 0,
    /// The top of group `gi`.
    top: f32 = 0,
    /// Within the group: 0 is its header, then its rows from 1.
    part: usize = 0,
    started: bool = false,

    pub fn next(it: *Lines) ?Line {
        const g = it.g;
        while (it.gi < g.groupCount()) {
            const gr = g.group(it.gi);
            const h = g.groupHeight(it.gi);
            if (!it.started) {
                it.started = true;
                // Skip a group wholly above the view.
                if (it.top + h <= it.y0) {
                    it.advanceGroup(h);
                    continue;
                }
                if (it.top >= it.y1) return null;
                // Jump to the first row in view.
                const body = it.top + g.headerH();
                if (g.groups.len > 0 and body > it.y0) {
                    it.part = 0;
                } else {
                    const r0: usize = @intFromFloat(@max(0, @floor((it.y0 - body) / g.pitch())));
                    it.part = r0 + 1;
                }
            }
            if (it.part == 0) {
                it.part = 1;
                return .{ .y = it.top, .h = g.header_h, .kind = .{ .header = it.gi } };
            }
            const rows = if (gr.collapsed) 0 else g.rowsOf(gr.count);
            const row = it.part - 1;
            if (row < rows) {
                const y = it.top + g.headerH() + @as(f32, @floatFromInt(row)) * g.pitch();
                if (y >= it.y1) return null;
                it.part += 1;
                const cols = @max(g.cols, 1);
                const first = row * cols;
                return .{ .y = y, .h = g.pitch(), .kind = .{ .items = .{ .first = gr.start + first, .count = @min(cols, gr.count - first) } } };
            }
            it.advanceGroup(h);
        }
        return null;
    }

    fn advanceGroup(it: *Lines, h: f32) void {
        it.top += h;
        it.gi += 1;
        it.part = 0;
        it.started = false;
    }
};

const testing = std.testing;

test "rows of 100k items" {
    const g: Geometry = .{ .count = 100_000, .item_h = 28, .cell_w = 300 };
    try testing.expectEqual(@as(f32, 2_800_000), g.total());
    try testing.expectEqual(@as(?usize, 50_000), g.itemAt(10, 1_400_010));
    try testing.expectEqual(@as(f32, 28 * 99_999), g.itemRect(99_999).?.y);
    var it = g.lines(560, 700);
    const l = it.next().?;
    try testing.expectEqual(@as(usize, 20), l.kind.items.first);
    var n: usize = 1;
    while (it.next()) |_| n += 1;
    try testing.expectEqual(@as(usize, 5), n);
}

test "groups, headers and collapse" {
    const groups = [_]Group{
        .{ .label = "Folders", .start = 0, .count = 3 },
        .{ .label = "Files", .start = 3, .count = 5, .collapsed = true },
        .{ .label = "Other", .start = 8, .count = 2 },
    };
    const g: Geometry = .{ .count = 10, .groups = &groups, .item_h = 28, .header_h = 32, .cell_w = 300 };
    try testing.expectEqual(@as(f32, 32 + 84 + 32 + 32 + 56), g.total());
    try testing.expectEqual(@as(usize, 1), g.groupOf(4));
    try testing.expectEqual(@as(usize, 2), g.groupOf(9));
    try testing.expect(g.itemRect(4) == null);
    try testing.expectEqual(@as(f32, 32 + 84 + 32 + 32), g.itemRect(8).?.y);
    try testing.expectEqual(@as(?usize, null), g.itemAt(5, 10));
    try testing.expectEqual(@as(?usize, 1), g.itemAt(5, 32 + 30));
    var it = g.lines(0, 1000);
    var kinds: [8]u8 = undefined;
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) kinds[n] = if (l.kind == .header) 'h' else 'i';
    try testing.expectEqualStrings("hiiihhii", kinds[0..n]);
}

test "grid cells, hits and rectangles" {
    const g: Geometry = .{ .mode = .grid, .count = 23, .item_h = 100, .cols = columnsFor(500, 116, 8, 2, 14), .cell_w = 116, .gap = 8 };
    try testing.expectEqual(@as(usize, 4), g.cols);
    try testing.expectEqual(@as(usize, 6), g.rowsOf(23));
    try testing.expectEqual(@as(?usize, 5), g.itemAt(130, 110));
    try testing.expectEqual(@as(?usize, null), g.itemAt(120, 10));
    try testing.expectEqual(@as(usize, 1), g.stepRows(5, -1));
    try testing.expectEqual(@as(usize, 22), g.stepRows(20, 1));
    const Count = struct {
        fn add(n: *usize, _: usize) void {
            n.* += 1;
        }
    };
    var n: usize = 0;
    g.itemsIn(.{ .x = 100, .y = 50, .w = 150, .h = 100 }, &n, Count.add);
    try testing.expectEqual(@as(usize, 6), n);
    try testing.expectEqual(@as(usize, 14), columnsFor(9000, 92, 8, 2, 14));
    try testing.expectEqual(@as(usize, 2), columnsFor(50, 92, 8, 2, 14));
}
