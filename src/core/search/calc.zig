//! Inline calculator of the launcher (Rust `calc.rs`): `+ - * / % ^`, unary
//! signs, parentheses and decimals. A query is evaluated when it starts with
//! `=`, or when it holds only math characters with a digit and an operator.
const std = @import("std");

const Tok = union(enum) { num: f64, plus, minus, star, slash, percent, caret, lparen, rparen };
const max_tokens = 256;

/// The formatted result of `raw` ("320", "2.5"), written into `buf`, or null.
pub fn evalQuery(raw: []const u8, buf: []u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    const explicit = trimmed[0] == '=';
    const expr = if (explicit) std.mem.trim(u8, trimmed[1..], &std.ascii.whitespace) else trimmed;
    if (expr.len == 0) return null;
    if (!explicit) {
        var has_op = false;
        var has_digit = false;
        for (expr) |b| switch (b) {
            '0'...'9' => has_digit = true,
            '+', '-', '*', '/', '%', '^' => has_op = true,
            '.', '(', ')', ' ' => {},
            else => return null,
        };
        if (!has_op or !has_digit) return null;
    }
    var toks: [max_tokens]Tok = undefined;
    const n = tokenize(expr, &toks) orelse return null;
    var p: Parser = .{ .toks = toks[0..n] };
    const val = p.expr(0) orelse return null;
    if (p.pos != n or !std.math.isFinite(val)) return null;
    return format(val, buf);
}

fn tokenize(s: []const u8, out: []Tok) ?usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) {
        if (n == out.len) return null;
        const t: Tok = switch (s[i]) {
            ' ', '\t' => {
                i += 1;
                continue;
            },
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            '^' => .caret,
            '(' => .lparen,
            ')' => .rparen,
            '0'...'9', '.' => {
                const start = i;
                var dot = false;
                while (i < s.len) : (i += 1) {
                    if (std.ascii.isDigit(s[i])) continue;
                    if (s[i] == '.' and !dot) {
                        dot = true;
                        continue;
                    }
                    break;
                }
                out[n] = .{ .num = parseNum(s[start..i]) orelse return null };
                n += 1;
                continue;
            },
            else => return null,
        };
        out[n] = t;
        n += 1;
        i += 1;
    }
    return if (n == 0) null else n;
}

/// Rust's `f64::from_str` for `digits[.digits]`: "5." and ".5" parse, "." does not.
fn parseNum(s: []const u8) ?f64 {
    if (std.mem.eql(u8, s, ".")) return null;
    return std.fmt.parseFloat(f64, s) catch null;
}

const Parser = struct {
    toks: []const Tok,
    pos: usize = 0,

    fn peek(p: *const Parser) ?Tok {
        return if (p.pos < p.toks.len) p.toks[p.pos] else null;
    }

    fn is(p: *const Parser, tag: std.meta.Tag(Tok)) bool {
        const t = p.peek() orelse return false;
        return t == tag;
    }

    /// Recursion depth guards against "((((((..." stack growth.
    fn expr(p: *Parser, depth: u32) ?f64 {
        if (depth > 64) return null;
        var lhs = p.term(depth) orelse return null;
        while (true) {
            if (p.is(.plus)) {
                p.pos += 1;
                lhs += p.term(depth) orelse return null;
            } else if (p.is(.minus)) {
                p.pos += 1;
                lhs -= p.term(depth) orelse return null;
            } else break;
        }
        return lhs;
    }

    fn term(p: *Parser, depth: u32) ?f64 {
        var lhs = p.power(depth) orelse return null;
        while (true) {
            if (p.is(.star)) {
                p.pos += 1;
                lhs *= p.power(depth) orelse return null;
            } else if (p.is(.slash)) {
                p.pos += 1;
                const rhs = p.power(depth) orelse return null;
                if (rhs == 0) return null;
                lhs /= rhs;
            } else if (p.is(.percent)) {
                p.pos += 1;
                const rhs = p.power(depth) orelse return null;
                if (rhs == 0) return null;
                lhs = @rem(lhs, rhs);
            } else break;
        }
        return lhs;
    }

    fn power(p: *Parser, depth: u32) ?f64 {
        const base = p.unary(depth) orelse return null;
        if (!p.is(.caret)) return base;
        p.pos += 1;
        const exp = p.power(depth + 1) orelse return null;
        return std.math.pow(f64, base, exp);
    }

    fn unary(p: *Parser, depth: u32) ?f64 {
        if (depth > 64) return null;
        if (p.is(.plus)) {
            p.pos += 1;
            return p.unary(depth + 1);
        }
        if (p.is(.minus)) {
            p.pos += 1;
            return -(p.unary(depth + 1) orelse return null);
        }
        return p.primary(depth);
    }

    fn primary(p: *Parser, depth: u32) ?f64 {
        const t = p.peek() orelse return null;
        switch (t) {
            .num => |v| {
                p.pos += 1;
                return v;
            },
            .lparen => {
                p.pos += 1;
                const inner = p.expr(depth + 1) orelse return null;
                if (!p.is(.rparen)) return null;
                p.pos += 1;
                return inner;
            },
            else => return null,
        }
    }
};

/// Integers print plainly; others with up to 8 decimals, trailing zeros trimmed.
fn format(val: f64, buf: []u8) ?[]const u8 {
    if (@abs(val - @round(val)) < 1e-10 and @abs(val) < 1e15) {
        const i: i64 = @intFromFloat(@round(val));
        return std.fmt.bufPrint(buf, "{d}", .{i}) catch null;
    }
    const s = std.fmt.bufPrint(buf, "{d:.8}", .{val}) catch return null;
    var end = s.len;
    while (end > 0 and s[end - 1] == '0') end -= 1;
    if (end > 0 and s[end - 1] == '.') end -= 1;
    return s[0..end];
}

const testing = std.testing;

fn expectCalc(expected: ?[]const u8, raw: []const u8) !void {
    var buf: [64]u8 = undefined;
    const got = evalQuery(raw, &buf);
    if (expected) |e| try testing.expectEqualStrings(e, got orelse return error.TestExpectedValue) else try testing.expect(got == null);
}

test "calc evaluates inline math like the Rust launcher" {
    try expectCalc("320", "= (128 + 32) * 2");
    try expectCalc("1024", "2^10");
    try expectCalc("2.5", "10 / 4");
    try expectCalc(null, "2026");
    try expectCalc(null, "App.tsx");
    try expectCalc("-6", "=-(2*3)");
    try expectCalc("1", "7 % 3");
    try expectCalc("512", "2^3^2");
    try expectCalc("0.33333333", "1/3");
    try expectCalc(null, "1/0");
    try expectCalc(null, "= (1 + 2");
    try expectCalc(null, "=");
    try expectCalc("5", "= 5");
}
