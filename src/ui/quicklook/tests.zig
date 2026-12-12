//! Quick Look driven by ui.Tester over files in a temporary folder: text,
//! Markdown, CSV, a picture and an STL model in the modal, its keys and
//! buttons, and the details pane's preview. With MYEXPLORER_WIDGET_SHOTS
//! set to a folder, each view is written there as ql-<name>.png.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const fs = @import("../../core/fs/fs.zig");
const preview = @import("../../core/preview/preview.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const quicklook = @import("quicklook.zig");

const t = std.testing;

fn snap(tr: *ui.Tester, name: []const u8) !void {
    const dir = t.environ.getAlloc(t.allocator, "MYEXPLORER_WIDGET_SHOTS") catch return;
    defer t.allocator.free(dir);
    if (dir.len == 0) return;
    const path = try t.allocator.print("{s}/ql-{s}.png", .{ dir, name });
    defer t.allocator.free(path);
    try tr.screenshot(path);
}

const Files = struct {
    tmp: t.TmpDir,
    root: [:0]u8,
    paths: std.ArrayList([]u8) = .empty,

    fn init() !Files {
        var tmp = t.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator) };
    }

    fn deinit(f: *Files) void {
        for (f.paths.items) |p| t.allocator.free(p);
        f.paths.deinit(t.allocator);
        t.allocator.free(f.root);
        f.tmp.cleanup();
    }

    fn entry(f: *Files, name: []const u8, data: []const u8, kind: fs.FileKind) !fs.FileEntry {
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
        const path = try std.fs.path.join(t.allocator, &.{ f.root, name });
        try f.paths.append(t.allocator, path);
        const ext = std.fs.path.extension(name);
        return .{ .name = name, .path = path, .is_dir = false, .is_hidden = false, .size = data.len, .modified_ms = 1_765_000_000_000, .extension = if (ext.len > 0) ext[1..] else "", .kind = kind };
    }
};

const Harness = struct {
    look: theme.Active,
    s: quicklook.State,
    entry: fs.FileEntry,
    panel: bool = false,
    got: quicklook.Result = .{},

    fn init(e: fs.FileEntry, dark: bool) Harness {
        icons.install();
        return .{ .look = theme.build(.{ .preference = if (dark) .dark else .light }), .s = .init(t.allocator, t.io), .entry = e };
    }

    fn view(h: *Harness, c: *ui.Context) void {
        theme.apply(c, &h.look);
        _ = c.open(.{ .width = .fill, .height = .fill, .background = c.theme.background }, null);
        if (h.panel) {
            _ = c.open(.{ .width = .{ .px = 300 }, .padding = .all(16) }, null);
            quicklook.panel(c, &h.s, h.entry);
            c.end();
        }
        c.end();
        if (h.panel) return;
        const r = quicklook.view(c, &h.s, .{ .entry = h.entry });
        if (r.close) h.got.close = true;
        if (r.step != 0) h.got.step = r.step;
        if (r.open_external) h.got.open_external = true;
        if (r.open_with) h.got.open_with = true;
    }
};

fn open(tr: *ui.Tester, h: *Harness, dark: bool) !void {
    try tr.init(t.allocator, .init(h, Harness.view), .{ .width = 1000, .height = 720, .dark = dark });
    tr.settle(1);
}

test "code: header, line count, wrap toggle, keys" {
    var f = try Files.init();
    defer f.deinit();
    const e = try f.entry("main.zig", "const std = @import(\"std\");\n\npub fn main() void {\n    std.debug.print(\"hi\\n\", .{});\n}\n", .code);
    var h = Harness.init(e, false);
    defer h.s.deinit();
    defer theme.reset();
    var tr: ui.Tester = undefined;
    try open(&tr, &h, false);
    defer tr.deinit();
    try t.expect(tr.hasText("main.zig"));
    try t.expect(tr.hasText("ZIG File"));
    try t.expect(tr.hasText("5 lines"));
    try t.expect(tr.containsText("pub fn main"));
    try snap(&tr, "code");
    try tr.clickText("Wrap");
    try t.expect(h.s.wrap);
    tr.key(.right);
    try t.expectEqual(@as(i2, 1), h.got.step);
    tr.key(.left);
    try t.expectEqual(@as(i2, -1), h.got.step);
    try tr.clickText("Open with…");
    try t.expect(h.got.open_with);
    tr.key(.escape);
    tr.frame();
    try t.expect(h.got.close);
}

test "markdown with a local picture, dark" {
    var f = try Files.init();
    defer f.deinit();
    var b = try preview.testing.Bitmap.init(t.allocator, 32, 16);
    defer b.deinit(t.allocator);
    for (0..32 * 16) |i| @memcpy(b.rgba[i * 4 ..][0..4], &[4]u8{ 40, 120, 220, 255 });
    const png = try preview.testing.encodePng(t.allocator, b);
    defer t.allocator.free(png);
    _ = try f.entry("pic.png", png, .image);
    const e = try f.entry("README.md", "# Title\n\nSome **bold** text.\n\n![pic](pic.png)\n\n- one\n- two\n", .document);
    var h = Harness.init(e, true);
    defer h.s.deinit();
    defer theme.reset();
    var tr: ui.Tester = undefined;
    try open(&tr, &h, true);
    defer tr.deinit();
    try t.expect(tr.hasText("Title"));
    try t.expect(tr.containsText("bold"));
    try t.expectEqual(@as(usize, 1), h.s.result.?.md_images.len);
    try snap(&tr, "markdown");
}

test "csv table with Col N headers and summary" {
    var f = try Files.init();
    defer f.deinit();
    const e = try f.entry("data.csv", "name,,city\n\"Smith, J\",42,Oslo\nLee,7,\"New\nYork\"\n", .document);
    var h = Harness.init(e, false);
    defer h.s.deinit();
    defer theme.reset();
    var tr: ui.Tester = undefined;
    try open(&tr, &h, false);
    defer tr.deinit();
    try t.expect(tr.hasText("3 columns • 2 rows"));
    try t.expect(tr.hasText("Col 2"));
    try t.expect(tr.hasText("Smith, J"));
    try t.expect(tr.hasText("Oslo"));
    try t.expect(tr.hasText("New York"));
    try snap(&tr, "csv");
}

test "image: dimensions, zoom, open" {
    var f = try Files.init();
    defer f.deinit();
    var b = try preview.testing.Bitmap.init(t.allocator, 64, 48);
    defer b.deinit(t.allocator);
    for (0..48) |y| for (0..64) |x| {
        const v: [4]u8 = if ((x / 8 + y / 8) % 2 == 0) .{ 230, 80, 40, 255 } else .{ 250, 220, 90, 255 };
        @memcpy(b.rgba[(y * 64 + x) * 4 ..][0..4], &v);
    };
    const png = try preview.testing.encodePng(t.allocator, b);
    defer t.allocator.free(png);
    const e = try f.entry("tiles.png", png, .image);
    var h = Harness.init(e, false);
    defer h.s.deinit();
    defer theme.reset();
    var tr: ui.Tester = undefined;
    try open(&tr, &h, false);
    defer tr.deinit();
    try t.expect(tr.hasText("64 × 48 px"));
    try t.expect(tr.hasText("100%"));
    try snap(&tr, "image");
    const plus = tr.findText("100%").?;
    tr.click(plus.x + plus.w + 22, plus.y + plus.h / 2);
    tr.settle(0.5);
    try t.expect(h.s.zoom > 1);
    _ = tr.shortcut(.{ .key = ' ' });
    try t.expect(h.got.close);
    try tr.clickText("Open");
    try t.expect(h.got.open_external);
}

test "stl model: stats, presets, wireframe, drag orbits" {
    var f = try Files.init();
    defer f.deinit();
    const cube = preview.testing.stl.cube(10);
    const data = try preview.testing.stl.writeBinary(t.allocator, &cube);
    defer t.allocator.free(data);
    const e = try f.entry("cube.stl", data, .file);
    var h = Harness.init(e, false);
    defer h.s.deinit();
    defer theme.reset();
    var tr: ui.Tester = undefined;
    try open(&tr, &h, false);
    defer tr.deinit();
    try t.expect(tr.hasText("12 tris"));
    try t.expect(tr.hasText("Iso"));
    try t.expect(tr.hasText("Drag: Orbit • Right-drag: Pan • Scroll: Zoom"));
    try t.expect(h.s.model_px.len > 0);
    try snap(&tr, "stl");
    const yaw = h.s.camera.yaw;
    tr.drag(500, 400, 560, 380);
    tr.settle(0.2);
    try t.expect(h.s.camera.yaw != yaw);
    try tr.clickText("Top");
    try t.expect(h.s.camera.pitch > 1.5);
    try tr.clickText("Wireframe");
    try t.expect(h.s.wireframe);
    tr.settle(0.2);
    try snap(&tr, "stl-wire");
}

test "folder summary and details pane previews" {
    var f = try Files.init();
    defer f.deinit();
    const e = try f.entry("notes.txt", "first line\nsecond line\n", .document);
    var h = Harness.init(e, false);
    h.s.deinit();
    h.s = .initPanel(t.allocator, t.io);
    h.panel = true;
    defer h.s.deinit();
    defer theme.reset();
    var tr: ui.Tester = undefined;
    try open(&tr, &h, false);
    defer tr.deinit();
    try t.expect(tr.hasText("First 8 KB"));
    try t.expect(tr.containsText("second line"));
    try snap(&tr, "panel-text");
    const cube = preview.testing.stl.cube(4);
    const data = try preview.testing.stl.writeBinary(t.allocator, &cube);
    defer t.allocator.free(data);
    h.entry = try f.entry("small.stl", data, .file);
    tr.settle(0.5);
    try t.expect(tr.hasText("Geometry"));
    try t.expect(tr.hasText("12 tris • 36 verts"));
    try snap(&tr, "panel-stl");
    const bin = try f.entry("blob.bin", "\x00\x01\x02binary", .file);
    h.entry = bin;
    tr.settle(0.5);
    const p = h.s.ready() orelse return error.TestUnexpectedResult;
    try t.expectEqual(preview.Mode.binary, p.mode);
    // On Windows the shell's thumbnail (or the type's icon) is the poster,
    // shown in place of the note; elsewhere there is none.
    if (p.picture() == null) try t.expect(tr.hasText("Binary file — preview unavailable."));
}
