//! A ZIP read from memory (stored and deflate entries, no encryption, no
//! ZIP64): the parts of an XLSX workbook, which core/archive does not
//! open by its extension.
const std = @import("std");
const Parts = @import("xlsx.zig").Parts;

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const Zip = struct {
    bytes: []const u8,
    cd: []const u8,
    count: u16,

    pub fn init(bytes: []const u8) !Zip {
        if (bytes.len < 22) return error.CorruptArchive;
        var i: usize = bytes.len - 22;
        const lowest = bytes.len -| (22 + 65535);
        while (true) : (i -= 1) {
            if (std.mem.readInt(u32, bytes[i..][0..4], .little) == 0x06054b50) break;
            if (i == lowest) return error.CorruptArchive;
        }
        const count = std.mem.readInt(u16, bytes[i + 10 ..][0..2], .little);
        const size = std.mem.readInt(u32, bytes[i + 12 ..][0..4], .little);
        const at = std.mem.readInt(u32, bytes[i + 16 ..][0..4], .little);
        if (@as(u64, at) + size > bytes.len) return error.CorruptArchive;
        return .{ .bytes = bytes, .cd = bytes[at..][0..size], .count = count };
    }

    /// Entry `name`'s data (at most `limit` bytes) in `arena`, null when missing.
    pub fn read(z: *const Zip, arena: Allocator, name: []const u8, limit: usize) !?[]u8 {
        var p: usize = 0;
        for (0..z.count) |_| {
            if (p + 46 > z.cd.len or std.mem.readInt(u32, z.cd[p..][0..4], .little) != 0x02014b50) return error.CorruptArchive;
            const method = std.mem.readInt(u16, z.cd[p + 10 ..][0..2], .little);
            const csize = std.mem.readInt(u32, z.cd[p + 20 ..][0..4], .little);
            const usize_ = std.mem.readInt(u32, z.cd[p + 24 ..][0..4], .little);
            const nlen = std.mem.readInt(u16, z.cd[p + 28 ..][0..2], .little);
            const xlen = std.mem.readInt(u16, z.cd[p + 30 ..][0..2], .little);
            const clen = std.mem.readInt(u16, z.cd[p + 32 ..][0..2], .little);
            const local = std.mem.readInt(u32, z.cd[p + 42 ..][0..4], .little);
            if (p + 46 + nlen > z.cd.len) return error.CorruptArchive;
            const entry_name = z.cd[p + 46 ..][0..nlen];
            p += 46 + nlen + xlen + clen;
            if (!eqlName(entry_name, name)) continue;
            if (@as(u64, local) + 30 > z.bytes.len) return error.CorruptArchive;
            const lh = z.bytes[local..];
            const data_at = 30 + @as(usize, std.mem.readInt(u16, lh[26..28], .little)) + std.mem.readInt(u16, lh[28..30], .little);
            if (data_at + csize > lh.len) return error.CorruptArchive;
            const raw = lh[data_at..][0..csize];
            const want = @min(usize_, limit);
            switch (method) {
                0 => return try arena.dupe(u8, raw[0..@min(raw.len, want)]),
                8 => {
                    const out = try arena.alloc(u8, want);
                    var in: std.Io.Reader = .fixed(raw);
                    const window = try arena.alloc(u8, flate.max_window_len);
                    var d: flate.Decompress = .init(&in, .raw, window);
                    d.reader.readSliceAll(out) catch return error.CorruptArchive;
                    return out;
                },
                else => return error.UnsupportedMethod,
            }
        }
        return null;
    }

    pub fn parts(z: *Zip) Parts {
        return .{ .ctx = z, .read = readPart };
    }

    fn readPart(ctx: *anyopaque, arena: Allocator, name: []const u8, limit: usize) anyerror!?[]const u8 {
        const z: *Zip = @ptrCast(@alignCast(ctx));
        return z.read(arena, name, limit);
    }
};

fn eqlName(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        const nx: u8 = if (x == '\\') '/' else x;
        const ny: u8 = if (y == '\\') '/' else y;
        if (nx != ny) return false;
    }
    return true;
}

test "stored entries by name" {
    const t = std.testing;
    const zip = try @import("testzip.zig").build(t.allocator, &.{ .{ .name = "a.txt", .data = "hello" }, .{ .name = "d/b.txt", .data = "world" } });
    defer t.allocator.free(zip);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const z = try Zip.init(zip);
    try t.expectEqualStrings("world", (try z.read(arena.allocator(), "d/b.txt", 100)).?);
    try t.expectEqualStrings("hel", (try z.read(arena.allocator(), "a.txt", 3)).?);
    try t.expect((try z.read(arena.allocator(), "c", 3)) == null);
    try t.expectError(error.CorruptArchive, Zip.init("PK nope, not a zip at all"));
}

test "deflated entries" {
    const t = std.testing;
    const gpa = t.allocator;
    const text = "<sheetData>" ++ "</sheetData>";
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(gpa);
    for (0..50) |_| try plain.appendSlice(gpa, text);
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var comp = try flate.Compress.init(&out.writer, window, .raw, .default);
    try comp.writer.writeAll(plain.items);
    try comp.finish();
    const data = out.written();
    const name = "xl/worksheets/sheet1.xml";
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    const le = struct {
        fn put(l: *std.ArrayList(u8), a: Allocator, comptime T: type, v: T) !void {
            var b: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &b, v, .little);
            try l.appendSlice(a, &b);
        }
    }.put;
    // Local header, data, central directory, end record.
    try le(&z, gpa, u32, 0x04034b50);
    for ([_]u16{ 20, 0, 8, 0, 0 }) |v| try le(&z, gpa, u16, v);
    for ([_]u32{ 0, @intCast(data.len), @intCast(plain.items.len) }) |v| try le(&z, gpa, u32, v);
    try le(&z, gpa, u16, name.len);
    try le(&z, gpa, u16, 0);
    try z.appendSlice(gpa, name);
    try z.appendSlice(gpa, data);
    const cd_at: u32 = @intCast(z.items.len);
    try le(&z, gpa, u32, 0x02014b50);
    for ([_]u16{ 20, 20, 0, 8, 0, 0 }) |v| try le(&z, gpa, u16, v);
    for ([_]u32{ 0, @intCast(data.len), @intCast(plain.items.len) }) |v| try le(&z, gpa, u32, v);
    for ([_]u16{ name.len, 0, 0, 0, 0 }) |v| try le(&z, gpa, u16, v);
    try le(&z, gpa, u32, 0);
    try le(&z, gpa, u32, 0);
    try z.appendSlice(gpa, name);
    const cd_size: u32 = @intCast(z.items.len - cd_at);
    try le(&z, gpa, u32, 0x06054b50);
    for ([_]u16{ 0, 0, 1, 1 }) |v| try le(&z, gpa, u16, v);
    try le(&z, gpa, u32, cd_size);
    try le(&z, gpa, u32, cd_at);
    try le(&z, gpa, u16, 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const zip = try Zip.init(z.items);
    try t.expectEqualStrings(plain.items, (try zip.read(arena.allocator(), name, 1 << 20)).?);
    try t.expect(data.len < plain.items.len);
}
