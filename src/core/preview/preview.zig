//! core/preview: what a file looks like inside (VeloFiles' file-preview,
//! docs/port/backend-file-preview.md). Import only this file.
//!
//! - `inspect(gpa, io, path, opts)` decides the mode and fills a `Preview`
//!   (text/code/Markdown decoded to UTF-8 with its encoding, CSV/TSV/XLSX
//!   tables, pictures as BGRA, PDF page 1, 3D models, a video/audio
//!   poster, folder child counts). Paths `archive://<archive>|<inner>`
//!   inspect one archive entry.
//! - `Task` runs any of it on a core/jobs worker and hands the result to
//!   its owner on the main thread (views never block on files).
//! - Windows: pictures through WIC, PDF through Windows.Data.Pdf (WinRT),
//!   legacy code pages through MultiByteToWideChar, posters through the
//!   shell. Elsewhere: pure-Zig PNG/JPEG(baseline)/GIF/BMP/ICO decoders,
//!   PDF and posters unavailable (`binary` with a note), legacy text lossy.
const std = @import("std");
const types = @import("types.zig");
const inspect_mod = @import("inspect.zig");
const text = @import("text.zig");
const kinds = @import("kinds.zig");
const package = @import("package.zig");
const archive = @import("../archive/archive.zig");

pub const Mode = types.Mode;
pub const Encoding = types.Encoding;
pub const Table = types.Table;
pub const Image = types.Image;
pub const PdfPage = types.PdfPage;
pub const Model = types.Model;
pub const Triangle = types.Triangle;
pub const ThreeMfSummary = types.ThreeMfSummary;
pub const MarkdownImage = types.MarkdownImage;
pub const Preview = types.Preview;
pub const Options = types.Options;
pub const TextPreview = text.TextPreview;
pub const Task = @import("task.zig").Task;
pub const What = @import("task.zig").What;

/// Decides what `path` previews as and reads what it needs (blocking:
/// call on a worker, or use `Task`).
pub const inspect = inspect_mod.inspect;
/// One entry of an archive (`password` for encrypted ones). Password
/// errors come back as a `binary` preview whose `note` starts with
/// "ARCHIVE_PASSWORD_REQUIRED:" or "ARCHIVE_INVALID_PASSWORD:".
pub const inspectArchiveEntry = inspect_mod.inspectArchiveEntry;
/// VeloFiles' `readText`: the head of a file as text.
pub const readText = text.readText;
/// Splits `archive://<archive>|<inner>`.
pub const splitArchivePath = package.splitArchivePath;
/// The VeloFiles language id of an extension ("" for plain text).
pub const languageForExt = kinds.languageForExt;
pub const fileUrl = kinds.fileUrl;
pub const pathFromFileUrl = kinds.pathFromFileUrl;

/// VeloFiles' `canPreviewImage(".png")`.
pub fn canPreviewImage(extension: []const u8) bool {
    var buf: [16]u8 = undefined;
    const e = kinds.trimDot(extension);
    if (e.len > buf.len) return false;
    return kinds.isImage(std.ascii.lowerString(&buf, e));
}

/// Page `index` of a PDF (Windows): a preview holding `pdf` alone.
pub fn renderPdfPage(gpa: std.mem.Allocator, path: []const u8, index: u32, max_width: u32) !Preview {
    var p = Preview.init(gpa, .pdf);
    errdefer p.deinit();
    try inspect_mod.renderPdf(&p, gpa, path, index, max_width);
    return p;
}

/// VeloFiles' `inspect3mfSummary` (strings and thumbnail in `arena`).
pub fn summary3mf(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, path: []const u8) !ThreeMfSummary {
    var arch = archive.Archives.init(gpa, io);
    defer arch.deinit();
    return package.summary3mf(arena, &arch, path);
}

/// Helpers for tests of other areas: stored ZIP fixtures, model writers.
pub const testing = struct {
    pub const zip = @import("testzip.zig");
    pub const stl = @import("model/stl.zig");
    pub const gltf = @import("model/gltf.zig");
    pub const encodePng = @import("image/image.zig").encodePng;
    pub const Bitmap = @import("image/image.zig").Bitmap;
};

test {
    _ = types;
    _ = @import("encoding.zig");
    _ = kinds;
    _ = text;
    _ = @import("table.zig");
    _ = @import("xml.zig");
    _ = @import("xlsx.zig");
    _ = @import("zipmem.zig");
    _ = @import("markdown.zig");
    _ = @import("image/image.zig");
    _ = @import("model/model.zig");
    _ = @import("model/stl.zig");
    _ = @import("model/obj.zig");
    _ = @import("model/gltf.zig");
    _ = @import("model/threemf.zig");
    _ = package;
    _ = inspect_mod;
    _ = @import("task.zig");
    _ = @import("tests.zig");
    _ = @import("../../platform/win32/winrt.zig");
    _ = @import("../../platform/win32/pdf.zig");
    _ = @import("../../platform/win32/wic.zig");
}

test "canPreviewImage" {
    try std.testing.expect(canPreviewImage(".PNG"));
    try std.testing.expect(canPreviewImage("ico"));
    try std.testing.expect(!canPreviewImage(".svg"));
}
