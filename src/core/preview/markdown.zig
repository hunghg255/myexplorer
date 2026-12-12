//! Relative pictures of Markdown documents (VeloFiles' `markdown.rs`):
//! `![alt](rel)` and `<img src="rel">` whose file exists beside the
//! document become `file:///` URLs; web, data, mailto, anchor and rooted
//! destinations are left alone. The pictures found are listed so the
//! preview job can load them (views never read files).
const std = @import("std");
const kinds = @import("kinds.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Resolved = struct {
    text: []const u8,
    /// Local files the rewritten URLs point at, in order, without repeats.
    images: []const Local,
};

pub const Local = struct { url: []const u8, path: []const u8 };

pub fn isRelativeAsset(url: []const u8) bool {
    const s = std.mem.trim(u8, url, " \t");
    if (s.len == 0) return false;
    for ([_][]const u8{ "http://", "https://", "file://", "data:", "mailto:" }) |p| {
        if (std.ascii.startsWithIgnoreCase(s, p)) return false;
    }
    return s[0] != '#' and s[0] != '/' and s[0] != '\\' and !std.fs.path.isAbsolute(s);
}

const Ctx = struct {
    arena: Allocator,
    io: Io,
    base: []const u8,
    images: std.ArrayList(Local) = .empty,

    /// The `file:///` URL of `raw` when it names a file beside the document.
    fn resolve(x: *Ctx, raw: []const u8) !?[]const u8 {
        const trimmed = std.mem.trim(u8, std.mem.trim(u8, raw, " \t"), "<>");
        if (!isRelativeAsset(trimmed)) return null;
        const end = std.mem.findAny(u8, trimmed, "?#") orelse trimmed.len;
        const rel = try percentDecode(x.arena, trimmed[0..end]);
        const full = try std.fs.path.resolveAlloc(x.arena, &.{ x.base, rel });
        const st = Io.Dir.cwd().statFile(x.io, full, .{}) catch return null;
        if (st.kind == .directory) return null;
        const url = try kinds.fileUrl(x.arena, full);
        for (x.images.items) |l| if (std.mem.eql(u8, l.path, full)) return url;
        try x.images.append(x.arena, .{ .url = url, .path = full });
        return url;
    }
};

fn percentDecode(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                try out.append(a, v);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    return out.items;
}

/// `markdown` with its relative pictures resolved against the folder of `md_path`.
pub fn resolveImages(arena: Allocator, io: Io, markdown: []const u8, md_path: []const u8) !Resolved {
    const base = kinds.dirname(md_path);
    if (base.len == 0) return .{ .text = markdown, .images = &.{} };
    var x: Ctx = .{ .arena = arena, .io = io, .base = base };
    const step1 = try rewriteMdImages(&x, markdown);
    const step2 = try rewriteHtmlImgs(&x, step1);
    return .{ .text = step2, .images = x.images.items };
}

fn rewriteMdImages(x: *Ctx, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(x.arena, input.len);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '!' and i + 1 < input.len and input[i + 1] == '[') {
            if (std.mem.findScalarPos(u8, input, i + 2, ']')) |cb| {
                const after = cb + 1;
                if (after < input.len and input[after] == '(') {
                    if (std.mem.findScalarPos(u8, input, after + 1, ')')) |cp| {
                        const inner = input[after + 1 .. cp];
                        const lead = std.mem.trimStart(u8, inner, " \t");
                        const ws = std.mem.findAny(u8, lead, " \t");
                        const url_part = if (ws) |w| lead[0..w] else std.mem.trim(u8, inner, " \t");
                        const rest = if (ws) |w| lead[w..] else "";
                        if (try x.resolve(url_part)) |url| {
                            try out.appendSlice(x.arena, input[i .. after + 1]);
                            try out.appendSlice(x.arena, url);
                            try out.appendSlice(x.arena, rest);
                            try out.append(x.arena, ')');
                            i = cp + 1;
                            continue;
                        }
                    }
                }
            }
        }
        try out.append(x.arena, input[i]);
        i += 1;
    }
    return out.items;
}

fn rewriteHtmlImgs(x: *Ctx, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = input;
    while (std.mem.find(u8, rest, "<img")) |pos| {
        try out.appendSlice(x.arena, rest[0..pos]);
        const tag_start = rest[pos..];
        const tag_end = std.mem.findScalar(u8, tag_start, '>') orelse {
            try out.appendSlice(x.arena, tag_start);
            return out.items;
        };
        try out.appendSlice(x.arena, try rewriteSrc(x, tag_start[0 .. tag_end + 1]));
        rest = tag_start[tag_end + 1 ..];
    }
    try out.appendSlice(x.arena, rest);
    return out.items;
}

fn rewriteSrc(x: *Ctx, tag: []const u8) ![]const u8 {
    for ([_][]const u8{ "src=\"", "src='" }) |needle| {
        const idx = std.mem.find(u8, tag, needle) orelse continue;
        const vs = idx + needle.len;
        const ve = std.mem.findScalarPos(u8, tag, vs, needle[needle.len - 1]) orelse continue;
        if (try x.resolve(tag[vs..ve])) |url| return std.mem.concat(x.arena, u8, &.{ tag[0..vs], url, tag[ve..] });
    }
    return tag;
}

const t = std.testing;

test "relative pictures resolve, others stay" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "img");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "img/a b.png", .data = "x" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "logo.png", .data = "x" });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const md_path = try std.fs.path.join(a, &.{ root, "doc.md" });
    const src =
        \\# Doc
        \\![one](img/a%20b.png "Title") ![web](https://x/y.png) ![gone](missing.png)
        \\<img alt="l" src="./logo.png?raw=true"> ![anchor](#top) ![again](<logo.png>)
    ;
    const r = try resolveImages(a, t.io, src, md_path);
    try t.expectEqual(@as(usize, 2), r.images.len);
    try t.expect(std.mem.endsWith(u8, r.images[0].path, "a b.png"));
    try t.expect(std.mem.find(u8, r.text, "](file:///") != null);
    try t.expect(std.mem.find(u8, r.text, "a%20b.png \"Title\")") != null);
    try t.expect(std.mem.find(u8, r.text, "(https://x/y.png)") != null);
    try t.expect(std.mem.find(u8, r.text, "(missing.png)") != null);
    try t.expect(std.mem.find(u8, r.text, "src=\"file:///") != null);
    try t.expect(std.mem.find(u8, r.text, "(#top)") != null);
    try t.expect(!isRelativeAsset("data:image/png;base64,xx"));
    try t.expect(!isRelativeAsset("/abs.png"));
    try t.expect(isRelativeAsset("../up.png"));
}
