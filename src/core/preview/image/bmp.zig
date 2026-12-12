//! BMP (uncompressed 1/4/8/16/24/32-bit, bit fields, bottom-up or
//! top-down) and ICO/CUR (the largest image: PNG, or a DIB with its AND
//! mask) decoders. Out: straight RGBA.
const std = @import("std");
const Bitmap = @import("bitmap.zig").Bitmap;
const png = @import("png.zig");

const Allocator = std.mem.Allocator;

pub fn isBmp(b: []const u8) bool {
    return b.len > 26 and b[0] == 'B' and b[1] == 'M';
}

pub fn isIco(b: []const u8) bool {
    return b.len > 6 and b[0] == 0 and b[1] == 0 and (b[2] == 1 or b[2] == 2) and b[3] == 0;
}

fn rd32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}
fn rd16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

pub fn decode(gpa: Allocator, b: []const u8) !Bitmap {
    if (!isBmp(b)) return error.InvalidImage;
    const off = rd32(b, 10);
    return decodeDib(gpa, b[14..], off -| 14, false);
}

/// A DIB (BITMAPINFOHEADER and on); `pixels_at` is where its pixels start
/// within `dib` (0: right after the header and palette). An icon's DIB is
/// twice as tall, its AND mask below the colours.
fn decodeDib(gpa: Allocator, dib: []const u8, pixels_at: usize, icon: bool) !Bitmap {
    if (dib.len < 16) return error.InvalidImage;
    const hsize = rd32(dib, 0);
    var w: i32 = 0;
    var h: i32 = 0;
    var bpp: u16 = 0;
    var compression: u32 = 0;
    var colors_used: u32 = 0;
    if (hsize == 12) {
        w = rd16(dib, 4);
        h = rd16(dib, 6);
        bpp = rd16(dib, 10);
    } else {
        if (dib.len < 40) return error.InvalidImage;
        w = @bitCast(rd32(dib, 4));
        h = @bitCast(rd32(dib, 8));
        bpp = rd16(dib, 14);
        compression = rd32(dib, 16);
        colors_used = rd32(dib, 32);
    }
    if (icon) h = @divTrunc(h, 2);
    const top_down = h < 0;
    const width: u32 = @abs(w);
    const height: u32 = @abs(h);
    var masks = [4]u32{ 0x00ff0000, 0x0000ff00, 0x000000ff, 0 };
    if (bpp == 16) masks = .{ 0x7c00, 0x03e0, 0x001f, 0 };
    if (compression == 3 or compression == 6) {
        if (hsize >= 52 or dib.len >= hsize + 12) {
            const at: usize = if (hsize >= 52) 40 else hsize;
            masks[0] = rd32(dib, at);
            masks[1] = rd32(dib, at + 4);
            masks[2] = rd32(dib, at + 8);
            if (hsize >= 56) masks[3] = rd32(dib, 52);
        }
    } else if (compression != 0) return error.UnsupportedImage;
    if (bpp == 32 and compression == 0) masks[3] = 0xff000000;
    const pal_entry: usize = if (hsize == 12) 3 else 4;
    const pal_count: usize = if (bpp <= 8) (if (colors_used > 0) colors_used else @as(usize, 1) << @intCast(bpp)) else 0;
    const pal_at: usize = hsize + (if (compression == 3 and hsize == 40) @as(usize, 12) else 0);
    const data_at = if (pixels_at > 0) pixels_at else pal_at + pal_count * pal_entry;
    const row_len = ((@as(usize, width) * bpp + 31) / 32) * 4;
    if (data_at + row_len * height > dib.len) return error.InvalidImage;
    var out = try Bitmap.init(gpa, width, height);
    errdefer out.deinit(gpa);
    var any_alpha = false;
    for (0..height) |row| {
        const y = if (top_down) row else height - 1 - row;
        const line = dib[data_at + row * row_len ..][0..row_len];
        for (0..width) |x| {
            const px: [4]u8 = switch (bpp) {
                1, 2, 4, 8 => blk: {
                    const per = 8 / bpp;
                    const shift: u3 = @intCast(8 - bpp * (x % per + 1));
                    const idx = (line[x / per] >> shift) & ((@as(u16, 1) << @intCast(bpp)) - 1);
                    const pe = pal_at + idx * pal_entry;
                    if (idx >= pal_count or pe + 3 > dib.len) break :blk .{ 0, 0, 0, 255 };
                    break :blk .{ dib[pe + 2], dib[pe + 1], dib[pe], 255 };
                },
                24 => .{ line[x * 3 + 2], line[x * 3 + 1], line[x * 3], 255 },
                16, 32 => blk: {
                    const v: u32 = if (bpp == 16) rd16(line, x * 2) else rd32(line, x * 4);
                    const a = if (masks[3] != 0) field(v, masks[3]) else 255;
                    if (masks[3] != 0 and a != 0) any_alpha = true;
                    break :blk .{ field(v, masks[0]), field(v, masks[1]), field(v, masks[2]), a };
                },
                else => return error.UnsupportedImage,
            };
            out.set(x, y, px);
        }
    }
    // 32-bit files that leave alpha all zero mean opaque.
    if (bpp == 32 and !any_alpha) {
        var i: usize = 3;
        while (i < out.rgba.len) : (i += 4) out.rgba[i] = 255;
    }
    if (icon and !(bpp == 32 and any_alpha)) {
        const mask_at = data_at + row_len * height;
        const mask_row = ((@as(usize, width) + 31) / 32) * 4;
        if (mask_at + mask_row * height <= dib.len) for (0..height) |row| {
            const y = if (top_down) row else height - 1 - row;
            for (0..width) |x| {
                const bit = (dib[mask_at + row * mask_row + x / 8] >> @intCast(7 - x % 8)) & 1;
                if (bit == 1) out.rgba[(y * width + x) * 4 + 3] = 0;
            }
        };
    }
    return out;
}

fn field(v: u32, mask: u32) u8 {
    if (mask == 0) return 0;
    const shift: u5 = @intCast(@ctz(mask));
    const bits = @popCount(mask);
    const raw = (v & mask) >> shift;
    if (bits >= 8) return @intCast(raw >> @intCast(bits - 8));
    const max = (@as(u32, 1) << @intCast(bits)) - 1;
    return @intCast(raw * 255 / max);
}

/// The largest picture of an icon file.
pub fn decodeIco(gpa: Allocator, b: []const u8) !Bitmap {
    if (!isIco(b)) return error.InvalidImage;
    const count = rd16(b, 4);
    var best: ?usize = null;
    var best_area: u32 = 0;
    var best_bpp: u16 = 0;
    for (0..count) |i| {
        const e = 6 + i * 16;
        if (e + 16 > b.len) break;
        const w: u32 = if (b[e] == 0) 256 else b[e];
        const h: u32 = if (b[e + 1] == 0) 256 else b[e + 1];
        const bpp = rd16(b, e + 6);
        if (w * h > best_area or (w * h == best_area and bpp > best_bpp)) {
            best = e;
            best_area = w * h;
            best_bpp = bpp;
        }
    }
    const e = best orelse return error.InvalidImage;
    const size = rd32(b, e + 8);
    const at = rd32(b, e + 12);
    if (at + size > b.len) return error.InvalidImage;
    const data = b[at..][0..size];
    if (png.isPng(data)) return png.decode(gpa, data);
    return decodeDib(gpa, data, 0, true);
}

const t = std.testing;

test "24-bit bottom-up BMP" {
    // 2x2: bottom row blue, red; top row green, white.
    var f: [70]u8 = @splat(0);
    f[0] = 'B';
    f[1] = 'M';
    std.mem.writeInt(u32, f[2..6], 70, .little);
    std.mem.writeInt(u32, f[10..14], 54, .little);
    std.mem.writeInt(u32, f[14..18], 40, .little);
    std.mem.writeInt(i32, f[18..22], 2, .little);
    std.mem.writeInt(i32, f[22..26], 2, .little);
    std.mem.writeInt(u16, f[26..28], 1, .little);
    std.mem.writeInt(u16, f[28..30], 24, .little);
    @memcpy(f[54..62], &[_]u8{ 255, 0, 0, 0, 0, 255, 0, 0 });
    @memcpy(f[62..70], &[_]u8{ 0, 255, 0, 255, 255, 255, 0, 0 });
    const b = try decode(t.allocator, &f);
    defer b.deinit(t.allocator);
    try t.expectEqual([4]u8{ 0, 255, 0, 255 }, b.get(0, 0));
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, b.get(1, 0));
    try t.expectEqual([4]u8{ 0, 0, 255, 255 }, b.get(0, 1));
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, b.get(1, 1));
}

test "an icon holding a PNG" {
    var px = try Bitmap.init(t.allocator, 2, 2);
    defer px.deinit(t.allocator);
    px.set(1, 1, .{ 1, 2, 3, 4 });
    const p = try @import("bitmap.zig").encodePng(t.allocator, px);
    defer t.allocator.free(p);
    var ico: std.ArrayList(u8) = .empty;
    defer ico.deinit(t.allocator);
    try ico.appendSlice(t.allocator, &.{ 0, 0, 1, 0, 1, 0, 2, 2, 0, 0, 1, 0, 32, 0 });
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, @intCast(p.len), .little);
    try ico.appendSlice(t.allocator, &n);
    std.mem.writeInt(u32, &n, 22, .little);
    try ico.appendSlice(t.allocator, &n);
    try ico.appendSlice(t.allocator, p);
    const b = try decodeIco(t.allocator, ico.items);
    defer b.deinit(t.allocator);
    try t.expectEqual([4]u8{ 1, 2, 3, 4 }, b.get(1, 1));
}
