//! Locale-aware logical name order (VeloFiles' sort.rs): CompareStringEx
//! with NORM_IGNORECASE | SORT_DIGITSASNUMBERS on Windows ("file2" before
//! "file10", as File Explorer), a natural-order fallback elsewhere; ties
//! by bytes.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../../platform/win32/shell_api.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

const NORM_IGNORECASE: u32 = 0x1;
const SORT_DIGITSASNUMBERS: u32 = 0x8;
const CSTR_LESS_THAN: i32 = 1;
const CSTR_GREATER_THAN: i32 = 3;

/// The 0-based rank of each name in sorted order, in `a`.
pub fn nameSortRanks(a: Allocator, names: []const []const u8) ![]u32 {
    const n = names.len;
    const ranks = try a.alloc(u32, n);
    if (n == 0) return ranks;
    const order = try a.alloc(usize, n);
    for (order, 0..) |*o, i| o.* = i;
    if (is_windows) {
        const wide = try a.alloc([]const u16, n);
        for (names, wide) |s, *w| w.* = try std.unicode.wtf8ToWtf16LeAlloc(a, s);
        const Ctx = struct { names: []const []const u8, wide: []const []const u16 };
        std.mem.sort(usize, order, Ctx{ .names = names, .wide = wide }, struct {
            fn less(c: Ctx, x: usize, y: usize) bool {
                return switch (compareWindows(c.wide[x], c.wide[y])) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.order(u8, c.names[x], c.names[y]) == .lt,
                };
            }
        }.less);
    } else {
        std.mem.sort(usize, order, names, struct {
            fn less(ns: []const []const u8, x: usize, y: usize) bool {
                return switch (compareNatural(ns[x], ns[y])) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.order(u8, ns[x], ns[y]) == .lt,
                };
            }
        }.less);
    }
    for (order, 0..) |orig, rank| ranks[orig] = @intCast(rank);
    return ranks;
}

fn compareWindows(x: []const u16, y: []const u16) std.math.Order {
    if (!is_windows) unreachable;
    const res = api.CompareStringEx(null, NORM_IGNORECASE | SORT_DIGITSASNUMBERS, x.ptr, @intCast(x.len), y.ptr, @intCast(y.len), null, null, 0);
    return switch (res) {
        CSTR_LESS_THAN => .lt,
        CSTR_GREATER_THAN => .gt,
        else => .eq,
    };
}

fn lowerCp(c: u21) u21 {
    return if (c < 128) std.ascii.toLower(@intCast(c)) else c;
}

/// Natural order: digit runs by value (then by length with leading
/// zeros), other characters case-insensitively (ASCII case folding).
pub fn compareNatural(x: []const u8, y: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        if (i >= x.len and j >= y.len) return .eq;
        if (i >= x.len) return .lt;
        if (j >= y.len) return .gt;
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            const xs = i;
            while (i < x.len and std.ascii.isDigit(x[i])) i += 1;
            const ys = j;
            while (j < y.len and std.ascii.isDigit(y[j])) j += 1;
            const xn = x[xs..i];
            const yn = y[ys..j];
            const xt = std.mem.trimStart(u8, xn, "0");
            const yt = std.mem.trimStart(u8, yn, "0");
            var o = std.math.order(xt.len, yt.len);
            if (o == .eq) o = std.mem.order(u8, xt, yt);
            if (o == .eq) o = std.math.order(xn.len, yn.len);
            if (o != .eq) return o;
            continue;
        }
        const xl = std.unicode.utf8ByteSequenceLength(x[i]) catch 1;
        const yl = std.unicode.utf8ByteSequenceLength(y[j]) catch 1;
        const xc: u21 = if (i + xl <= x.len) std.unicode.utf8Decode(x[i .. i + xl]) catch x[i] else x[i];
        const yc: u21 = if (j + yl <= y.len) std.unicode.utf8Decode(y[j .. j + yl]) catch y[j] else y[j];
        i += if (i + xl <= x.len) xl else 1;
        j += if (j + yl <= y.len) yl else 1;
        const o = std.math.order(lowerCp(xc), lowerCp(yc));
        if (o != .eq) return o;
    }
}

test "natural ranks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ranks = try nameSortRanks(a, &.{ "file10.txt", "file2.txt", "File1.txt", "file02.txt" });
    // CompareStringEx (SORT_DIGITSASNUMBERS) finds "02" and "2" equal, so
    // the byte tie-break puts file02 first; the fallback orders equal
    // values by length, so file2 comes first.
    const want: []const u32 = if (is_windows) &.{ 3, 2, 0, 1 } else &.{ 3, 1, 0, 2 };
    try std.testing.expectEqualSlices(u32, want, ranks);
    try std.testing.expectEqual(@as(usize, 0), (try nameSortRanks(a, &.{})).len);
    try std.testing.expectEqual(std.math.Order.lt, compareNatural("a", "B"));
    try std.testing.expectEqual(std.math.Order.lt, compareNatural("x9", "x10"));
    try std.testing.expectEqual(std.math.Order.lt, compareNatural("x", "x1"));
    try std.testing.expectEqual(std.math.Order.eq, compareNatural("ABC", "abc"));
    // Ties fall back to bytes: "ABC" before "abc".
    try std.testing.expectEqualSlices(u32, &.{ 1, 0 }, try nameSortRanks(a, &.{ "abc", "ABC" }));
}
