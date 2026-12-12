//! Pictures Windows decodes with the Windows Imaging Component (JPEG incl.
//! progressive, GIF, BMP, TIFF, ICO, WebP and HEIC where their codecs are
//! installed, PNG), scaled on decode when larger than asked. Out:
//! premultiplied BGRA. After myzig's src/windows/wic.zig (MIT); vtable
//! indexes from wincodec.h (Windows SDK 10.0.22621).
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");

extern "ole32" fn CoCreateInstance(clsid: *const com.GUID, outer: ?*anyopaque, ctx: u32, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) com.HRESULT;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;

const CLSID_WICImagingFactory = com.GUID.parse("cacaf262-9370-4615-a13b-9f5539da4c0a");
const IID_IWICImagingFactory = com.GUID.parse("ec5ec8a9-c395-4314-9c77-54d7a935ff70");
const GUID_WICPixelFormat32bppPBGRA = com.GUID.parse("6fddc324-4e03-4bfe-b185-3d77768dc910");

pub const Decoded = struct { width: u32, height: u32, bgra: []u8 };

// IWICImagingFactory: CreateDecoderFromStream 4, CreateFormatConverter 10,
// CreateBitmapScaler 11, CreateStream 14. IWICStream: InitializeFromMemory 16.
// IWICBitmapDecoder: GetFrame 13. IWICBitmapSource: GetSize 3, CopyPixels 7.
// IWICFormatConverter: Initialize 8. IWICBitmapScaler: Initialize 8.
const factory_create_decoder_from_stream = 4;
const factory_create_format_converter = 10;
const factory_create_bitmap_scaler = 11;
const factory_create_stream = 14;
const stream_initialize_from_memory = 16;
const decoder_get_frame = 13;
const source_get_size = 3;
const source_copy_pixels = 7;
const converter_initialize = 8;
const scaler_initialize = 8;
/// WICBitmapInterpolationModeFant.
const interpolation_fant: u32 = 3;

/// Decodes `bytes`; when its longest side is over `max_side`, scaled to it.
/// `source` gets the picture's own size.
pub fn decode(gpa: std.mem.Allocator, bytes: []const u8, max_side: u32, source: *[2]u32) !Decoded {
    if (builtin.os.tag != .windows) return error.Unsupported;
    if (bytes.len == 0 or bytes.len > std.math.maxInt(u32)) return error.InvalidImage;
    const hr_init = com.CoInitializeEx(null, 0x2); // COINIT_APARTMENTTHREADED
    defer if (hr_init == 0 or hr_init == 1) CoUninitialize();
    var factory: ?com.Object = null;
    if (com.failed(CoCreateInstance(&CLSID_WICImagingFactory, null, 1, &IID_IWICImagingFactory, &factory))) return error.Wic;
    defer com.release(factory);
    var stream: ?com.Object = null;
    if (com.failed(com.call(factory.?, factory_create_stream, .{&stream}))) return error.Wic;
    defer com.release(stream);
    if (com.failed(com.call(stream.?, stream_initialize_from_memory, .{ bytes.ptr, @as(u32, @intCast(bytes.len)) }))) return error.Wic;
    var decoder: ?com.Object = null;
    if (com.failed(com.call(factory.?, factory_create_decoder_from_stream, .{ stream.?, @as(?*const com.GUID, null), @as(u32, 0), &decoder }))) return error.InvalidImage;
    defer com.release(decoder);
    var frame: ?com.Object = null;
    if (com.failed(com.call(decoder.?, decoder_get_frame, .{ @as(u32, 0), &frame }))) return error.InvalidImage;
    defer com.release(frame);
    var fw: u32 = 0;
    var fh: u32 = 0;
    if (com.failed(com.call(frame.?, source_get_size, .{ &fw, &fh }))) return error.Wic;
    if (fw == 0 or fh == 0) return error.InvalidImage;
    source.* = .{ fw, fh };
    var src: com.Object = frame.?;
    var scaler: ?com.Object = null;
    defer com.release(scaler);
    if (@max(fw, fh) > max_side) {
        const longest = @max(fw, fh);
        const nw: u32 = @max(1, @as(u32, @intCast(@as(u64, fw) * max_side / longest)));
        const nh: u32 = @max(1, @as(u32, @intCast(@as(u64, fh) * max_side / longest)));
        if (!com.failed(com.call(factory.?, factory_create_bitmap_scaler, .{&scaler})) and
            !com.failed(com.call(scaler.?, scaler_initialize, .{ frame.?, nw, nh, interpolation_fant })))
            src = scaler.?;
    }
    var conv: ?com.Object = null;
    if (com.failed(com.call(factory.?, factory_create_format_converter, .{&conv}))) return error.Wic;
    defer com.release(conv);
    if (com.failed(com.call(conv.?, converter_initialize, .{ src, &GUID_WICPixelFormat32bppPBGRA, @as(u32, 0), @as(?*anyopaque, null), @as(f64, 0), @as(u32, 0) }))) return error.Wic;
    var w: u32 = 0;
    var h: u32 = 0;
    if (com.failed(com.call(conv.?, source_get_size, .{ &w, &h }))) return error.Wic;
    if (w == 0 or h == 0 or @as(u64, w) * h > 64 << 20) return error.InvalidImage;
    const stride = w * 4;
    const out = try gpa.alloc(u8, @as(usize, stride) * h);
    errdefer gpa.free(out);
    if (com.failed(com.call(conv.?, source_copy_pixels, .{ @as(?*const anyopaque, null), stride, @as(u32, @intCast(out.len)), out.ptr }))) return error.Wic;
    return .{ .width = w, .height = h, .bgra = out };
}

test "WIC decodes a PNG" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // 1x1 opaque red PNG.
    const png = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc\xf8\xcf\xc0\x00\x00\x03\x01\x01\x00\xc9\xfe\x92\xef\x00\x00\x00\x00IEND\xaeB`\x82";
    var src: [2]u32 = undefined;
    const d = try decode(std.testing.allocator, png, 64, &src);
    defer std.testing.allocator.free(d.bgra);
    try std.testing.expectEqual(@as(u32, 1), d.width);
    try std.testing.expectEqual(@as(u8, 255), d.bgra[2]);
}
