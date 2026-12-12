//! The details pane's preview of the chosen entry: a picture (images, PDF
//! first pages, posters), a small 3D view to orbit, the first 8 KB of text
//! (Markdown rendered),
//! a few rows of a table, or why there is none; then its dimensions or
//! geometry. Uses a `State.initPanel` state of its own.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const fs = @import("../../core/fs/fs.zig");
const preview = @import("../../core/preview/preview.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const State = @import("state.zig").State;
const pixels = @import("pixels.zig");
const model_view = @import("model_view.zig");

const box_height: f32 = 180;

pub fn panel(c: *ui.Context, s: *State, entry: fs.FileEntry) void {
    if (entry.is_dir) return;
    s.sync(entry);
    const th = c.theme;
    const area = pixels.lastSize(c, "ql-panel-box", .{ .w = 260, .h = box_height });
    _ = c.open(.{ .width = .fill, .gap = 8 }, "ql-panel");
    const tall = if (s.ready()) |p| p.mode == .code or p.mode == .text or p.mode == .markdown else false;
    _ = c.open(.{ .width = .fill, .height = .{ .px = if (tall) 220 else box_height }, .radius = theme.metrics(c).radius_lg, .border = th.border, .background = th.background, .clip = true, .align_items = .center, .justify = .center }, "ql-panel-box");
    content(c, s, area.w);
    c.end();
    if (s.ready()) |p| facts(c, p);
    c.end();
}

fn note(c: *ui.Context, str: []const u8) void {
    _ = c.open(.{ .padding = .all(12) }, null);
    ui.text(c, str, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted, .wrap = true });
    c.end();
}

fn content(c: *ui.Context, s: *State, w: f32) void {
    if (s.failure != null) return note(c, L.detailsPane.text(.binaryUnavailable));
    const p = s.ready() orelse return note(c, if (s.path != null and isModelPath(s.path.?)) L.detailsPane.text(.preview3dLoading) else L.detailsPane.text(.readingPreview));
    switch (p.mode) {
        .model3d => if (p.model) |*m| {
            model_view.viewport(c, s, m, @max(w - 2, 40), box_height - 2, true);
        } else note(c, L.detailsPane.text(.preview3dUnavailable)),
        .code, .text => text(c, p),
        .markdown => markdown(c, s, p),
        .table => table(c, p),
        else => if (picture(s, p)) |img| {
            const f = pixels.fit(c, img.width, img.height, w - 16, box_height - 16, 2 * c.scale);
            pixels.show(c, &s.picture, img, f[0], f[1], 4);
        } else if (p.mode == .directory) {} else {
            const fi = if (p.mode == .video) "film" else if (p.mode == .audio) "music" else "file";
            icons.icon(c, fi, .{ .size = 32, .tone = .muted });
            note(c, if (p.mode == .binary) L.detailsPane.text(.binaryUnavailable) else L.common.text(.preview));
        },
    }
}

fn isModelPath(path: []const u8) bool {
    const ext = std.fs.path.extension(path);
    const models = [_][]const u8{ ".stl", ".obj", ".glb", ".gltf", ".3mf" };
    for (models) |m| if (std.ascii.eqlIgnoreCase(ext, m)) return true;
    return false;
}

fn picture(s: *const State, p: *const preview.Preview) ?preview.Image {
    if (s.pdfPage()) |pg| return pg.image;
    return p.picture();
}

/// The first 8 KB, in the monospaced font, under its caption.
fn text(c: *ui.Context, p: *const preview.Preview) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(10), .gap = 6, .clip = true }, null);
    ui.text(c, L.detailsPane.text(.first8kb), .{ .size = theme.fontSize(c, 10), .weight = .semibold, .color = th.muted });
    const shown = p.content[0..@min(p.content.len, 8 * 1024)];
    ui.text(c, shown, .{ .size = theme.fontSize(c, 11), .mono = true, .wrap = true, .color = th.text });
    c.end();
}

/// Markdown rendered (as Quick Look does), small, clipped to the box.
fn markdown(c: *ui.Context, s: *State, p: *const preview.Preview) void {
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(10), .clip = true }, "ql-panel-md");
    var n = @min(p.content.len, 8 * 1024);
    while (n > 0 and n < p.content.len and (p.content[n] & 0xC0) == 0x80) n -= 1;
    const shown = p.content[0..n];
    _ = ui.markdown(c, shown, .{ .state = if (s.md) |*m| m else null, .size = theme.fontSize(c, 11) });
    c.end();
}

fn table(c: *ui.Context, p: *const preview.Preview) void {
    const t = p.table orelse return;
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(8), .clip = true }, null);
    const cols = @min(t.headers.len, 4);
    for (0..@min(t.rows.len + 1, 9)) |ri| {
        c.next_key_int = ri;
        const row = if (ri == 0) t.headers else t.rows[ri - 1];
        _ = c.open(.{ .direction = .row, .gap = 6 }, null);
        for (0..cols) |ci| {
            c.next_key_int = ci;
            common.fitText(c, if (ci < row.len) row[ci] else "", .{ .size = theme.fontSize(c, 11), .weight = if (ri == 0) .semibold else .regular, .color = if (ri == 0) th.text else th.muted }, 64);
        }
        c.end();
    }
    c.end();
}

fn fact(c: *ui.Context, label: []const u8, value: []const u8) void {
    _ = c.open(.{ .gap = 2, .width = .fill }, label);
    ui.text(c, label, .{ .size = theme.fontSize(c, 11), .color = c.theme.muted });
    ui.text(c, value, .{ .size = theme.fontSize(c, 12), .wrap = true });
    c.end();
}

fn facts(c: *ui.Context, p: *const preview.Preview) void {
    if (p.image) |im| fact(c, L.detailsPane.text(.dimensions), c.print("{d} × {d}", .{ im.source_width, im.source_height }));
    if (p.model) |m| fact(c, L.detailsPane.text(.geometry), L.detailsPane.t(c, .geometryValue, .{
        .tris = model_view.group(c, m.triangle_count),
        .verts = model_view.group(c, m.vertex_count),
    }));
}
