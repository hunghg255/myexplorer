//! What a file previews as (VeloFiles' `inspect.rs` decision order):
//! folder, picture, video/audio (a poster), PDF (page 1), 3D model,
//! table (CSV/TSV/XLSX), known binary, then text: Markdown, code, text.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const kinds = @import("kinds.zig");
const text = @import("text.zig");
const table = @import("table.zig");
const xlsx = @import("xlsx.zig");
const zipmem = @import("zipmem.zig");
const markdown = @import("markdown.zig");
const image = @import("image/image.zig");
const models = @import("models.zig");
const package = @import("package.zig");
const archive = @import("../archive/archive.zig");
const shell = @import("../shell/shell.zig");
const pdf = @import("../../platform/win32/pdf.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Preview = types.Preview;

/// Files larger than this are not read whole (pictures, models).
pub const max_whole_file = 256 << 20;
/// Markdown pictures loaded at most.
const max_md_images = 16;

pub fn inspect(gpa: Allocator, io: Io, path: []const u8, opts: types.Options) !Preview {
    if (package.splitArchivePath(path)) |ap| return inspectArchiveEntry(gpa, io, ap.archive, ap.inner, null, opts);
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return error.CannotInspect;
    if (st.kind == .directory) {
        var p = Preview.init(gpa, .directory);
        p.path = try p.allocator().dupe(u8, path);
        p.child_count = countChildren(io, path);
        return p;
    }
    var eb: [16]u8 = undefined;
    const ext = kinds.extOf(&eb, path);
    var p = Preview.init(gpa, .binary);
    errdefer p.deinit();
    const a = p.allocator();
    p.path = try a.dupe(u8, path);
    p.total_bytes = st.size;
    if (kinds.isImage(ext)) {
        p.mode = .image;
        if (opts.decode_images) picture(&p, gpa, io, path) catch |e| {
            p.mode = .binary;
            p.note = @errorName(e);
        };
        return p;
    }
    if (kinds.isVideo(ext) or kinds.isAudio(ext)) {
        p.mode = if (kinds.isVideo(ext)) .video else .audio;
        if (opts.posters) poster(&p, gpa, path);
        return p;
    }
    if (std.mem.eql(u8, ext, "pdf")) {
        renderPdf(&p, gpa, path, 0, opts.pdf_width) catch |e| {
            p.mode = .binary;
            p.note = @errorName(e);
        };
        return p;
    }
    if (kinds.isModel(ext)) {
        p.model = models.load(a, gpa, io, path, ext) catch |e| {
            p.note = @errorName(e);
            return p;
        };
        p.mode = .model3d;
        if (std.mem.eql(u8, ext, "3mf")) {
            var arch = archive.Archives.init(gpa, io);
            defer arch.deinit();
            p.three_mf = package.summary3mf(a, &arch, path) catch null;
        }
        return p;
    }
    if (std.mem.eql(u8, ext, "xlsx")) {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20)) catch |e| {
            p.note = @errorName(e);
            return p;
        };
        defer gpa.free(bytes);
        workbook(&p, bytes);
        return p;
    }
    if (kinds.isKnownBinary(ext)) {
        if (opts.posters) poster(&p, gpa, path);
        return p;
    }
    const head = try text.readHead(gpa, io, path, std.math.clamp(opts.max_text_bytes, 256, 4 << 20));
    defer gpa.free(head.bytes);
    try fromText(&p, gpa, io, head.bytes, head.total, head.truncated, ext, path);
    return p;
}

/// Text, code, Markdown or a table from bytes read (a file's head or an archive entry).
fn fromText(p: *Preview, gpa: Allocator, io: Io, raw: []const u8, total: u64, truncated: bool, ext: []const u8, path: ?[]const u8) !void {
    const a = p.allocator();
    const tp = try text.fromBytes(a, raw, total, truncated);
    p.total_bytes = total;
    if (tp.is_binary) {
        p.mode = .binary;
        return;
    }
    p.encoding = tp.encoding;
    p.truncated = tp.truncated;
    p.line_count = tp.line_count;
    if (std.mem.eql(u8, ext, "csv") or std.mem.eql(u8, ext, "tsv")) {
        const delim = table.sniffDelimiter(tp.content, if (std.mem.eql(u8, ext, "tsv")) '\t' else ',');
        p.table = try table.parseDelimited(a, tp.content, delim, types.Table.max_rows);
        p.truncated = tp.truncated or p.table.?.truncated;
        p.mode = .table;
        return;
    }
    if (kinds.isMarkdown(ext)) {
        p.mode = .markdown;
        p.language = "markdown";
        p.content = tp.content;
        if (path) |md_path| {
            const r = try markdown.resolveImages(a, io, tp.content, md_path);
            p.content = r.text;
            p.md_images = try loadMdImages(a, gpa, io, r.images);
        }
        return;
    }
    p.content = tp.content;
    p.language = kinds.languageForExt(ext);
    p.mode = if (p.language.len > 0) .code else .text;
}

fn loadMdImages(arena: Allocator, gpa: Allocator, io: Io, locals: []const markdown.Local) ![]const types.MarkdownImage {
    var out: std.ArrayList(types.MarkdownImage) = .empty;
    for (locals[0..@min(locals.len, max_md_images)]) |l| {
        const bytes = Io.Dir.cwd().readFileAlloc(io, l.path, gpa, .limited(32 << 20)) catch continue;
        defer gpa.free(bytes);
        const png_bytes = image.toPng(gpa, bytes, 800) catch continue;
        defer gpa.free(png_bytes);
        try out.append(arena, .{ .url = l.url, .png = try arena.dupe(u8, png_bytes) });
    }
    return out.items;
}

fn countChildren(io: Io, path: []const u8) u32 {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var it = dir.iterate();
    var n: u32 = 0;
    while (it.next(io) catch null) |_| n +|= 1;
    return n;
}

fn picture(p: *Preview, gpa: Allocator, io: Io, path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_whole_file));
    defer gpa.free(bytes);
    p.image = try image.decode(p.allocator(), gpa, bytes, types.Image.max_side);
}

/// The shell's thumbnail as a poster (Windows; nothing elsewhere).
fn poster(p: *Preview, gpa: Allocator, path: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const img = (shell.thumbnail(arena.allocator(), path, 512, false) catch return) orelse return;
    p.poster = image.fromRgba(p.allocator(), gpa, img.width, img.height, img.rgba, types.Image.max_side) catch null;
}

/// Page `index` of a PDF into `p.pdf` (mode `.pdf`).
pub fn renderPdf(p: *Preview, gpa: Allocator, path: []const u8, index: u32, width: u32) !void {
    const page = try pdf.renderPage(gpa, path, index, width);
    defer gpa.free(page.png);
    const img = try image.decode(p.allocator(), gpa, page.png, 2048);
    p.pdf = .{ .page_index = page.page_index, .page_count = page.page_count, .image = img };
    p.mode = .pdf;
}

/// VeloFiles' `inspectArchiveEntry`: one entry of an archive.
pub fn inspectArchiveEntry(gpa: Allocator, io: Io, archive_path: []const u8, inner: []const u8, password: ?[]const u8, opts: types.Options) !Preview {
    var p = Preview.init(gpa, .binary);
    errdefer p.deinit();
    const a = p.allocator();
    p.path = try std.mem.concat(a, u8, &.{ "archive://", archive_path, "|", inner });
    var arch = archive.Archives.init(gpa, io);
    defer arch.deinit();
    var eb: [16]u8 = undefined;
    const ext = kinds.extOf(&eb, inner);
    const whole = kinds.isImage(ext) or kinds.isModel(ext) or std.mem.eql(u8, ext, "xlsx");
    const limit: usize = if (whole) 64 << 20 else std.math.clamp(opts.max_text_bytes, 256, 4 << 20);
    const e = arch.readEntry(archive_path, inner, limit + 1, password) catch |err| {
        p.note = switch (err) {
            error.PasswordRequired => "ARCHIVE_PASSWORD_REQUIRED:",
            error.InvalidPassword => "ARCHIVE_INVALID_PASSWORD:",
            else => @errorName(err),
        };
        return p;
    };
    defer gpa.free(e.data);
    if (e.is_dir) {
        p.mode = .directory;
        var l = arch.listArchiveDir(archive_path, inner, password) catch return p;
        defer l.deinit();
        p.child_count = @intCast(l.entries.len);
        return p;
    }
    p.total_bytes = e.total_size;
    const data = e.data[0..@min(e.data.len, limit)];
    const truncated = e.data.len > limit or e.total_size > data.len;
    if (kinds.isImage(ext)) {
        p.image = image.decode(a, gpa, data, types.Image.max_side) catch |err| {
            p.note = @errorName(err);
            return p;
        };
        p.mode = .image;
        return p;
    }
    if (kinds.isModel(ext) and !std.mem.eql(u8, ext, "3mf") and !truncated) {
        p.model = models.fromBytes(a, gpa, data, ext) catch |err| {
            p.note = @errorName(err);
            return p;
        };
        p.mode = .model3d;
        return p;
    }
    if (std.mem.eql(u8, ext, "xlsx") and !truncated) {
        workbook(&p, data);
        return p;
    }
    if (std.mem.eql(u8, ext, "xlsx") and !truncated) {
        workbook(&p, data);
        return p;
    }
    if (kinds.isVideo(ext) or kinds.isAudio(ext)) {
        p.mode = if (kinds.isVideo(ext)) .video else .audio;
        return p;
    }
    if (kinds.isKnownBinary(ext)) return p;
    // `.model`, `.rels` and `.config` parts of 3MF packages read as XML/JSON/INI.
    const lang_ext = if (std.mem.eql(u8, ext, "config")) configLanguage(data) else ext;
    try fromText(&p, gpa, io, data, e.total_size, truncated, lang_ext, null);
    return p;
}

/// The first sheet of the XLSX workbook in `bytes`, as a table.
fn workbook(p: *Preview, bytes: []const u8) void {
    var z = zipmem.Zip.init(bytes) catch |e| {
        p.note = @errorName(e);
        return;
    };
    p.table = xlsx.firstSheet(p.allocator(), z.parts(), types.Table.max_rows) catch |e| {
        p.note = @errorName(e);
        return;
    };
    p.mode = .table;
    p.truncated = p.table.?.truncated;
}

fn configLanguage(data: []const u8) []const u8 {
    const s = std.mem.trimStart(u8, data[0..@min(data.len, 256)], " \t\r\n\xEF\xBB\xBF");
    if (s.len > 0 and (s[0] == '{' or s[0] == '[')) {
        return if (s[0] == '{' or (s.len > 1 and (s[1] == '"' or s[1] == '{' or s[1] == '\n'))) "json" else "ini";
    }
    if (s.len > 0 and s[0] == '<') return "xml";
    return "ini";
}

test "config files sniff their language" {
    try std.testing.expectEqualStrings("json", configLanguage("  {\"a\":1}"));
    try std.testing.expectEqualStrings("xml", configLanguage("<?xml?><config/>"));
    try std.testing.expectEqualStrings("ini", configLanguage("[section]\nk=v"));
    _ = builtin;
}
