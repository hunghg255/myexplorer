//! The launcher calculator (VeloFiles quick-search `calc.rs`): `+ - * / % ^`,
//! unary signs, parentheses, decimals. Runs on queries starting with `=`, or
//! on pure math text with an operator (so `2026` or a file name never does).
const std = @import("std");

/// The formatted result of `raw`, or null when it is not a calculation.
pub fn evalQuery(buf: []u8, raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const explicit = trimmed[0] == '=';
    const expr = if (explicit) std.mem.trim(u8, trimmed[1..], " \t\r\n") else trimmed;
    if (expr.len == 0) return null;
    if (!explicit) {
        var has_op = false;
        var has_digit = false;
        for (expr) |c| switch (c) {
            '0'...'9' => has_digit = true,
            '+', '-', '*', '/', '%', '^' => has_op = true,
            '.', '(', ')', ' ' => {},
            else => return null,
        };
        if (!has_op or !has_digit) return null;
    }
    var p: Parser = .{ .s = expr };
    p.skip();
    if (p.i >= p.s.len) return null;
    const v = p.expr(0) orelse return null;
    p.skip();
    if (p.i != p.s.len or !std.math.isFinite(v)) return null;
    return format(buf, v);
}

/// Integers print without decimals; others with up to 8, trailing zeros cut.
pub fn format(buf: []u8, v: f64) []const u8 {
    if (@abs(v - @round(v)) < 1e-10 and @abs(v) < 1e15) {
        const i: i64 = @intFromFloat(@round(v));
        return std.fmt.bufPrint(buf, "{d}", .{i}) catch buf[0..0];
    }
    const s = std.fmt.bufPrint(buf, "{d:.8}", .{v}) catch return buf[0..0];
    var end = s.len;
    if (std.mem.findScalar(u8, s, '.') != null) {
        while (end > 0 and s[end - 1] == '0') end -= 1;
        if (end > 0 and s[end - 1] == '.') end -= 1;
    }
    return s[0..end];
}

const max_depth = 64;

const Parser = struct {
    s: []const u8,
    i: usize = 0,

    fn skip(p: *Parser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
    }

    fn peek(p: *Parser) ?u8 {
        p.skip();
        return if (p.i < p.s.len) p.s[p.i] else null;
    }

    fn expr(p: *Parser, depth: u8) ?f64 {
        if (depth > max_depth) return null;
        var lhs = p.term(depth) orelse return null;
        while (p.peek()) |c| switch (c) {
            '+' => {
                p.i += 1;
                lhs += p.term(depth) orelse return null;
            },
            '-' => {
                p.i += 1;
                lhs -= p.term(depth) orelse return null;
            },
            else => break,
        };
        return lhs;
    }

    fn term(p: *Parser, depth: u8) ?f64 {
        var lhs = p.power(depth) orelse return null;
        while (p.peek()) |c| switch (c) {
            '*' => {
                p.i += 1;
                lhs *= p.power(depth) orelse return null;
            },
            '/', '%' => {
                p.i += 1;
                const rhs = p.power(depth) orelse return null;
                if (rhs == 0) return null;
                lhs = if (c == '/') lhs / rhs else @rem(lhs, rhs);
            },
            else => break,
        };
        return lhs;
    }

    fn power(p: *Parser, depth: u8) ?f64 {
        const base = p.unary(depth) orelse return null;
        if (p.peek() == '^') {
            p.i += 1;
            const e = p.power(depth + 1) orelse return null;
            return std.math.pow(f64, base, e);
        }
        return base;
    }

    fn unary(p: *Parser, depth: u8) ?f64 {
        if (depth > max_depth) return null;
        const c = p.peek() orelse return null;
        if (c == '+') {
            p.i += 1;
            return p.unary(depth + 1);
        }
        if (c == '-') {
            p.i += 1;
            return -(p.unary(depth + 1) orelse return null);
        }
        return p.primary(depth);
    }

    fn primary(p: *Parser, depth: u8) ?f64 {
        const c = p.peek() orelse return null;
        if (c == '(') {
            p.i += 1;
            const inner = p.expr(depth + 1) orelse return null;
            if (p.peek() != ')') return null;
            p.i += 1;
            return inner;
        }
        if ((c >= '0' and c <= '9') or c == '.') {
            const start = p.i;
            var dot = false;
            while (p.i < p.s.len) : (p.i += 1) {
                const d = p.s[p.i];
                if (d >= '0' and d <= '9') continue;
                if (d == '.' and !dot) {
                    dot = true;
                    continue;
                }
                break;
            }
            return std.fmt.parseFloat(f64, p.s[start..p.i]) catch null;
        }
        return null;
    }
};

const t = std.testing;

fn expectCalc(want: ?[]const u8, raw: []const u8) !void {
    var buf: [64]u8 = undefined;
    const got = evalQuery(&buf, raw);
    if (want) |w| try t.expectEqualStrings(w, got orelse return error.TestUnexpectedNull) else try t.expect(got == null);
}

test "calculator" {
    try expectCalc("4", "=2+2");
    try expectCalc("14", "2 + 3 * 4");
    try expectCalc("20", "(2+3)*4");
    try expectCalc("512", "2^3^2");
    try expectCalc("-8", "= -2^3");
    try expectCalc("1", "7 % 3");
    try expectCalc("0.33333333", "=1/3");
    try expectCalc("2.5", "5/2");
    try expectCalc("0.5", "= .5");
    try expectCalc("42", "= 42");
    try expectCalc(null, "2026");
    try expectCalc(null, "report-2024.pdf");
    try expectCalc(null, "=1/0");
    try expectCalc(null, "=5%0");
    try expectCalc(null, "=(1+2");
    try expectCalc(null, "=1+");
    try expectCalc(null, "=");
    try expectCalc(null, "1.2.3+1");
    try expectCalc("1000000000000000000", "=10^18");
}
