//! Quick Look's bodies for pictures: an image fitted to the body with zoom
//! (buttons, Ctrl+wheel), PDF pages with Prev/Next, and videos and audio:
//! their poster (the shell's thumbnail) and "Open externally". WAV, Ogg
//! and MP3 audio also plays inline (`audio_player`); myzig has no video
//! decoder, so videos say so and open externally.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const fs = @import("../../core/fs/fs.zig");
const preview = @import("../../core/preview/preview.zig");
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const State = @import("state.zig").State;
const pixels = @import("pixels.zig");
const bodies = @import("bodies.zig");
const audio_player = @import("audio_player.zig");

const zoom_steps = [_]f32{ 0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4, 6, 8 };

fn zoomStep(z: f32, up: bool) f32 {
    if (up) {
        for (zoom_steps) |s| if (s > z + 0.01) return s;
        return zoom_steps[zoom_steps.len - 1];
    }
    var i = zoom_steps.len;
    while (i > 0) {
        i -= 1;
        if (zoom_steps[i] < z - 0.01) return zoom_steps[i];
    }
    return zoom_steps[0];
}

/// The picture fitted to the body (zoom 1), larger or smaller by the zoom;
/// the body scrolls when it is larger than the body.
pub fn image(c: *ui.Context, s: *State, p: *const preview.Preview) void {
    const img = p.image orelse return bodies.loading(c, L.quickLook.text(.loading));
    const th = c.theme;
    const area = pixels.lastSize(c, "ql-image-area", .{ .w = 600, .h = 400 });
    const box = c.open(.{ .width = .fill, .height = .fill, .grow = 1, .scroll = true }, "ql-image-area");
    const it = c.interact(box, .{});
    if (it.hovered and c.input.ctrl and c.input.scroll.y != 0) {
        s.zoom = zoomStep(s.zoom, c.input.scroll.y > 0);
        c.input.scroll = .{};
    }
    // Fitted at zoom 1, never above twice its pixels.
    const fitted = pixels.fit(c, img.width, img.height, area.w - 32, area.h - 32, 2 * c.scale);
    const w = fitted[0] * s.zoom;
    const h = fitted[1] * s.zoom;
    const wide = w + 32 > area.w;
    _ = c.open(.{ .direction = .row, .scroll = wide, .width = .fill, .min_height = area.h, .align_items = .center, .justify = if (wide) .start else .center, .padding = .all(16) }, "ql-image-row");
    pixels.show(c, &s.picture, img, w, h, 2);
    c.end();
    c.end();
    // Zoom controls, over the bottom right corner.
    _ = c.open(.{ .absolute = true, .offset = .{ .x = area.w - 128, .y = area.h - 44 }, .direction = .row, .gap = 2, .padding = .all(3), .radius = 8, .background = th.surface, .border = th.border, .align_items = .center }, "ql-zoom");
    if (common.iconButton(c, "minus", .{ .size = 26, .label = L.quickLook.text(.zoomOut), .key = "zoom-out" }).clicked) s.zoom = zoomStep(s.zoom, false);
    _ = c.open(.{ .width = .{ .px = 44 }, .align_items = .center }, null);
    ui.text(c, c.print("{d}%", .{@as(u32, @intFromFloat(@round(s.zoom * 100)))}), .{ .size = theme.fontSize(c, 11), .color = th.muted });
    c.end();
    if (common.iconButton(c, "plus", .{ .size = 26, .label = L.quickLook.text(.zoomIn), .key = "zoom-in" }).clicked) s.zoom = zoomStep(s.zoom, true);
    c.end();
}

/// A PDF page fitted to the body's width, under Prev, "Page x of y" and Next.
pub fn pdf(c: *ui.Context, s: *State) void {
    const th = c.theme;
    const pg = s.pdfPage() orelse return bodies.loading(c, L.quickLook.text(.loading));
    const sz = theme.fontSize(c, 12);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 36 }, .align_items = .center, .justify = .center, .gap = 10, .background = th.surface }, "ql-pdf-bar");
    if (ui.button(c, L.quickLook.text(.pdfPrev), .{ .size = sz, .icon = "chevron-left", .disabled = s.page == 0, .variant = .ghost }).clicked and s.page > 0) s.goToPage(s.page - 1);
    ui.text(c, if (s.page_loading)
        L.quickLook.t(c, .pdfRendering, .{ .page = c.print("{d}", .{s.page + 1}) })
    else
        L.quickLook.t(c, .pdfPageOf, .{ .current = c.print("{d}", .{s.page + 1}), .total = c.print("{d}", .{pg.page_count}) }), .{ .size = sz, .color = th.muted });
    if (ui.button(c, L.quickLook.text(.pdfNext), .{ .size = sz, .icon = "chevron-right", .disabled = s.page + 1 >= pg.page_count, .variant = .ghost }).clicked and s.page + 1 < pg.page_count) s.goToPage(s.page + 1);
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    const area = pixels.lastSize(c, "ql-pdf-page", .{ .w = 600, .h = 400 });
    _ = c.open(.{ .width = .fill, .height = .fill, .grow = 1, .scroll = true, .align_items = .center, .padding = .all(16), .background = th.background }, "ql-pdf-page");
    const fitted = pixels.fit(c, pg.image.width, pg.image.height, area.w - 48, 1e6, 2 * c.scale);
    _ = c.open(.{ .shadow = .{ .color = th.shadow, .blur = 8, .y = 2 }, .opacity = if (s.page_loading) 0.5 else 1 }, null);
    pixels.show(c, &s.picture, pg.image, fitted[0], fitted[1], 0);
    c.end();
    c.end();
}

/// Video and audio: the poster (or the kind's icon), the name and size,
/// and "Open externally"; true when that is pressed.
pub fn av(c: *ui.Context, s: *State, e: fs.FileEntry, kind: []const u8, p: *const preview.Preview) bool {
    const th = c.theme;
    bodies.centered(c, 14);
    if (p.poster) |poster| {
        const area = pixels.lastSize(c, "ql-poster", .{ .w = 600, .h = 400 });
        _ = c.open(.{ .width = .fill, .height = .fill, .grow = 1, .align_items = .center, .justify = .center }, "ql-poster");
        const fitted = pixels.fit(c, poster.width, poster.height, area.w, area.h, 2 * c.scale);
        pixels.show(c, &s.picture, poster, fitted[0], fitted[1], 8);
        c.end();
    } else {
        _ = c.open(.{ .width = .{ .px = 96 }, .height = .{ .px = 96 }, .radius = 16, .border = th.border, .background = th.surface, .align_items = .center, .justify = .center }, null);
        icons.icon(c, if (p.mode == .video) "film" else "music", .{ .size = 44, .tone = .media });
        c.end();
    }
    _ = c.open(.{ .align_items = .center, .gap = 4 }, null);
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 14), .weight = .semibold });
    var b: [32]u8 = undefined;
    ui.text(c, c.print("{s} • {s}", .{ kind, app.format.bytes(&b, e.size) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    const inline_audio = p.mode == .audio and audio_player.canPlay(e.path);
    if (p.mode == .video) ui.text(c, L.quickLook.text(.videoNoInline), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    if (p.mode == .audio and !inline_audio) ui.text(c, L.quickLook.text(.audioNoInline), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    c.end();
    if (inline_audio) audio_player.controls(c, &s.audio, s.gpa, s.io, e.path);
    const open = ui.button(c, L.common.text(.openExternally), .{ .size = theme.fontSize(c, 12), .variant = if (inline_audio) .secondary else .primary, .icon = "external-link" }).clicked;
    c.end();
    return open;
}

test "zoom steps" {
    try std.testing.expectEqual(@as(f32, 1.5), zoomStep(1, true));
    try std.testing.expectEqual(@as(f32, 0.75), zoomStep(1, false));
    try std.testing.expectEqual(@as(f32, 8), zoomStep(8, true));
    try std.testing.expectEqual(@as(f32, 0.25), zoomStep(0.25, false));
}
