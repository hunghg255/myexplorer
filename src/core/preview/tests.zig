//! `inspect` over files made in a temp folder: every mode it decides.
const std = @import("std");
const builtin = @import("builtin");
const preview = @import("preview.zig");
const zip = @import("testzip.zig");
const stl = @import("model/stl.zig");
const gltf = @import("model/gltf.zig");
const img = @import("image/image.zig");

const t = std.testing;

const Tmp = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn init() !Tmp {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator) };
    }

    fn deinit(x: *Tmp) void {
        t.allocator.free(x.root);
        x.tmp.cleanup();
    }

    /// Writes `data` to `name` and returns its absolute path (freed by the caller).
    fn file(x: *Tmp, name: []const u8, data: []const u8) ![]u8 {
        if (std.mem.findScalarLast(u8, name, '/')) |i| try x.tmp.dir.createDirPath(t.io, name[0..i]);
        try x.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
        return std.fs.path.join(t.allocator, &.{ x.root, name });
    }

    fn inspect(x: *Tmp, name: []const u8, data: []const u8) !preview.Preview {
        const p = try x.file(name, data);
        defer t.allocator.free(p);
        return preview.inspect(t.allocator, t.io, p, .{});
    }
};

pub fn pngOf(w: u32, h: u32, rgba: [4]u8) ![]u8 {
    var b = try img.Bitmap.init(t.allocator, w, h);
    defer b.deinit(t.allocator);
    var i: usize = 0;
    while (i < b.rgba.len) : (i += 4) @memcpy(b.rgba[i..][0..4], &rgba);
    return img.encodePng(t.allocator, b);
}

test "text, code, UTF-16 and binary files" {
    var x = try Tmp.init();
    defer x.deinit();
    var p = try x.inspect("notes.txt", "one\ntwo\n");
    try t.expectEqual(preview.Mode.text, p.mode);
    try t.expectEqual(@as(u32, 2), p.line_count);
    p.deinit();
    p = try x.inspect("main.rs", "fn main() {}\n");
    try t.expectEqual(preview.Mode.code, p.mode);
    try t.expectEqualStrings("rust", p.language);
    p.deinit();
    p = try x.inspect("wide.txt", "\xFF\xFEh\x00i\x00");
    try t.expectEqual(preview.Mode.text, p.mode);
    try t.expectEqualStrings("hi", p.content);
    try t.expectEqual(preview.Encoding.utf16le, p.encoding);
    p.deinit();
    p = try x.inspect("blob.dat", "ab\x00cd");
    try t.expectEqual(preview.Mode.binary, p.mode);
    p.deinit();
    p = try x.inspect("setup.exe", "MZ");
    try t.expectEqual(preview.Mode.binary, p.mode);
    p.deinit();
}

test "large text is truncated at the limit" {
    var x = try Tmp.init();
    defer x.deinit();
    const big = try t.allocator.alloc(u8, 4000);
    defer t.allocator.free(big);
    @memset(big, 'a');
    for (0..40) |i| big[i * 100] = '\n';
    const path = try x.file("big.log", big);
    defer t.allocator.free(path);
    var p = try preview.inspect(t.allocator, t.io, path, .{ .max_text_bytes = 1000 });
    defer p.deinit();
    try t.expect(p.truncated);
    try t.expectEqual(@as(usize, 1000), p.content.len);
    try t.expectEqual(@as(u64, 4000), p.total_bytes);
}

test "markdown with a local picture, CSV with semicolons" {
    var x = try Tmp.init();
    defer x.deinit();
    const png = try pngOf(4, 4, .{ 255, 0, 0, 255 });
    defer t.allocator.free(png);
    t.allocator.free(try x.file("img/dot.png", png));
    var p = try x.inspect("README.md", "# Title\n\n![dot](img/dot.png)\n");
    defer p.deinit();
    try t.expectEqual(preview.Mode.markdown, p.mode);
    try t.expectEqual(@as(usize, 1), p.md_images.len);
    try t.expect(std.mem.startsWith(u8, p.md_images[0].url, "file:///"));
    try t.expect(std.mem.find(u8, p.content, p.md_images[0].url) != null);
    try t.expect(std.mem.startsWith(u8, p.md_images[0].png, "\x89PNG"));
    var c = try x.inspect("data.csv", "a;b\n1;2\n3;4\n");
    defer c.deinit();
    try t.expectEqual(preview.Mode.table, c.mode);
    try t.expectEqual(@as(u32, 2), c.table.?.total_rows);
    try t.expectEqualStrings("b", c.table.?.headers[1]);
}

test "pictures decode with their size; folders count children" {
    var x = try Tmp.init();
    defer x.deinit();
    const png = try pngOf(30, 10, .{ 0, 0, 255, 255 });
    defer t.allocator.free(png);
    var p = try x.inspect("blue.png", png);
    defer p.deinit();
    try t.expectEqual(preview.Mode.image, p.mode);
    try t.expectEqual(@as(u32, 30), p.image.?.source_width);
    try t.expectEqual(@as(u8, 255), p.image.?.bgra[0]); // B
    var bad = try x.inspect("broken.jpg", "not a jpeg");
    defer bad.deinit();
    try t.expectEqual(preview.Mode.binary, bad.mode);
    try t.expect(bad.note.len > 0);
    var d = try preview.inspect(t.allocator, t.io, x.root, .{});
    defer d.deinit();
    try t.expectEqual(preview.Mode.directory, d.mode);
    try t.expectEqual(@as(u32, 2), d.child_count);
}

test "3D models: STL, GLB, OBJ" {
    var x = try Tmp.init();
    defer x.deinit();
    const cube = stl.cube(10);
    const bin = try stl.writeBinary(t.allocator, &cube);
    defer t.allocator.free(bin);
    var p = try x.inspect("cube.stl", bin);
    defer p.deinit();
    try t.expectEqual(preview.Mode.model3d, p.mode);
    const m = p.model.?;
    try t.expectEqualStrings("STL", m.format);
    try t.expectEqual(@as(u32, 12), m.triangle_count);
    try t.expectEqual(@as(f64, 10), m.size[2]);
    try t.expect(!m.decimated);
    const glb = try gltf.writeGlb(t.allocator, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }, &.{ 0, 1, 2 }, "");
    defer t.allocator.free(glb);
    var g = try x.inspect("tri.glb", glb);
    defer g.deinit();
    try t.expectEqualStrings("GLB", g.model.?.format);
    t.allocator.free(try x.file("m.mtl", "newmtl blue\nKd 0 0 1\n"));
    var o = try x.inspect("tri.obj", "mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl blue\nf 1 2 3\n");
    defer o.deinit();
    try t.expectEqual([3]u8{ 0, 0, 255 }, o.model.?.triangles[0].rgb);
    var bad = try x.inspect("bad.stl", "solid nope, nothing");
    defer bad.deinit();
    try t.expectEqual(preview.Mode.binary, bad.mode);
}

const model_xml =
    \\<?xml version="1.0"?><model unit="millimeter"><metadata name="Title">Cube</metadata><metadata name="Designer">Ann</metadata>
    \\<metadata name="Application">PrusaSlicer-2.7</metadata><resources><object id="1"><mesh><vertices>
    \\<vertex x="0" y="0" z="0"/><vertex x="20" y="0" z="0"/><vertex x="0" y="20" z="0"/><vertex x="0" y="0" z="20"/></vertices>
    \\<triangles><triangle v1="0" v2="2" v3="1"/><triangle v1="0" v2="1" v3="3"/><triangle v1="0" v2="3" v3="2"/><triangle v1="1" v2="2" v3="3"/></triangles>
    \\</mesh></object></resources><build><item objectid="1"/></build></model>
;

test "3MF: mesh, summary, thumbnail" {
    var x = try Tmp.init();
    defer x.deinit();
    const thumb = try pngOf(8, 8, .{ 0, 255, 0, 255 });
    defer t.allocator.free(thumb);
    const pkg = try zip.build(t.allocator, &.{
        .{ .name = "_rels/.rels", .data = "<Relationships><Relationship Target=\"/3D/3dmodel.model\" Id=\"rel0\" Type=\"http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel\"/></Relationships>" },
        .{ .name = "3D/3dmodel.model", .data = model_xml },
        .{ .name = "Metadata/thumbnail.png", .data = thumb },
        .{ .name = "Metadata/plate_1.gcode", .data = "G1 X0\n" },
    });
    defer t.allocator.free(pkg);
    var p = try x.inspect("tetra.3mf", pkg);
    defer p.deinit();
    try t.expectEqual(preview.Mode.model3d, p.mode);
    try t.expectEqual(@as(u32, 4), p.model.?.triangle_count);
    try t.expectEqualStrings("PrusaSlicer-2.7", p.model.?.generator);
    try t.expect(std.mem.startsWith(u8, p.model.?.thumbnail_png, "\x89PNG"));
    const s = p.three_mf.?;
    try t.expectEqualStrings("Cube", s.title);
    try t.expectEqualStrings("Ann", s.designer);
    try t.expectEqual(@as(u32, 1), s.model_count);
    try t.expectEqual(@as(u32, 1), s.gcode_count);
    try t.expectEqual(@as(u32, 1), s.image_count);
    try t.expect(s.has_models_dir and s.has_metadata_dir);
    // An entry of the package, by archive path.
    const ap = try std.mem.concat(t.allocator, u8, &.{ "archive://", x.root, std.fs.path.sep_str, "tetra.3mf|3D/3dmodel.model" });
    defer t.allocator.free(ap);
    var e = try preview.inspect(t.allocator, t.io, ap, .{});
    defer e.deinit();
    try t.expectEqual(preview.Mode.code, e.mode);
    try t.expectEqualStrings("xml", e.language);
    const ip = try std.mem.concat(t.allocator, u8, &.{ "archive://", x.root, std.fs.path.sep_str, "tetra.3mf|Metadata/thumbnail.png" });
    defer t.allocator.free(ip);
    var ie = try preview.inspect(t.allocator, t.io, ip, .{});
    defer ie.deinit();
    try t.expectEqual(preview.Mode.image, ie.mode);
    const dp = try std.mem.concat(t.allocator, u8, &.{ "archive://", x.root, std.fs.path.sep_str, "tetra.3mf|Metadata" });
    defer t.allocator.free(dp);
    var de = try preview.inspect(t.allocator, t.io, dp, .{});
    defer de.deinit();
    try t.expectEqual(preview.Mode.directory, de.mode);
    try t.expectEqual(@as(u32, 2), de.child_count);
}

test "XLSX: the first sheet" {
    var x = try Tmp.init();
    defer x.deinit();
    const book = try zip.build(t.allocator, &.{
        .{ .name = "xl/workbook.xml", .data = "<workbook><sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"rId3\"/></sheets></workbook>" },
        .{ .name = "xl/_rels/workbook.xml.rels", .data = "<Relationships><Relationship Id=\"rId3\" Target=\"worksheets/data.xml\"/></Relationships>" },
        .{ .name = "xl/sharedStrings.xml", .data = "<sst><si><t>Fruit</t></si><si><t>Kiwi</t></si></sst>" },
        .{ .name = "xl/worksheets/data.xml", .data = "<worksheet><sheetData><row><c r=\"A1\" t=\"s\"><v>0</v></c><c r=\"B1\" t=\"inlineStr\"><is><t>Count</t></is></c></row><row><c r=\"A2\" t=\"s\"><v>1</v></c><c r=\"B2\"><v>7</v></c></row></sheetData></worksheet>" },
    });
    defer t.allocator.free(book);
    var p = try x.inspect("book.xlsx", book);
    defer p.deinit();
    try t.expectEqual(preview.Mode.table, p.mode);
    try t.expectEqualStrings("Count", p.table.?.headers[1]);
    try t.expectEqualStrings("Kiwi", p.table.?.rows[0][0]);
    try t.expectEqualStrings("7", p.table.?.rows[0][1]);
}

test "PDF without Windows is a binary card with a note" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var x = try Tmp.init();
    defer x.deinit();
    var p = try x.inspect("doc.pdf", "%PDF-1.4\n");
    defer p.deinit();
    try t.expectEqual(preview.Mode.binary, p.mode);
    try t.expectEqualStrings("Unsupported", p.note);
    var v = try x.inspect("clip.mp4", "....");
    defer v.deinit();
    try t.expectEqual(preview.Mode.video, v.mode);
    try t.expect(v.poster == null);
}
