//! A small XML scanner for the documents previews read (XLSX sheets and
//! shared strings, 3MF models and metadata): tags with their attributes
//! and the text between them, no validation, no DTDs.
const std = @import("std");

pub const Token = union(enum) {
    /// `<name a="1">` (or `<name/>` with `self_closing`).
    open: Tag,
    close: []const u8,
    /// Raw text between tags (entities not decoded: `decode`).
    text: []const u8,
};

pub const Tag = struct {
    name: []const u8,
    /// The raw attributes, `attr` reads them.
    attrs: []const u8,
    self_closing: bool,

    /// The raw value of attribute `key` (namespace prefixes ignored).
    pub fn attr(tag: Tag, key: []const u8) ?[]const u8 {
        var i: usize = 0;
        const s = tag.attrs;
        while (i < s.len) {
            while (i < s.len and isSpace(s[i])) i += 1;
            const name_start = i;
            while (i < s.len and s[i] != '=' and !isSpace(s[i])) i += 1;
            const name = s[name_start..i];
            while (i < s.len and isSpace(s[i])) i += 1;
            if (i >= s.len or s[i] != '=') {
                i += 1;
                continue;
            }
            i += 1;
            while (i < s.len and isSpace(s[i])) i += 1;
            if (i >= s.len) return null;
            const q = s[i];
            if (q != '"' and q != '\'') return null;
            const v_start = i + 1;
            const v_end = std.mem.findScalarPos(u8, s, v_start, q) orelse return null;
            if (eqlLocal(name, key)) return s[v_start..v_end];
            i = v_end + 1;
        }
        return null;
    }

    /// `name` without its namespace prefix.
    pub fn local(tag: Tag) []const u8 {
        return localName(tag.name);
    }
};

pub fn localName(name: []const u8) []const u8 {
    const c = std.mem.findScalar(u8, name, ':') orelse return name;
    return name[c + 1 ..];
}

fn eqlLocal(name: []const u8, key: []const u8) bool {
    return std.mem.eql(u8, name, key) or std.mem.eql(u8, localName(name), key);
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

pub const Scanner = struct {
    src: []const u8,
    pos: usize = 0,

    pub fn init(src: []const u8) Scanner {
        return .{ .src = src };
    }

    pub fn next(s: *Scanner) ?Token {
        while (s.pos < s.src.len) {
            if (s.src[s.pos] != '<') {
                const end = std.mem.findScalarPos(u8, s.src, s.pos, '<') orelse s.src.len;
                const text = s.src[s.pos..end];
                s.pos = end;
                return .{ .text = text };
            }
            const rest = s.src[s.pos..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                s.pos = if (std.mem.find(u8, rest, "-->")) |e| s.pos + e + 3 else s.src.len;
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                const e = std.mem.find(u8, rest, "]]>") orelse rest.len;
                s.pos += @min(rest.len, e + 3);
                return .{ .text = rest[9..@max(9, e)] };
            }
            if (rest.len > 1 and (rest[1] == '?' or rest[1] == '!')) {
                s.pos = if (std.mem.findScalar(u8, rest, '>')) |e| s.pos + e + 1 else s.src.len;
                continue;
            }
            const gt = findTagEnd(rest) orelse {
                s.pos = s.src.len;
                return null;
            };
            s.pos += gt + 1;
            var inner = rest[1..gt];
            if (inner.len > 0 and inner[0] == '/') return .{ .close = std.mem.trim(u8, inner[1..], " \t\r\n") };
            var self_closing = false;
            if (inner.len > 0 and inner[inner.len - 1] == '/') {
                self_closing = true;
                inner = inner[0 .. inner.len - 1];
            }
            var n: usize = 0;
            while (n < inner.len and !isSpace(inner[n])) n += 1;
            return .{ .open = .{ .name = inner[0..n], .attrs = inner[n..], .self_closing = self_closing } };
        }
        return null;
    }

    /// Skips to just after the element opened last (`tag` not self-closing).
    pub fn skipElement(s: *Scanner, tag: Tag) void {
        if (tag.self_closing) return;
        var depth: usize = 1;
        while (s.next()) |tok| switch (tok) {
            .open => |o| if (!o.self_closing) {
                depth += 1;
            },
            .close => {
                depth -= 1;
                if (depth == 0) return;
            },
            .text => {},
        };
    }
};

/// The `>` that ends a tag, past quoted attribute values.
fn findTagEnd(s: []const u8) ?usize {
    var q: u8 = 0;
    for (s, 0..) |c, i| {
        if (q != 0) {
            if (c == q) q = 0;
        } else if (c == '"' or c == '\'') {
            q = c;
        } else if (c == '>') return i;
    }
    return null;
}

/// `raw` with the XML entities (`&amp;`, `&#x41;` ...) decoded, into `out`.
pub fn decodeInto(gpa: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.findScalarPos(u8, raw, i, ';')) |semi| if (semi - i <= 10) {
                const ent = raw[i + 1 .. semi];
                const cp: ?u21 = if (std.mem.eql(u8, ent, "amp")) '&' else if (std.mem.eql(u8, ent, "lt")) '<' else if (std.mem.eql(u8, ent, "gt")) '>' else if (std.mem.eql(u8, ent, "quot")) '"' else if (std.mem.eql(u8, ent, "apos")) '\'' else if (ent.len > 1 and ent[0] == '#')
                    (if (ent[1] == 'x' or ent[1] == 'X') std.fmt.parseInt(u21, ent[2..], 16) catch null else std.fmt.parseInt(u21, ent[1..], 10) catch null)
                else
                    null;
                if (cp) |c| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &buf) catch 0;
                    try out.appendSlice(gpa, buf[0..n]);
                    i = semi + 1;
                    continue;
                }
            };
        }
        try out.append(gpa, raw[i]);
        i += 1;
    }
}

pub fn decode(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (std.mem.findScalar(u8, raw, '&') == null) return gpa.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try decodeInto(gpa, &out, raw);
    return out.toOwnedSlice(gpa);
}

const t = std.testing;

test "tags, attributes, text, entities" {
    var s = Scanner.init("<?xml version=\"1.0\"?><!-- c --><a:root x='1' y = \"a>b\"><b/>t&amp;x<![CDATA[<raw>]]></a:root>");
    const root = s.next().?.open;
    try t.expectEqualStrings("root", root.local());
    try t.expectEqualStrings("1", root.attr("x").?);
    try t.expectEqualStrings("a>b", root.attr("y").?);
    try t.expect(root.attr("z") == null);
    try t.expect(s.next().?.open.self_closing);
    const txt = s.next().?.text;
    const d = try decode(t.allocator, txt);
    defer t.allocator.free(d);
    try t.expectEqualStrings("t&x", d);
    try t.expectEqualStrings("<raw>", s.next().?.text);
    try t.expectEqualStrings("a:root", s.next().?.close);
    try t.expect(s.next() == null);
    const n = try decode(t.allocator, "&#65;&#x4e2d;&bogus;");
    defer t.allocator.free(n);
    try t.expectEqualStrings("A中&bogus;", n);
}

test "skipping an element" {
    var s = Scanner.init("<a><b><c/><b>x</b></b><d/></a>");
    _ = s.next();
    const b = s.next().?.open;
    s.skipElement(b);
    try t.expectEqualStrings("d", s.next().?.open.name);
}
