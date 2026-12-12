//! A selection of item indices for lists of any size (a bit per item),
//! with VeloFiles' rules: a click chooses one item, Ctrl toggles, Shift
//! extends from the anchor (Ctrl+Shift adds the range); the keyboard moves
//! a cursor and replaces the selection unless Shift extends it. The
//! marquee selects against a snapshot.
const std = @import("std");

pub const Mods = struct {
    shift: bool = false,
    ctrl: bool = false,
};

pub const Selection = struct {
    bits: std.bit_set.Dynamic = .{},
    anchor: ?usize = null,
    cursor: ?usize = null,

    pub fn deinit(s: *Selection, gpa: std.mem.Allocator) void {
        s.bits.deinit(gpa);
        s.* = .{};
    }

    /// Sizes it for `n` items, keeping what is chosen below `n`.
    pub fn resize(s: *Selection, gpa: std.mem.Allocator, n: usize) !void {
        try s.bits.resize(gpa, n, false);
        if (s.anchor) |a| if (a >= n) {
            s.anchor = null;
        };
        if (s.cursor) |c| if (c >= n) {
            s.cursor = if (n > 0) n - 1 else null;
        };
    }

    pub fn len(s: *const Selection) usize {
        return s.bits.bit_length;
    }

    pub fn isSelected(s: *const Selection, i: usize) bool {
        return i < s.bits.bit_length and s.bits.isSet(i);
    }

    pub fn count(s: *const Selection) usize {
        return s.bits.count();
    }

    pub fn clear(s: *Selection) void {
        s.bits.unsetAll();
    }

    pub fn selectAll(s: *Selection) void {
        s.bits.setAll();
    }

    pub fn selectOnly(s: *Selection, i: usize) void {
        s.bits.unsetAll();
        if (i < s.bits.bit_length) s.bits.set(i);
        s.anchor = i;
        s.cursor = i;
    }

    /// Items `a` to `b`, both included, in either order.
    pub fn setRange(s: *Selection, a: usize, b: usize, value: bool) void {
        const lo = @min(a, b);
        const hi = @min(@max(a, b) + 1, s.bits.bit_length);
        if (lo >= hi) return;
        s.bits.setRangeValue(.{ .start = lo, .end = hi }, value);
    }

    /// A click on item `i`.
    pub fn click(s: *Selection, i: usize, m: Mods) void {
        if (i >= s.bits.bit_length) return;
        if (m.shift) {
            const a = s.anchor orelse i;
            if (!m.ctrl) s.bits.unsetAll();
            s.setRange(a, i, true);
            s.anchor = a;
        } else if (m.ctrl) {
            s.bits.toggle(i);
            s.anchor = i;
        } else {
            s.selectOnly(i);
            return;
        }
        s.cursor = i;
    }

    /// The keyboard moved the cursor to `i`.
    pub fn moveCursor(s: *Selection, i: usize, m: Mods) void {
        if (i >= s.bits.bit_length) return;
        if (m.shift) {
            const a = s.anchor orelse s.cursor orelse i;
            s.bits.unsetAll();
            s.setRange(a, i, true);
            s.anchor = a;
            s.cursor = i;
        } else s.selectOnly(i);
    }

    /// A copy of the bits, for a marquee to select against.
    pub fn snapshot(s: *const Selection, gpa: std.mem.Allocator) !std.bit_set.Dynamic {
        return s.bits.clone(gpa);
    }

    /// The first item chosen, if any.
    pub fn first(s: *const Selection) ?usize {
        return s.bits.findFirstSet();
    }

    pub fn iterator(s: *const Selection) std.bit_set.Dynamic.Iterator(.{}) {
        return s.bits.iterator(.{});
    }
};

const testing = std.testing;

test "click, ctrl and shift" {
    const gpa = testing.allocator;
    var s: Selection = .{};
    defer s.deinit(gpa);
    try s.resize(gpa, 100_000);
    s.click(10, .{});
    try testing.expectEqual(@as(usize, 1), s.count());
    s.click(20, .{ .shift = true });
    try testing.expectEqual(@as(usize, 11), s.count());
    s.click(15, .{ .ctrl = true });
    try testing.expect(!s.isSelected(15));
    try testing.expectEqual(@as(usize, 10), s.count());
    s.click(30, .{ .shift = true, .ctrl = true });
    try testing.expect(s.isSelected(30) and s.isSelected(20) and !s.isSelected(9));
    s.click(99_999, .{});
    try testing.expectEqual(@as(?usize, 99_999), s.first());
}

test "keyboard extends from the anchor" {
    const gpa = testing.allocator;
    var s: Selection = .{};
    defer s.deinit(gpa);
    try s.resize(gpa, 50);
    s.moveCursor(5, .{});
    s.moveCursor(8, .{ .shift = true });
    try testing.expectEqual(@as(usize, 4), s.count());
    s.moveCursor(3, .{ .shift = true });
    try testing.expectEqual(@as(usize, 3), s.count());
    try testing.expect(s.isSelected(3) and s.isSelected(5) and !s.isSelected(6));
    s.selectAll();
    try testing.expectEqual(@as(usize, 50), s.count());
    try s.resize(gpa, 10);
    try testing.expectEqual(@as(usize, 10), s.count());
    try testing.expectEqual(@as(?usize, 3), s.cursor);
}
