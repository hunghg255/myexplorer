//! PDF pages rendered by Windows.Data.Pdf (Windows 10+): a StorageFile
//! from the path, PdfDocument.LoadFromFileAsync, PdfPage.Render-
//! WithOptionsToStreamAsync into an InMemoryRandomAccessStream (PNG, the
//! default encoder), read back through an IStream (shcore's
//! CreateStreamOverRandomAccessStream). Hand-written vtables; IIDs and
//! method order from the Windows SDK 10.0.22621 `windows.data.pdf.h`,
//! `windows.storage.h`, `windows.storage.streams.h`.
//! Call on a worker thread: it blocks until WinRT is done.
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");
const winrt = @import("winrt.zig");

extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "shcore" fn CreateStreamOverRandomAccessStream(stream: com.Object, iid: *const com.GUID, out: *?com.Object) callconv(.winapi) com.HRESULT;

const IID_IStorageFileStatics = com.GUID.parse("5984c710-daf2-43c8-8bb4-a4d3eacfd03f");
const IID_IPdfDocumentStatics = com.GUID.parse("433a0b5f-c007-4788-90f2-08143d922599");
const IID_IPdfPageRenderOptions = com.GUID.parse("3c98056f-b7cf-4c29-9a04-52d90267f425");
const IID_IRandomAccessStream = com.GUID.parse("905a0fe1-bc53-11df-8c49-001e4fc686da");
const IID_IStream = com.GUID.parse("0000000c-0000-0000-c000-000000000046");

const f = winrt.first_method;
// IStorageFileStatics.GetFileFromPathAsync.
const storage_get_file_from_path = f + 0;
// IPdfDocumentStatics.LoadFromFileAsync.
const pdf_load_from_file = f + 0;
// IPdfDocument: GetPage 6, get_PageCount 7.
const doc_get_page = f + 0;
const doc_page_count = f + 1;
// IPdfPage: RenderWithOptionsToStreamAsync 7, get_Size 10.
const page_render_with_options = f + 1;
const page_size = f + 4;
// IPdfPageRenderOptions: put_DestinationWidth 9, put_DestinationHeight 11.
const opts_put_width = f + 3;
const opts_put_height = f + 5;
// IRandomAccessStream: get_Size 6.
const ras_size = f + 0;
// IStream: Read 3, Seek 5.
const stream_read = 3;
const stream_seek = 5;

const timeout_ms = 30_000;

pub const Page = struct {
    page_index: u32,
    page_count: u32,
    /// The page as PNG bytes, owned by the caller's allocator.
    png: []u8,
    width_pts: f32,
    height_pts: f32,
};

pub const Error = error{ Unsupported, CannotOpen, InvalidPdf, NoPages, RenderFailed, OutOfMemory };

/// Page `page_index` (clamped to the last) of the PDF at `path`, rendered
/// `clamp(width in points x 2, 600, max_width)` pixels wide.
pub fn renderPage(gpa: std.mem.Allocator, path: []const u8, page_index: u32, max_width: u32) Error!Page {
    if (builtin.os.tag != .windows) return error.Unsupported;
    if (!winrt.load()) return error.Unsupported;
    const hr = com.CoInitializeEx(null, 0x0); // multithreaded
    defer if (hr == 0 or hr == 1) CoUninitialize();
    const file = openFile(path) catch return error.CannotOpen;
    defer com.release(file);
    const doc = loadDocument(file) catch return error.InvalidPdf;
    defer com.release(doc);
    var count: u32 = 0;
    if (com.failed(com.call(doc, doc_page_count, .{&count}))) return error.InvalidPdf;
    if (count == 0) return error.NoPages;
    const index = @min(page_index, count - 1);
    var page: ?com.Object = null;
    if (com.failed(com.call(doc, doc_get_page, .{ index, &page })) or page == null) return error.RenderFailed;
    defer com.release(page);
    var size: extern struct { w: f32, h: f32 } = .{ .w = 612, .h = 792 };
    _ = com.call(page.?, page_size, .{&size});
    const limit = std.math.clamp(max_width, 480, 1800);
    const width: u32 = @intFromFloat(std.math.clamp(size.w * 2, 600, @as(f32, @floatFromInt(limit))));
    const height: u32 = @intFromFloat(@max(1, @round(@as(f32, @floatFromInt(width)) * size.h / @max(size.w, 1))));
    const png = render(gpa, page.?, width, height) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.RenderFailed;
    return .{ .page_index = index, .page_count = count, .png = png, .width_pts = size.w, .height_pts = size.h };
}

fn openFile(path: []const u8) !com.Object {
    const statics = try winrt.factory("Windows.Storage.StorageFile", &IID_IStorageFileStatics);
    defer com.release(statics);
    const h = try winrt.string(path);
    defer winrt.free(h);
    var op: ?com.Object = null;
    if (com.failed(com.call(statics, storage_get_file_from_path, .{ h, &op })) or op == null) return error.CannotOpen;
    defer com.release(op);
    try winrt.wait(op.?, timeout_ms);
    return winrt.resultObject(op.?);
}

fn loadDocument(file: com.Object) !com.Object {
    const statics = try winrt.factory("Windows.Data.Pdf.PdfDocument", &IID_IPdfDocumentStatics);
    defer com.release(statics);
    var op: ?com.Object = null;
    if (com.failed(com.call(statics, pdf_load_from_file, .{ file, &op })) or op == null) return error.InvalidPdf;
    defer com.release(op);
    try winrt.wait(op.?, timeout_ms);
    return winrt.resultObject(op.?);
}

fn render(gpa: std.mem.Allocator, page: com.Object, width: u32, height: u32) ![]u8 {
    const stream = try winrt.activate("Windows.Storage.Streams.InMemoryRandomAccessStream", &IID_IRandomAccessStream);
    defer com.release(stream);
    const opts = try winrt.activate("Windows.Data.Pdf.PdfPageRenderOptions", &IID_IPdfPageRenderOptions);
    defer com.release(opts);
    _ = com.call(opts, opts_put_width, .{width});
    _ = com.call(opts, opts_put_height, .{height});
    var op: ?com.Object = null;
    if (com.failed(com.call(page, page_render_with_options, .{ stream, opts, &op })) or op == null) return error.RenderFailed;
    defer com.release(op);
    try winrt.finishAction(op.?, timeout_ms);
    var len: u64 = 0;
    if (com.failed(com.call(stream, ras_size, .{&len})) or len == 0 or len > 256 << 20) return error.RenderFailed;
    var istream: ?com.Object = null;
    if (com.failed(CreateStreamOverRandomAccessStream(stream, &IID_IStream, &istream)) or istream == null) return error.RenderFailed;
    defer com.release(istream);
    var new_pos: u64 = 0;
    _ = com.call(istream.?, stream_seek, .{ @as(i64, 0), @as(u32, 0), &new_pos });
    const out = try gpa.alloc(u8, @intCast(len));
    errdefer gpa.free(out);
    var got: usize = 0;
    while (got < out.len) {
        var n: u32 = 0;
        const chunk: u32 = @intCast(@min(out.len - got, 1 << 20));
        if (com.failed(com.call(istream.?, stream_read, .{ out[got..].ptr, chunk, &n })) or n == 0) break;
        got += n;
    }
    if (got != out.len) return error.RenderFailed;
    return out;
}

test "PDF rendering is Windows only" {
    if (builtin.os.tag != .windows) {
        try std.testing.expectError(error.Unsupported, renderPage(std.testing.allocator, "x.pdf", 0, 800));
        return;
    }
    try std.testing.expectError(error.CannotOpen, renderPage(std.testing.allocator, "Z:\\definitely\\missing.pdf", 0, 800));
}
