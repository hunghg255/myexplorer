//! Reading the head of a file as text (VeloFiles' `read_text`): one read
//! of `limit + 1` bytes, encoding detected and decoded to UTF-8, binary
//! when a NUL shows outside UTF-16.
const std = @import("std");
const encoding = @import("encoding.zig");
const Encoding = @import("types.zig").Encoding;

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const TextPreview = struct {
    content: []u8,
    truncated: bool,
    is_binary: bool,
    total_bytes: u64,
    line_count: u32,
    encoding: Encoding,
};

pub const Head = struct { bytes: []u8, total: u64, truncated: bool };

/// Up to `limit` bytes of the file at `path` (owned by `gpa`).
pub fn readHead(gpa: Allocator, io: Io, path: []const u8, limit: usize) !Head {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const st = try f.stat(io);
    if (st.kind == .directory) return error.IsDir;
    const want: usize = @intCast(@min(st.size, @as(u64, limit) + 1));
    const buf = try gpa.alloc(u8, want);
    errdefer gpa.free(buf);
    const n = try f.readPositionalAll(io, buf, 0);
    const keep = @min(n, limit);
    const out = try gpa.realloc(buf, keep);
    return .{ .bytes = out, .total = st.size, .truncated = n > limit or st.size > limit };
}

/// Whether bytes are binary: a NUL, unless the text is UTF-16.
pub fn looksBinary(raw: []const u8, e: Encoding) bool {
    if (e == .utf16le or e == .utf16be) return false;
    return std.mem.findScalar(u8, raw, 0) != null;
}

/// `raw` (a file's head) as text.
pub fn fromBytes(gpa: Allocator, raw: []const u8, total: u64, truncated: bool) !TextPreview {
    const e = encoding.detect(raw);
    if (looksBinary(raw, e)) return .{ .content = try gpa.dupe(u8, ""), .truncated = false, .is_binary = true, .total_bytes = total, .line_count = 0, .encoding = e };
    const d = try encoding.decode(gpa, raw);
    return .{ .content = d.text, .truncated = truncated, .is_binary = false, .total_bytes = total, .line_count = encoding.countLines(d.text), .encoding = d.encoding };
}

/// VeloFiles' `readText(path, maxBytes)`, `max_bytes` clamped to 256..512 KiB.
pub fn readText(gpa: Allocator, io: Io, path: []const u8, max_bytes: usize) !TextPreview {
    const limit = std.math.clamp(max_bytes, 256, 512 * 1024);
    const head = try readHead(gpa, io, path, limit);
    defer gpa.free(head.bytes);
    return fromBytes(gpa, head.bytes, head.total, head.truncated);
}

const t = std.testing;

test "reads text, truncates, detects binary" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.txt", .data = "one\ntwo\nthree\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.bin", .data = "MZ\x00\x01" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    const a = try std.fs.path.join(t.allocator, &.{ root, "a.txt" });
    defer t.allocator.free(a);
    const r = try readText(t.allocator, t.io, a, 1024);
    defer t.allocator.free(r.content);
    try t.expectEqual(@as(u32, 3), r.line_count);
    try t.expect(!r.truncated and !r.is_binary);
    const b = try std.fs.path.join(t.allocator, &.{ root, "b.bin" });
    defer t.allocator.free(b);
    const rb = try readText(t.allocator, t.io, b, 1024);
    defer t.allocator.free(rb.content);
    try t.expect(rb.is_binary);
    const head = try readHead(t.allocator, t.io, a, 5);
    defer t.allocator.free(head.bytes);
    try t.expectEqualStrings("one\nt", head.bytes);
    try t.expect(head.truncated);
    try t.expectError(error.IsDir, readHead(t.allocator, t.io, root, 5));
}

test "UTF-16 text is not binary" {
    const r = try fromBytes(t.allocator, "\xFF\xFEa\x00\n\x00b\x00", 8, false);
    defer t.allocator.free(r.content);
    try t.expect(!r.is_binary);
    try t.expectEqualStrings("a\nb", r.content);
    try t.expectEqual(@as(u32, 2), r.line_count);
}
