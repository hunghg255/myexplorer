//! Decoded pictures: straight RGBA rows, turned by their EXIF orientation,
//! scaled down to fit, premultiplied to BGRA for the screen, and written
//! back as PNG (stored deflate) for widgets that take encoded bytes.
const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Bitmap = struct {
    width: u32,
    height: u32,
    /// Straight (not premultiplied) RGBA, rows top to bottom.
    rgba: []u8,

    pub fn init(gpa: Allocator, w: u32, h: u32) !Bitmap {
        if (w == 0 or h == 0) return error.InvalidImage;
        if (@as(u64, w) * h > max_pixels) return error.ImageTooLarge;
        const px = try gpa.alloc(u8, @as(usize, w) * h * 4);
        @memset(px, 0);
        return .{ .width = w, .height = h, .rgba = px };
    }

    pub fn deinit(b: Bitmap, gpa: Allocator) void {
        gpa.free(b.rgba);
    }

    pub fn set(b: *Bitmap, x: usize, y: usize, px: [4]u8) void {
        @memcpy(b.rgba[(y * b.width + x) * 4 ..][0..4], &px);
    }

    pub fn get(b: Bitmap, x: usize, y: usize) [4]u8 {
        return b.rgba[(y * b.width + x) * 4 ..][0..4].*;
    }
};

/// Decoding refuses pictures larger than this many pixels.
pub const max_pixels: u64 = 64 << 20;

/// `src` turned by EXIF orientation `o` (1..8); `src` is freed when a new one is made.
pub fn orient(gpa: Allocator, src: Bitmap, o: u16) !Bitmap {
    if (o <= 1 or o > 8) return src;
    const swap = o >= 5;
    const w = if (swap) src.height else src.width;
    const h = if (swap) src.width else src.height;
    var out = try Bitmap.init(gpa, w, h);
    const sw: usize = src.width;
    const sh: usize = src.height;
    for (0..sh) |y| for (0..sw) |x| {
        const d: [2]usize = switch (o) {
            2 => .{ sw - 1 - x, y },
            3 => .{ sw - 1 - x, sh - 1 - y },
            4 => .{ x, sh - 1 - y },
            5 => .{ y, x },
            6 => .{ sh - 1 - y, x },
            7 => .{ sh - 1 - y, sw - 1 - x },
            else => .{ y, sw - 1 - x }, // 8
        };
        out.set(d[0], d[1], src.get(x, y));
    };
    src.deinit(gpa);
    return out;
}

/// `src` averaged down so its longest side is at most `side` (else returned as is).
pub fn fit(gpa: Allocator, src: Bitmap, side: u32) !Bitmap {
    const longest = @max(src.width, src.height);
    if (longest <= side) return src;
    const nw: u32 = @max(1, @as(u32, @intCast(@as(u64, src.width) * side / longest)));
    const nh: u32 = @max(1, @as(u32, @intCast(@as(u64, src.height) * side / longest)));
    var out = try Bitmap.init(gpa, nw, nh);
    for (0..nh) |y| {
        const y0 = y * src.height / nh;
        const y1 = @max(y0 + 1, (y + 1) * src.height / nh);
        for (0..nw) |x| {
            const x0 = x * src.width / nw;
            const x1 = @max(x0 + 1, (x + 1) * src.width / nw);
            // Alpha-weighted, so transparent pixels' colours don't bleed.
            var acc: [4]u64 = .{ 0, 0, 0, 0 };
            for (y0..y1) |sy| for (x0..x1) |sx| {
                const p = src.get(sx, sy);
                const a: u64 = p[3];
                acc[0] += p[0] * a;
                acc[1] += p[1] * a;
                acc[2] += p[2] * a;
                acc[3] += a;
            };
            const n: u64 = (y1 - y0) * (x1 - x0);
            const a = acc[3];
            out.set(x, y, if (a == 0) .{ 0, 0, 0, 0 } else .{
                @intCast(acc[0] / a),
                @intCast(acc[1] / a),
                @intCast(acc[2] / a),
                @intCast(a / n),
            });
        }
    }
    src.deinit(gpa);
    return out;
}

/// Premultiplied BGRA of `b` (myzig's pixel format), owned by `gpa`.
pub fn toPremulBgra(gpa: Allocator, b: Bitmap) ![]u8 {
    const out = try gpa.alloc(u8, b.rgba.len);
    var i: usize = 0;
    while (i < b.rgba.len) : (i += 4) {
        const a: u32 = b.rgba[i + 3];
        out[i + 0] = @intCast((@as(u32, b.rgba[i + 2]) * a + 127) / 255);
        out[i + 1] = @intCast((@as(u32, b.rgba[i + 1]) * a + 127) / 255);
        out[i + 2] = @intCast((@as(u32, b.rgba[i + 0]) * a + 127) / 255);
        out[i + 3] = @intCast(a);
    }
    return out;
}

/// Straight RGBA from premultiplied BGRA (what Windows decoders give).
pub fn fromPremulBgra(gpa: Allocator, w: u32, h: u32, bgra: []const u8) !Bitmap {
    var b = try Bitmap.init(gpa, w, h);
    var i: usize = 0;
    while (i < b.rgba.len) : (i += 4) {
        const a: u32 = bgra[i + 3];
        const un = struct {
            fn f(v: u8, al: u32) u8 {
                if (al == 0) return 0;
                return @intCast(@min(255, (@as(u32, v) * 255 + al / 2) / al));
            }
        }.f;
        b.rgba[i + 0] = un(bgra[i + 2], a);
        b.rgba[i + 1] = un(bgra[i + 1], a);
        b.rgba[i + 2] = un(bgra[i + 0], a);
        b.rgba[i + 3] = @intCast(a);
    }
    return b;
}

/// A PNG of `b` (RGBA 8-bit, filter 0, stored deflate blocks), owned by `gpa`.
pub fn encodePng(gpa: Allocator, b: Bitmap) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], b.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], b.height, .big);
    ihdr[8] = 8;
    ihdr[9] = 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(gpa, &out, "IHDR", &ihdr);
    const row = @as(usize, b.width) * 4 + 1;
    const raw_len = row * b.height;
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 });
    var adler = std.hash.Adler32{};
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    try block.ensureTotalCapacity(gpa, raw_len);
    for (0..b.height) |y| {
        block.appendAssumeCapacity(0);
        block.appendSliceAssumeCapacity(b.rgba[y * (row - 1) ..][0 .. row - 1]);
    }
    adler.update(block.items);
    var pos: usize = 0;
    while (true) {
        const n = @min(block.items.len - pos, 65535);
        const last = pos + n == block.items.len;
        try z.append(gpa, if (last) 1 else 0);
        var len: [4]u8 = undefined;
        std.mem.writeInt(u16, len[0..2], @intCast(n), .little);
        std.mem.writeInt(u16, len[2..4], ~@as(u16, @intCast(n)), .little);
        try z.appendSlice(gpa, &len);
        try z.appendSlice(gpa, block.items[pos..][0..n]);
        pos += n;
        if (last) break;
    }
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, adler.adler, .big);
    try z.appendSlice(gpa, &sum);
    try chunk(gpa, &out, "IDAT", z.items);
    try chunk(gpa, &out, "IEND", "");
    return out.toOwnedSlice(gpa);
}

fn chunk(gpa: Allocator, out: *std.ArrayList(u8), kind: *const [4]u8, data: []const u8) !void {
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len);
    try out.appendSlice(gpa, kind);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    var sum: [4]u8 = undefined;
    std.mem.writeInt(u32, &sum, crc.final(), .big);
    try out.appendSlice(gpa, &sum);
}

const t = std.testing;

test "orientations turn and mirror" {
    var b = try Bitmap.init(t.allocator, 2, 1);
    b.set(0, 0, .{ 1, 0, 0, 255 });
    b.set(1, 0, .{ 2, 0, 0, 255 });
    const r = try orient(t.allocator, b, 6); // 90° clockwise
    defer r.deinit(t.allocator);
    try t.expectEqual(@as(u32, 1), r.width);
    try t.expectEqual(@as(u32, 2), r.height);
    try t.expectEqual(@as(u8, 1), r.get(0, 0)[0]);
    try t.expectEqual(@as(u8, 2), r.get(0, 1)[0]);
}

test "fit averages down, premultiply" {
    const b = try Bitmap.init(t.allocator, 4, 2);
    @memset(b.rgba, 200);
    const f = try fit(t.allocator, b, 2);
    defer f.deinit(t.allocator);
    try t.expectEqual(@as(u32, 2), f.width);
    try t.expectEqual(@as(u32, 1), f.height);
    try t.expectEqual(@as(u8, 200), f.get(1, 0)[0]);
    const bgra = try toPremulBgra(t.allocator, f);
    defer t.allocator.free(bgra);
    try t.expectEqual(@as(u8, 157), bgra[0]);
    const back = try fromPremulBgra(t.allocator, 2, 1, bgra);
    defer back.deinit(t.allocator);
    try t.expect(@abs(@as(i32, back.rgba[0]) - 200) <= 1);
}
