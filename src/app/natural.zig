//! Logical ("natural") file name order, as Windows Explorer's StrCmpLogicalW:
//! digit runs compare by value, letters ignore case, symbols sort before
//! digits, digits before letters. Non-ASCII text compares by code point
//! (Windows uses the locale collation, e.g. Pinyin; a backend may supply
//! that order through `ordering.NameOrder`).
const std = @import("std");

fn class(c: u8) u2 {
    if (std.ascii.isDigit(c)) return 1;
    if (std.ascii.isAlphabetic(c)) return 2;
    if (c >= 0x80) return 3;
    return 0;
}

fn digitRun(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    return i;
}

/// Compares two digit runs by numeric value (any length), then by leading zeros.
fn compareNumbers(a: []const u8, b: []const u8) std.math.Order {
    const ta = std.mem.trimStart(u8, a, "0");
    const tb = std.mem.trimStart(u8, b, "0");
    if (ta.len != tb.len) return std.math.order(ta.len, tb.len);
    const o = std.mem.order(u8, ta, tb);
    if (o != .eq) return o;
    return std.math.order(a.len, b.len);
}

/// Logical order of two names.
pub fn order(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const ca = a[i];
        const cb = b[j];
        if (std.ascii.isDigit(ca) and std.ascii.isDigit(cb)) {
            const ea = digitRun(a, i);
            const eb = digitRun(b, j);
            const o = compareNumbers(a[i..ea], b[j..eb]);
            if (o != .eq) return o;
            i = ea;
            j = eb;
            continue;
        }
        const ka = class(ca);
        const kb = class(cb);
        if (ka != kb) return std.math.order(ka, kb);
        const la = std.ascii.toLower(ca);
        const lb = std.ascii.toLower(cb);
        if (la != lb) return std.math.order(la, lb);
        i += 1;
        j += 1;
    }
    const rest = std.math.order(a.len - i, b.len - j);
    if (rest != .eq) return rest;
    return std.mem.order(u8, a, b);
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return order(a, b) == .lt;
}

test "logical order" {
    const t = std.testing;
    try t.expect(order("file2.txt", "file10.txt") == .lt);
    try t.expect(order("Visual Studio 2022.lnk", "Visual Studio Code.lnk") == .lt);
    try t.expect(order("alpha", "Beta") == .lt);
    try t.expect(order("a_b", "a1") == .lt);
    try t.expect(order("x9", "x00010") == .lt);
    try t.expect(order("1", "01") == .lt);
    try t.expect(order("abc", "abcd") == .lt);
    try t.expect(order("ABC", "abc") == .lt);
    try t.expect(order("abc", "abc") == .eq);
    try t.expect(order("z", "百度") == .lt);
    try t.expect(order("99999999999999999999999", "100000000000000000000000") == .lt);
}
