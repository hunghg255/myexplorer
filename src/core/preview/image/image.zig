//! Pictures for previews: PNG, JPEG, GIF, BMP, WebP and ICO bytes to
//! premultiplied BGRA at most `Image.max_side` on a side, turned by their
//! EXIF orientation. Windows decodes with WIC (every installed codec, WebP
//! and progressive JPEG included); elsewhere, and when WIC fails, the
//! decoders here (no WebP, no progressive JPEG: error.UnsupportedImage).
const std = @import("std");
const builtin = @import("builtin");
const bitmap = @import("bitmap.zig");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const gif = @import("gif.zig");
const bmp = @import("bmp.zig");
const exif = @import("exif.zig");
const wic = @import("../../../platform/win32/wic.zig");
const Image = @import("../types.zig").Image;

const Allocator = std.mem.Allocator;
pub const Bitmap = bitmap.Bitmap;
pub const encodePng = bitmap.encodePng;

pub const Format = enum { png, jpeg, gif, bmp, ico, webp, unknown };

pub fn sniff(b: []const u8) Format {
    if (png.isPng(b)) return .png;
    if (jpeg.isJpeg(b)) return .jpeg;
    if (gif.isGif(b)) return .gif;
    if (bmp.isBmp(b)) return .bmp;
    if (b.len > 12 and std.mem.eql(u8, b[0..4], "RIFF") and std.mem.eql(u8, b[8..12], "WEBP")) return .webp;
    if (bmp.isIco(b)) return .ico;
    return .unknown;
}

/// `bytes` decoded to a straight RGBA bitmap, oriented, at most `max_side`
/// on a side (owned by `gpa`). `source` gets the oriented full size.
pub fn decodeBitmap(gpa: Allocator, bytes: []const u8, max_side: u32, source: *[2]u32) !Bitmap {
    const fmt = sniff(bytes);
    const o: u16 = if (fmt == .jpeg) exif.jpegOrientation(bytes) else 1;
    var b = blk: {
        if (builtin.os.tag == .windows) {
            var src: [2]u32 = undefined;
            if (wic.decode(gpa, bytes, max_side, &src)) |d| {
                defer gpa.free(d.bgra);
                source.* = src;
                break :blk try bitmap.fromPremulBgra(gpa, d.width, d.height, d.bgra);
            } else |_| {}
        }
        const raw = switch (fmt) {
            .png => try png.decode(gpa, bytes),
            .jpeg => try jpeg.decode(gpa, bytes),
            .gif => try gif.decode(gpa, bytes),
            .bmp => try bmp.decode(gpa, bytes),
            .ico => try bmp.decodeIco(gpa, bytes),
            .webp => return error.UnsupportedImage,
            .unknown => return error.InvalidImage,
        };
        source.* = .{ raw.width, raw.height };
        break :blk raw;
    };
    errdefer b.deinit(gpa);
    b = try bitmap.fit(gpa, b, max_side);
    b = try bitmap.orient(gpa, b, o);
    if (o >= 5) source.* = .{ source[1], source[0] };
    return b;
}

/// `bytes` as an `Image` for the screen, pixels in `arena`.
pub fn decode(arena: Allocator, gpa: Allocator, bytes: []const u8, max_side: u32) !Image {
    var src: [2]u32 = undefined;
    const b = try decodeBitmap(gpa, bytes, max_side, &src);
    defer b.deinit(gpa);
    return .{ .width = b.width, .height = b.height, .bgra = try bitmap.toPremulBgra(arena, b), .source_width = src[0], .source_height = src[1] };
}

/// `bytes` re-encoded as a PNG of at most `max_side` (for Markdown pictures).
pub fn toPng(gpa: Allocator, bytes: []const u8, max_side: u32) ![]u8 {
    var src: [2]u32 = undefined;
    const b = try decodeBitmap(gpa, bytes, max_side, &src);
    defer b.deinit(gpa);
    return encodePng(gpa, b);
}

/// An `Image` from premultiplied BGRA pixels (shell thumbnails, PDF pages), copied into `arena`.
pub fn fromBgra(arena: Allocator, gpa: Allocator, w: u32, h: u32, bgra: []const u8, max_side: u32) !Image {
    var b = try bitmap.fromPremulBgra(gpa, w, h, bgra);
    defer b.deinit(gpa);
    b = try bitmap.fit(gpa, b, max_side);
    return .{ .width = b.width, .height = b.height, .bgra = try bitmap.toPremulBgra(arena, b), .source_width = w, .source_height = h };
}

/// An `Image` from straight RGBA (core/shell thumbnails), copied into `arena`.
pub fn fromRgba(arena: Allocator, gpa: Allocator, w: u32, h: u32, rgba: []const u8, max_side: u32) !Image {
    var b = try Bitmap.init(gpa, w, h);
    @memcpy(b.rgba, rgba[0..b.rgba.len]);
    defer b.deinit(gpa);
    b = try bitmap.fit(gpa, b, max_side);
    return .{ .width = b.width, .height = b.height, .bgra = try bitmap.toPremulBgra(arena, b), .source_width = w, .source_height = h };
}

test {
    _ = bitmap;
    _ = png;
    _ = jpeg;
    _ = gif;
    _ = bmp;
    _ = exif;
    _ = wic;
}

const t = std.testing;

test "decode dispatches, fits and reports the source size" {
    var big = try Bitmap.init(t.allocator, 40, 20);
    defer big.deinit(t.allocator);
    @memset(big.rgba, 255);
    const p = try encodePng(t.allocator, big);
    defer t.allocator.free(p);
    try t.expectEqual(Format.png, sniff(p));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const img = try decode(arena.allocator(), t.allocator, p, 10);
    try t.expectEqual(@as(u32, 10), img.width);
    try t.expectEqual(@as(u32, 5), img.height);
    try t.expectEqual(@as(u32, 40), img.source_width);
    try t.expectEqual(Format.webp, sniff("RIFF\x00\x00\x00\x00WEBPVP8 "));
    try t.expectError(error.InvalidImage, decode(arena.allocator(), t.allocator, "nope", 10));
    const j = try decode(arena.allocator(), t.allocator, @embedFile("testdata/rb.jpg"), 64);
    try t.expectEqual(@as(u32, 16), j.width);
}
