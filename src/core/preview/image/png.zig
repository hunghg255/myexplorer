//! A PNG decoder in Zig alone: every colour type and bit depth, palettes
//! and tRNS transparency, Adam7 interlacing; 16-bit samples keep their
//! high byte. Out: a straight RGBA `Bitmap`.
const std = @import("std");
const Bitmap = @import("bitmap.zig").Bitmap;

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const signature = "\x89PNG\r\n\x1a\n";

pub fn isPng(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, signature);
}

const Header = struct { w: u32, h: u32, depth: u8, color: u8, interlace: u8 };

/// The picture's size from its header.
pub fn dims(bytes: []const u8) ?[2]u32 {
    if (!isPng(bytes) or bytes.len < 24) return null;
    return .{ std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big) };
}

pub fn decode(gpa: Allocator, bytes: []const u8) !Bitmap {
    if (!isPng(bytes)) return error.InvalidImage;
    var hdr: ?Header = null;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var trns_key: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    var pos: usize = 8;
    while (pos + 8 <= bytes.len) {
        const len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const kind = bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        if (data_start + len + 4 > bytes.len) break;
        const data = bytes[data_start..][0..len];
        pos = data_start + len + 4;
        if (std.mem.eql(u8, kind, "IHDR")) {
            if (len < 13) return error.InvalidImage;
            hdr = .{ .w = std.mem.readInt(u32, data[0..4], .big), .h = std.mem.readInt(u32, data[4..8], .big), .depth = data[8], .color = data[9], .interlace = data[12] };
        } else if (std.mem.eql(u8, kind, "PLTE")) {
            for (0..@min(256, len / 3)) |i| palette[i] = .{ data[i * 3], data[i * 3 + 1], data[i * 3 + 2], 255 };
        } else if (std.mem.eql(u8, kind, "tRNS")) {
            const h = hdr orelse return error.InvalidImage;
            switch (h.color) {
                3 => for (0..@min(256, len)) |i| {
                    palette[i][3] = data[i];
                },
                0 => if (len >= 2) {
                    trns_key = .{ std.mem.readInt(u16, data[0..2], .big), 0, 0 };
                },
                2 => if (len >= 6) {
                    trns_key = .{ std.mem.readInt(u16, data[0..2], .big), std.mem.readInt(u16, data[2..4], .big), std.mem.readInt(u16, data[4..6], .big) };
                },
                else => {},
            }
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    const h = hdr orelse return error.InvalidImage;
    const channels: u32 = switch (h.color) {
        0 => 1,
        2 => 3,
        3 => 1,
        4 => 2,
        6 => 4,
        else => return error.InvalidImage,
    };
    if (h.depth != 1 and h.depth != 2 and h.depth != 4 and h.depth != 8 and h.depth != 16) return error.InvalidImage;
    var out = try Bitmap.init(gpa, h.w, h.h);
    errdefer out.deinit(gpa);
    const bpp_bits = channels * h.depth;
    const raw_len = try rawLength(h, bpp_bits);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    try inflate(gpa, idat.items, raw);
    const ctx: Ctx = .{ .h = h, .channels = channels, .bpp_bits = bpp_bits, .palette = &palette, .trns = trns_key };
    if (h.interlace == 0) {
        try ctx.pass(raw, &out, h.w, h.h, 0, 0, 1, 1);
    } else {
        const passes = [7][4]u32{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };
        var off: usize = 0;
        for (passes) |p| {
            const pw = (h.w + p[2] - 1 - p[0]) / p[2];
            const ph = (h.h + p[3] - 1 - p[1]) / p[3];
            if (pw == 0 or ph == 0) continue;
            const n = (stride(pw, bpp_bits) + 1) * ph;
            try ctx.pass(raw[off..][0..n], &out, pw, ph, p[0], p[1], p[2], p[3]);
            off += n;
        }
    }
    return out;
}

fn stride(w: u32, bpp_bits: u32) usize {
    return (@as(usize, w) * bpp_bits + 7) / 8;
}

fn rawLength(h: Header, bpp_bits: u32) !usize {
    if (@as(u64, h.w) * h.h > @import("bitmap.zig").max_pixels) return error.ImageTooLarge;
    if (h.interlace == 0) return (stride(h.w, bpp_bits) + 1) * h.h;
    var total: usize = 0;
    const passes = [7][4]u32{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };
    for (passes) |p| {
        const pw = (h.w + p[2] - 1 - p[0]) / p[2];
        const ph = (h.h + p[3] - 1 - p[1]) / p[3];
        if (pw == 0 or ph == 0) continue;
        total += (stride(pw, bpp_bits) + 1) * ph;
    }
    return total;
}

/// Inflates a zlib stream into exactly `out`.
pub fn inflate(gpa: Allocator, z: []const u8, out: []u8) !void {
    var in: std.Io.Reader = .fixed(z);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var d: flate.Decompress = .init(&in, .zlib, window);
    d.reader.readSliceAll(out) catch return error.InvalidImage;
}

const Ctx = struct {
    h: Header,
    channels: u32,
    bpp_bits: u32,
    palette: *const [256][4]u8,
    trns: ?[3]u16,

    fn pass(x: Ctx, raw: []u8, out: *Bitmap, w: u32, hh: u32, x0: u32, y0: u32, dx: u32, dy: u32) !void {
        const st = stride(w, x.bpp_bits);
        const bpp = @max(1, x.bpp_bits / 8);
        var prev: ?[]const u8 = null;
        for (0..hh) |y| {
            const line = raw[y * (st + 1) ..][0 .. st + 1];
            const cur = line[1..];
            try unfilter(line[0], cur, prev, bpp);
            for (0..w) |i| out.set(x0 + i * dx, y0 + y * dy, x.pixel(cur, i));
            prev = cur;
        }
    }

    fn sample(x: Ctx, row: []const u8, index: usize) u16 {
        return switch (x.h.depth) {
            16 => std.mem.readInt(u16, row[index * 2 ..][0..2], .big),
            8 => row[index],
            else => blk: {
                const d: u3 = @intCast(x.h.depth);
                const per = 8 / @as(usize, d);
                const byte = row[index / per];
                const shift: u3 = @intCast(8 - @as(usize, d) * (index % per + 1));
                break :blk (byte >> shift) & ((@as(u8, 1) << d) - 1);
            },
        };
    }

    fn to8(x: Ctx, v: u16) u8 {
        return switch (x.h.depth) {
            16 => @intCast(v >> 8),
            8 => @intCast(v),
            4 => @intCast(v * 17),
            2 => @intCast(v * 85),
            else => @intCast(v * 255),
        };
    }

    fn pixel(x: Ctx, row: []const u8, i: usize) [4]u8 {
        const c = x.channels;
        switch (x.h.color) {
            3 => return x.palette[x.sample(row, i) & 0xff],
            0 => {
                const v = x.sample(row, i);
                const a: u8 = if (x.trns) |k| (if (k[0] == v) 0 else 255) else 255;
                const g = x.to8(v);
                return .{ g, g, g, a };
            },
            4 => {
                const g = x.to8(x.sample(row, i * c));
                return .{ g, g, g, x.to8(x.sample(row, i * c + 1)) };
            },
            2 => {
                const r = x.sample(row, i * c);
                const g = x.sample(row, i * c + 1);
                const b = x.sample(row, i * c + 2);
                const a: u8 = if (x.trns) |k| (if (k[0] == r and k[1] == g and k[2] == b) 0 else 255) else 255;
                return .{ x.to8(r), x.to8(g), x.to8(b), a };
            },
            else => return .{ x.to8(x.sample(row, i * c)), x.to8(x.sample(row, i * c + 1)), x.to8(x.sample(row, i * c + 2)), x.to8(x.sample(row, i * c + 3)) },
        }
    }
};

fn unfilter(kind: u8, cur: []u8, prev: ?[]const u8, bpp: usize) !void {
    switch (kind) {
        0 => {},
        1 => for (bpp..cur.len) |i| {
            cur[i] +%= cur[i - bpp];
        },
        2 => if (prev) |p| for (cur, p) |*c, u| {
            c.* +%= u;
        },
        3 => for (cur, 0..) |*c, i| {
            const left: u16 = if (i >= bpp) cur[i - bpp] else 0;
            const up: u16 = if (prev) |p| p[i] else 0;
            c.* +%= @intCast((left + up) / 2);
        },
        4 => for (cur, 0..) |*c, i| {
            const a: i16 = if (i >= bpp) cur[i - bpp] else 0;
            const b: i16 = if (prev) |p| p[i] else 0;
            const cc: i16 = if (i >= bpp) (if (prev) |p| p[i - bpp] else 0) else 0;
            const pp = a + b - cc;
            const pa = @abs(pp - a);
            const pb = @abs(pp - b);
            const pc = @abs(pp - cc);
            const pred: i16 = if (pa <= pb and pa <= pc) a else if (pb <= pc) b else cc;
            c.* +%= @intCast(pred);
        },
        else => return error.InvalidImage,
    }
}

const t = std.testing;
const encodePng = @import("bitmap.zig").encodePng;

test "round trip through the stored encoder" {
    var b = try Bitmap.init(t.allocator, 3, 2);
    defer b.deinit(t.allocator);
    for (0..6) |i| b.set(i % 3, i / 3, .{ @intCast(i * 40), 7, 9, @intCast(255 - i) });
    const png = try encodePng(t.allocator, b);
    defer t.allocator.free(png);
    try t.expectEqual([2]u32{ 3, 2 }, dims(png).?);
    const d = try decode(t.allocator, png);
    defer d.deinit(t.allocator);
    try t.expectEqualSlices(u8, b.rgba, d.rgba);
}

test "palette PNG with transparency and filters" {
    // 2x2, 2-bit palette, filter Sub on row 0, Up on row 1 (made by hand).
    const raw = [_]u8{ 1, 0b00_01_0000, 2, 0b10_11_0000 };
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(t.allocator);
    try z.appendSlice(t.allocator, &.{ 0x78, 0x01, 1, 4, 0, 0xfb, 0xff });
    try z.appendSlice(t.allocator, &raw);
    var ad = std.hash.Adler32{};
    ad.update(&raw);
    var s: [4]u8 = undefined;
    std.mem.writeInt(u32, &s, ad.adler, .big);
    try z.appendSlice(t.allocator, &s);
    var png: std.ArrayList(u8) = .empty;
    defer png.deinit(t.allocator);
    try png.appendSlice(t.allocator, signature);
    const parts = [_]struct { k: *const [4]u8, d: []const u8 }{
        .{ .k = "IHDR", .d = &.{ 0, 0, 0, 2, 0, 0, 0, 2, 2, 3, 0, 0, 0 } },
        .{ .k = "PLTE", .d = &.{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 9, 9, 9 } },
        .{ .k = "tRNS", .d = &.{ 255, 128 } },
        .{ .k = "IDAT", .d = z.items },
        .{ .k = "IEND", .d = "" },
    };
    for (parts) |p| {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(p.d.len), .big);
        try png.appendSlice(t.allocator, &len);
        try png.appendSlice(t.allocator, p.k);
        try png.appendSlice(t.allocator, p.d);
        try png.appendSlice(t.allocator, &.{ 0, 0, 0, 0 }); // CRCs are not checked
    }
    const d = try decode(t.allocator, png.items);
    defer d.deinit(t.allocator);
    // Row 0 (Sub on one byte): indexes 0, 1. Row 1 (Up): 0b1011_0000 + 0b0001_0000 -> 3, 0.
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, d.get(0, 0));
    try t.expectEqual([4]u8{ 0, 255, 0, 128 }, d.get(1, 0));
    try t.expectEqual([4]u8{ 9, 9, 9, 255 }, d.get(0, 1));
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, d.get(1, 1));
}
