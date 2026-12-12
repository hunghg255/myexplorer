//! Windows pictures as straight RGBA for core/shell: shell icons (HICON),
//! menu bitmaps (HBITMAP), shell thumbnails (IShellItemImageFactory) and
//! picture files Windows decodes (WIC). Windows only; callers check.
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");
const api = @import("shell_api.zig");
const ids = @import("shell_guids.zig");

const Allocator = std.mem.Allocator;

/// Straight (not premultiplied) RGBA, rows top-down.
pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,
};

const BI_RGB: u32 = 0;
const DIB_RGB_COLORS: u32 = 0;

fn readBits(dc: api.HDC, bm: api.HBITMAP, w: u32, h: u32, out: []u8) bool {
    var bi: api.BITMAPINFO = .{ .header = .{ .biWidth = @intCast(w), .biHeight = -@as(i32, @intCast(h)), .biBitCount = 32, .biCompression = BI_RGB } };
    return api.GetDIBits(dc, bm, 0, h, out.ptr, &bi, DIB_RGB_COLORS) > 0;
}

fn swapRB(px: []u8) void {
    var i: usize = 0;
    while (i + 3 < px.len) : (i += 4) std.mem.swap(u8, &px[i], &px[i + 2]);
}

/// An icon's pixels (VeloFiles' hicon_to_png): 32-bit colour, the mask
/// used as alpha when the colour has none; icons over 256 px refused.
/// `icon` is not destroyed.
pub fn iconToRgba(gpa: Allocator, icon: api.HICON) ?Image {
    var info: api.ICONINFO = .{};
    const got = api.GetIconInfo(icon, &info);
    defer {
        if (info.hbmColor) |b| _ = api.DeleteObject(b);
        if (info.hbmMask) |b| _ = api.DeleteObject(b);
    }
    if (got == 0) return null;
    const color = info.hbmColor orelse return null;
    var bm: api.BITMAP = .{};
    if (api.GetObjectW(color, @sizeOf(api.BITMAP), &bm) == 0) return null;
    if (bm.bmWidth <= 0 or bm.bmHeight <= 0 or bm.bmWidth > 256 or bm.bmHeight > 256) return null;
    const w: u32 = @intCast(bm.bmWidth);
    const h: u32 = @intCast(bm.bmHeight);
    const px = gpa.alloc(u8, @as(usize, w) * h * 4) catch return null;
    const dc = api.GetDC(null) orelse {
        gpa.free(px);
        return null;
    };
    defer _ = api.ReleaseDC(null, dc);
    @memset(px, 0);
    if (!readBits(dc, color, w, h, px)) {
        gpa.free(px);
        return null;
    }
    var has_alpha = false;
    var i: usize = 3;
    while (i < px.len) : (i += 4) if (px[i] != 0) {
        has_alpha = true;
        break;
    };
    if (!has_alpha) if (info.hbmMask) |mask_bm| {
        const mask = gpa.alloc(u8, px.len) catch null;
        if (mask) |m| {
            defer gpa.free(m);
            if (readBits(dc, mask_bm, w, h, m)) {
                var k: usize = 0;
                while (k < px.len) : (k += 4) px[k + 3] = if (m[k] == 0) 255 else 0;
            }
        }
    };
    swapRB(px);
    return .{ .width = w, .height = h, .rgba = px };
}

/// A menu item bitmap's pixels (VeloFiles' bitmap_to_png_uri): HBMMENU_*
/// sentinels and bitmaps over 128 px skipped; 1-bit bitmaps become a dark
/// glyph on transparent, bitmaps without alpha made opaque.
pub fn menuBitmapToRgba(gpa: Allocator, hbm: ?api.HBITMAP) ?Image {
    const b = hbm orelse return null;
    const raw: isize = @bitCast(@intFromPtr(b));
    if (raw >= -1 and raw <= 11) return null;
    var bm: api.BITMAP = .{};
    if (api.GetObjectW(b, @sizeOf(api.BITMAP), &bm) == 0) return null;
    const h_abs: i32 = if (bm.bmHeight < 0) -bm.bmHeight else bm.bmHeight;
    if (bm.bmBitsPixel == 0 or bm.bmWidth <= 0 or h_abs <= 0 or bm.bmWidth > 128 or h_abs > 128) return null;
    const w: u32 = @intCast(bm.bmWidth);
    const h: u32 = @intCast(h_abs);
    const px = gpa.alloc(u8, @as(usize, w) * h * 4) catch return null;
    @memset(px, 0);
    const dc = api.GetDC(null) orelse {
        gpa.free(px);
        return null;
    };
    const ok = readBits(dc, b, w, h, px);
    _ = api.ReleaseDC(null, dc);
    if (!ok) {
        gpa.free(px);
        return null;
    }
    fixMenuPixels(px, bm.bmBitsPixel);
    return .{ .width = w, .height = h, .rgba = px };
}

/// BGRA from GetDIBits to the RGBA a menu shows (pure, tested).
pub fn fixMenuPixels(px: []u8, bits_per_pixel: u16) void {
    if (bits_per_pixel == 1) {
        var i: usize = 0;
        while (i + 3 < px.len) : (i += 4) {
            const v: [4]u8 = if (px[i] > 127) .{ 0, 0, 0, 0 } else .{ 110, 118, 130, 255 };
            @memcpy(px[i..][0..4], &v);
        }
        return;
    }
    var all_zero = true;
    var i: usize = 3;
    while (i < px.len) : (i += 4) if (px[i] != 0) {
        all_zero = false;
        break;
    };
    const opaque_fix = bits_per_pixel < 32 or all_zero;
    swapRB(px);
    if (opaque_fix) {
        var k: usize = 3;
        while (k < px.len) : (k += 4) px[k] = 255;
    }
}

const SIIGBF_RESIZETOFIT: u32 = 0x0;
const SIIGBF_BIGGERSIZEOK: u32 = 0x1;
const SIIGBF_THUMBNAILONLY: u32 = 0x8;

/// A shell thumbnail (or the icon when `thumbnail_only` is false and
/// none exists) of `path_w`, at most `size` px (IShellItemImageFactory).
/// COM must be initialised on this thread.
pub fn thumbnail(gpa: Allocator, path_w: [*:0]const u16, size: u32, thumbnail_only: bool) ?Image {
    var factory: ?com.Object = null;
    if (com.failed(api.SHCreateItemFromParsingName(path_w, null, &ids.IID_IShellItemImageFactory, &factory))) return null;
    defer com.release(factory);
    const flags: u32 = SIIGBF_RESIZETOFIT | (if (thumbnail_only) SIIGBF_THUMBNAILONLY else 0);
    var hbm: ?api.HBITMAP = null;
    const sz: api.SIZE = .{ .cx = @intCast(size), .cy = @intCast(size) };
    if (com.failed(com.call(factory.?, ids.slot.sif_get_image, .{ sz, flags, &hbm }))) return null;
    const b = hbm orelse return null;
    defer _ = api.DeleteObject(b);
    var bm: api.BITMAP = .{};
    if (api.GetObjectW(b, @sizeOf(api.BITMAP), &bm) == 0 or bm.bmWidth <= 0 or bm.bmHeight == 0) return null;
    const w: u32 = @intCast(bm.bmWidth);
    const h: u32 = @intCast(if (bm.bmHeight < 0) -bm.bmHeight else bm.bmHeight);
    const px = gpa.alloc(u8, @as(usize, w) * h * 4) catch return null;
    const dc = api.GetDC(null) orelse {
        gpa.free(px);
        return null;
    };
    const ok = readBits(dc, b, w, h, px);
    _ = api.ReleaseDC(null, dc);
    if (!ok) {
        gpa.free(px);
        return null;
    }
    // The factory's bitmaps are premultiplied BGRA.
    unpremultiplyBgraToRgba(px);
    return .{ .width = w, .height = h, .rgba = px };
}

/// Premultiplied BGRA to straight RGBA, in place (pure, tested).
pub fn unpremultiplyBgraToRgba(px: []u8) void {
    var i: usize = 0;
    while (i + 3 < px.len) : (i += 4) {
        const a = px[i + 3];
        const b = px[i];
        const r = px[i + 2];
        px[i] = r;
        px[i + 2] = b;
        if (a != 0 and a != 255) {
            inline for (0..3) |k| px[i + k] = @intCast(@min(255, (@as(u32, px[i + k]) * 255 + a / 2) / a));
        }
    }
}

/// A picture file's bytes (PNG, ICO, ...) decoded by WIC to RGBA. COM
/// must be initialised on this thread.
pub fn decodePicture(gpa: Allocator, bytes: []const u8) ?Image {
    if (bytes.len == 0 or bytes.len > std.math.maxInt(u32)) return null;
    var factory: ?com.Object = null;
    if (com.failed(api.CoCreateInstance(&ids.CLSID_WICImagingFactory, null, api.CLSCTX_INPROC_SERVER, &ids.IID_IWICImagingFactory, &factory))) return null;
    defer com.release(factory);
    // IWICImagingFactory: CreateDecoderFromStream 4, CreateFormatConverter 10, CreateStream 14.
    var stream: ?com.Object = null;
    if (com.failed(com.call(factory.?, 14, .{&stream}))) return null;
    defer com.release(stream);
    // IWICStream::InitializeFromMemory 16.
    if (com.failed(com.call(stream.?, 16, .{ bytes.ptr, @as(u32, @intCast(bytes.len)) }))) return null;
    var decoder: ?com.Object = null;
    if (com.failed(com.call(factory.?, 4, .{ stream.?, @as(?*const com.GUID, null), @as(u32, 0), &decoder }))) return null;
    defer com.release(decoder);
    var frame: ?com.Object = null;
    // IWICBitmapDecoder::GetFrame 13.
    if (com.failed(com.call(decoder.?, 13, .{ @as(u32, 0), &frame }))) return null;
    defer com.release(frame);
    var conv: ?com.Object = null;
    if (com.failed(com.call(factory.?, 10, .{&conv}))) return null;
    defer com.release(conv);
    // IWICFormatConverter::Initialize 8.
    if (com.failed(com.call(conv.?, 8, .{ frame.?, &ids.GUID_WICPixelFormat32bppBGRA, @as(u32, 0), @as(?*anyopaque, null), @as(f64, 0), @as(u32, 0) }))) return null;
    var w: u32 = 0;
    var h: u32 = 0;
    // IWICBitmapSource::GetSize 3, CopyPixels 7.
    if (com.failed(com.call(conv.?, 3, .{ &w, &h }))) return null;
    if (w == 0 or h == 0 or @as(u64, w) * h > 16 << 20) return null;
    const px = gpa.alloc(u8, @as(usize, w) * h * 4) catch return null;
    if (com.failed(com.call(conv.?, 7, .{ @as(?*const anyopaque, null), w * 4, @as(u32, @intCast(px.len)), px.ptr }))) {
        gpa.free(px);
        return null;
    }
    swapRB(px);
    return .{ .width = w, .height = h, .rgba = px };
}

test "menu pixels: 1-bit glyphs and opaque fix" {
    var mono = [_]u8{ 255, 255, 255, 0, 0, 0, 0, 0 };
    fixMenuPixels(&mono, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 110, 118, 130, 255 }, &mono);
    var rgb = [_]u8{ 1, 2, 3, 0 };
    fixMenuPixels(&rgb, 32);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255 }, &rgb);
    var alpha = [_]u8{ 1, 2, 3, 9 };
    fixMenuPixels(&alpha, 32);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 9 }, &alpha);
}

test "premultiplied BGRA becomes straight RGBA" {
    var px = [_]u8{ 0, 64, 128, 128, 10, 20, 30, 255 };
    unpremultiplyBgraToRgba(&px);
    try std.testing.expectEqualSlices(u8, &.{ 255, 128, 0, 128, 30, 20, 10, 255 }, &px);
}
