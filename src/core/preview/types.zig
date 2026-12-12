//! The preview types (VeloFiles' file-preview `types.rs`): what `inspect`
//! found in a file, owned by the preview's arena.
const std = @import("std");

/// How a file is shown (VeloFiles' `PreviewMode`).
pub const Mode = enum { image, video, audio, pdf, model3d, markdown, code, text, table, binary, directory };

/// The text encoding a file was read in.
pub const Encoding = enum {
    utf8,
    utf8_bom,
    utf16le,
    utf16be,
    gb18030,
    big5,
    shift_jis,
    /// Bytes that are none of the above, decoded lossily (invalid bytes -> U+FFFD).
    lossy,

    pub fn label(e: Encoding) []const u8 {
        return switch (e) {
            .utf8 => "UTF-8",
            .utf8_bom => "UTF-8 BOM",
            .utf16le => "UTF-16 LE",
            .utf16be => "UTF-16 BE",
            .gb18030 => "GB18030",
            .big5 => "Big5",
            .shift_jis => "Shift-JIS",
            .lossy => "UTF-8 (lossy)",
        };
    }
};

/// A CSV/TSV/XLSX sheet: at most `max_columns` columns, `max_rows` rows.
pub const Table = struct {
    headers: []const []const u8,
    rows: []const []const []const u8,
    /// Data rows in the source (without the header row).
    total_rows: u32,
    truncated: bool,

    pub const max_columns = 24;
    pub const max_rows = 200;
};

/// Pixels to show: premultiplied BGRA, `width` x `height` (scaled down to
/// at most `max_side` on a side); `source_*` is the picture's own size after
/// its EXIF orientation.
pub const Image = struct {
    width: u32,
    height: u32,
    bgra: []u8,
    source_width: u32,
    source_height: u32,

    pub const max_side = 1024;
};

/// A rendered PDF page.
pub const PdfPage = struct {
    page_index: u32,
    page_count: u32,
    image: Image,
};

/// One triangle's corners, Y-up, centered at (0, y, 0), in model units,
/// and its colour (RGB 0..255).
pub const Vertex = [3]f32;
pub const Triangle = struct { a: Vertex, b: Vertex, c: Vertex, rgb: [3]u8 };

/// A 3D model ready to draw (VeloFiles' `Model3dPreview`, with triangles
/// instead of `meshBase64`).
pub const Model = struct {
    format: []const u8,
    triangle_count: u32,
    vertex_count: u32,
    object_count: u32,
    size: [3]f64,
    height_yup: f64,
    unit: []const u8,
    generator: []const u8,
    /// Encoded PNG bytes of an embedded thumbnail (3MF), or empty.
    thumbnail_png: []const u8 = "",
    decimated: bool,
    /// Centered (bounding box center at the origin), Y-up.
    triangles: []const Triangle,
    radius: f64,
};

/// A .3mf package at a glance (VeloFiles' `ThreeMfSummary`).
pub const ThreeMfSummary = struct {
    title: []const u8 = "",
    designer: []const u8 = "",
    application: []const u8 = "",
    /// Encoded PNG bytes of the embedded thumbnail, or empty.
    thumbnail_png: []const u8 = "",
    model_count: u32 = 0,
    gcode_count: u32 = 0,
    image_count: u32 = 0,
    total_entries: u32 = 0,
    total_uncompressed_bytes: u64 = 0,
    has_models_dir: bool = false,
    has_metadata_dir: bool = false,
};

/// A local picture a Markdown document shows: its destination as written
/// (rewritten to a `file:///` URL) and the picture as PNG bytes.
pub const MarkdownImage = struct { url: []const u8, png: []const u8 };

/// What `inspect` found. Everything lives in `arena`; `deinit` frees it.
pub const Preview = struct {
    arena: std.heap.ArenaAllocator,
    mode: Mode,
    path: []const u8 = "",
    /// Text, code and Markdown: the text as UTF-8.
    content: []const u8 = "",
    encoding: Encoding = .utf8,
    truncated: bool = false,
    total_bytes: u64 = 0,
    line_count: u32 = 0,
    /// VeloFiles' language id (`rust`, `typescript`, ...), "" for none.
    language: []const u8 = "",
    child_count: u32 = 0,
    table: ?Table = null,
    image: ?Image = null,
    pdf: ?PdfPage = null,
    model: ?Model = null,
    /// Video/audio (and binaries with one): the shell's thumbnail.
    poster: ?Image = null,
    three_mf: ?ThreeMfSummary = null,
    md_images: []const MarkdownImage = &.{},
    /// Why a richer mode failed (shown under a binary card), or "".
    note: []const u8 = "",

    pub fn init(gpa: std.mem.Allocator, mode: Mode) Preview {
        return .{ .arena = .init(gpa), .mode = mode };
    }

    pub fn allocator(p: *Preview) std.mem.Allocator {
        return p.arena.allocator();
    }

    pub fn deinit(p: *Preview) void {
        p.arena.deinit();
        p.* = undefined;
    }

    /// The picture the preview shows first, if any.
    pub fn picture(p: *const Preview) ?Image {
        if (p.image) |i| return i;
        if (p.pdf) |pg| return pg.image;
        return p.poster;
    }
};

/// Options of `inspect`.
pub const Options = struct {
    /// Text read at most (VeloFiles clamps to 256..262144; Quick Look asks 512 KB).
    max_text_bytes: usize = 512 * 1024,
    /// Render page 0 of PDFs at this width.
    pdf_width: u32 = 1200,
    /// Decode pictures (false: the panel may only want facts).
    decode_images: bool = true,
    /// Ask the shell for a poster of videos and audio.
    posters: bool = true,
};

test "a preview owns its memory" {
    var p = Preview.init(std.testing.allocator, .text);
    defer p.deinit();
    p.content = try p.allocator().dupe(u8, "hello");
    try std.testing.expectEqualStrings("hello", p.content);
    try std.testing.expect(p.picture() == null);
}
