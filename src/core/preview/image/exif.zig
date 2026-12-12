//! The EXIF orientation of a JPEG (APP1 "Exif" TIFF block, tag 0x0112),
//! and the size from its frame header without decoding.
const std = @import("std");

/// 1 (as stored) to 8; 1 when the file says nothing.
pub fn jpegOrientation(b: []const u8) u16 {
    if (b.len < 4 or b[0] != 0xFF or b[1] != 0xD8) return 1;
    var pos: usize = 2;
    while (pos + 4 <= b.len) {
        if (b[pos] != 0xFF) return 1;
        const marker = b[pos + 1];
        if (marker == 0xD8 or (marker >= 0xD0 and marker <= 0xD7) or marker == 0x01 or marker == 0xFF) {
            pos += if (marker == 0xFF) 1 else 2;
            continue;
        }
        if (marker == 0xDA or marker == 0xD9) return 1;
        const len = std.mem.readInt(u16, b[pos + 2 ..][0..2], .big);
        const seg_end = pos + 2 + len;
        if (seg_end > b.len) return 1;
        if (marker == 0xE1 and len > 8 and std.mem.eql(u8, b[pos + 4 ..][0..6], "Exif\x00\x00")) {
            return tiffOrientation(b[pos + 10 .. seg_end]) orelse 1;
        }
        pos = seg_end;
    }
    return 1;
}

/// Tag 0x0112 of IFD0 of a TIFF block.
pub fn tiffOrientation(tiff: []const u8) ?u16 {
    if (tiff.len < 8) return null;
    const endian: std.lang.Endian = if (tiff[0] == 'I' and tiff[1] == 'I') .little else if (tiff[0] == 'M' and tiff[1] == 'M') .big else return null;
    const ifd = std.mem.readInt(u32, tiff[4..8], endian);
    if (ifd + 2 > tiff.len) return null;
    const count = std.mem.readInt(u16, tiff[ifd..][0..2], endian);
    for (0..count) |i| {
        const e = ifd + 2 + i * 12;
        if (e + 12 > tiff.len) return null;
        if (std.mem.readInt(u16, tiff[e..][0..2], endian) == 0x0112) {
            const v = std.mem.readInt(u16, tiff[e + 8 ..][0..2], endian);
            return if (v >= 1 and v <= 8) v else null;
        }
    }
    return null;
}

/// Width and height from a JPEG's SOFn header.
pub fn jpegDims(b: []const u8) ?[2]u32 {
    if (b.len < 4 or b[0] != 0xFF or b[1] != 0xD8) return null;
    var pos: usize = 2;
    while (pos + 9 <= b.len) {
        if (b[pos] != 0xFF) return null;
        const m = b[pos + 1];
        if (m == 0xFF) {
            pos += 1;
            continue;
        }
        const len = std.mem.readInt(u16, b[pos + 2 ..][0..2], .big);
        if (m >= 0xC0 and m <= 0xCF and m != 0xC4 and m != 0xC8 and m != 0xCC) {
            return .{ std.mem.readInt(u16, b[pos + 7 ..][0..2], .big), std.mem.readInt(u16, b[pos + 5 ..][0..2], .big) };
        }
        pos += 2 + len;
    }
    return null;
}

test "orientation from a big-endian EXIF block" {
    const tiff = "MM\x00\x2a\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x06\x00\x00";
    var jpg: std.ArrayList(u8) = .empty;
    defer jpg.deinit(std.testing.allocator);
    try jpg.appendSlice(std.testing.allocator, "\xFF\xD8\xFF\xE1");
    const len: u16 = @intCast(2 + 6 + tiff.len);
    try jpg.appendSlice(std.testing.allocator, &std.mem.toBytes(std.mem.nativeToBig(u16, len)));
    try jpg.appendSlice(std.testing.allocator, "Exif\x00\x00" ++ tiff);
    try jpg.appendSlice(std.testing.allocator, "\xFF\xC0\x00\x0b\x08\x00\x10\x00\x20\x01\x01\x11\x00\xFF\xD9");
    try std.testing.expectEqual(@as(u16, 6), jpegOrientation(jpg.items));
    try std.testing.expectEqual([2]u32{ 32, 16 }, jpegDims(jpg.items).?);
    try std.testing.expectEqual(@as(u16, 1), jpegOrientation("\xFF\xD8\xFF\xD9"));
}
