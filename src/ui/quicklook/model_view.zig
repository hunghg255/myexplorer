//! The 3D model viewer (VeloFiles' Model3dViewer): the model drawn on the
//! CPU (`raster.zig`) over its build plate's grid; drag orbits, Shift- or
//! Ctrl-drag pans, the wheel zooms; Iso/Front/Top/Right presets, zoom
//! buttons, Wireframe and Grid toggles, the 3MF thumbnail instead of the
//! 3D view; triangle, vertex and object counts and the simplified note.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const preview = @import("../../core/preview/preview.zig");
const theme = @import("../theme.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const State = @import("state.zig").State;
const pixels = @import("pixels.zig");
const raster = @import("raster.zig");
const bodies = @import("bodies.zig");
const toggleButton = @import("modal.zig").toggleButton;

pub fn view(c: *ui.Context, s: *State, p: *const preview.Preview) void {
    const m = &(p.model orelse return bodies.loading(c, L.detailsPane.text(.preview3dUnavailable)));
    const th = c.theme;
    const sz = theme.fontSize(c, 12);
    const thumb = thumbnail(p);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 38 }, .align_items = .center, .gap = 6, .padding = .xy(12, 0), .background = th.surface }, "ql-3d-bar");
    if (thumb.len > 0) {
        if (toggleButton(c, L.quickLook.text(.view3d), !s.show_thumbnail)) s.show_thumbnail = false;
        if (toggleButton(c, L.quickLook.text(.thumbnail), s.show_thumbnail)) s.show_thumbnail = true;
        separator(c);
    }
    if (!s.show_thumbnail) {
        const presets = [_]struct { raster.Camera.Preset, []const u8 }{
            .{ .iso, L.quickLook.text(.modelIso) },
            .{ .front, L.quickLook.text(.modelFront) },
            .{ .top, L.quickLook.text(.modelTop) },
            .{ .right, L.quickLook.text(.modelRight) },
        };
        for (presets) |pr| if (toggleButton(c, pr[1], false)) {
            s.camera = .preset(pr[0]);
        };
        separator(c);
        if (common.iconButton(c, "minus", .{ .size = 26, .label = L.quickLook.text(.zoomOut), .key = "3d-zoom-out" }).clicked) s.camera.zoomBy(0.8);
        if (common.iconButton(c, "plus", .{ .size = 26, .label = L.quickLook.text(.zoomIn), .key = "3d-zoom-in" }).clicked) s.camera.zoomBy(1.25);
        separator(c);
        if (toggleButton(c, L.quickLook.text(.wireframe), s.wireframe)) s.wireframe = !s.wireframe;
        if (toggleButton(c, L.quickLook.text(.grid), s.grid)) s.grid = !s.grid;
    }
    _ = c.open(.{ .grow = 1, .width = .fill }, null);
    c.end();
    stats(c, m, sz);
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    const area = pixels.lastSize(c, "ql-3d-area", .{ .w = 600, .h = 400 });
    _ = c.open(.{ .width = .fill, .height = .fill, .grow = 1, .align_items = .center, .justify = .center, .background = th.background, .clip = true }, "ql-3d-area");
    if (s.show_thumbnail and thumb.len > 0) {
        _ = ui.image(c, .{ .key = s.path orelse "3mf", .bytes = thumb, .max_width = area.w - 32, .max_height = area.h - 32 });
    } else {
        viewport(c, s, m, area.w, area.h, true);
    }
    c.end();
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 26 }, .align_items = .center, .padding = .xy(12, 0), .background = th.surface }, null);
    ui.text(c, L.quickLook.text(.modelHints), .{ .size = theme.fontSize(c, 11), .color = th.muted });
    c.end();
}

fn separator(c: *ui.Context) void {
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .{ .px = 18 }, .background = c.theme.border }, .none, null);
}

/// The embedded thumbnail of a 3MF (from the model or the package summary).
pub fn thumbnail(p: *const preview.Preview) []const u8 {
    if (p.model) |m| if (m.thumbnail_png.len > 0) return m.thumbnail_png;
    if (p.three_mf) |t| return t.thumbnail_png;
    return "";
}

fn stats(c: *ui.Context, m: *const preview.Model, sz: f32) void {
    const st: ui.TextStyle = .{ .size = sz, .color = c.theme.muted };
    ui.text(c, L.quickLook.t(c, .tris, .{ .count = group(c, m.triangle_count) }), st);
    ui.text(c, L.quickLook.t(c, .verts, .{ .count = group(c, m.vertex_count) }), st);
    if (m.object_count > 1) ui.text(c, L.quickLook.t(c, .objects, .{ .count = c.print("{d}", .{m.object_count}) }), st);
    if (m.decimated) ui.text(c, L.quickLook.t(c, .simplified, .{ .count = c.print("{d}", .{m.triangles.len / 1000}) }), .{ .size = sz, .color = c.theme.warning });
}

/// `1234567` as `1,234,567`.
pub fn group(c: *ui.Context, n: u64) []const u8 {
    var raw: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&raw, "{d}", .{n}) catch return "";
    var out: [32]u8 = undefined;
    var o: usize = 0;
    for (digits, 0..) |d, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) {
            out[o] = ',';
            o += 1;
        }
        out[o] = d;
        o += 1;
    }
    return c.alloc().dupe(u8, out[0..o]) catch "";
}

fn rgba(col: ui.Color, alpha: f32) [4]u8 {
    const f = struct {
        fn f(v: f32) u8 {
            return @intFromFloat(std.math.clamp(v * 255, 0, 255));
        }
    }.f;
    return .{ f(col.r), f(col.g), f(col.b), f(alpha) };
}

/// The model drawn `w`×`h` points large, drawn again when the camera, the
/// toggles, the size or the theme change; `interactive` takes the pointer.
pub fn viewport(c: *ui.Context, s: *State, m: *const preview.Model, w: f32, h: f32, interactive: bool) void {
    const th = c.theme;
    const k = @min(c.scale, 1024 / @max(w, h, 1));
    const pw: u32 = @intFromFloat(@max(1, @round(w * k)));
    const ph: u32 = @intFromFloat(@max(1, @round(h * k)));
    const look: raster.Look = .{
        .background = rgba(th.background, 1),
        .grid_color = rgba(th.muted, if (th.dark) 0.35 else 0.45),
        .wireframe = s.wireframe,
        .grid = s.grid,
    };
    var hs = std.hash.Wyhash.init(@intFromPtr(m.triangles.ptr));
    hs.update(std.mem.asBytes(&s.camera));
    hs.update(std.mem.asBytes(&look));
    hs.update(std.mem.asBytes(&[_]u32{ pw, ph }));
    const hash = hs.final();
    if (hash != s.model_hash or s.model_px.len == 0) draw: {
        const need = @as(usize, pw) * ph * 4;
        if (s.model_px.len != need) {
            s.gpa.free(s.model_px);
            s.model_px = s.gpa.alloc(u8, need) catch {
                s.model_px = &.{};
                break :draw;
            };
        }
        raster.render(s.gpa, m, s.camera, look, pw, ph, s.model_px) catch break :draw;
        s.model_hash = hash;
        s.model_size = .{ pw, ph };
        s.render.changed();
    }
    const box = c.open(.{ .width = .{ .px = w }, .height = .{ .px = h } }, "ql-3d-view");
    if (interactive) handle(c, s, c.interact(box, .{}), w);
    if (s.model_px.len > 0) pixels.showRaw(c, &s.render, s.model_size[0], s.model_size[1], s.model_px, w, h, 0);
    c.end();
}

fn handle(c: *ui.Context, s: *State, it: ui.Interaction, w: f32) void {
    const mouse = c.input.mouse;
    if (it.pressed) {
        if (s.drag_from) |from| {
            const dx = mouse.x - from.x;
            const dy = mouse.y - from.y;
            if (dx != 0 or dy != 0) {
                if (s.drag_pan) s.camera.panBy(dx, dy, w) else s.camera.orbit(dx, dy);
                c.changed = true;
            }
        } else s.drag_pan = c.input.shift or c.input.ctrl;
        s.drag_from = mouse;
    } else s.drag_from = null;
    if (it.hovered and c.input.scroll.y != 0) {
        const steps = if (c.input.scroll_notch) c.input.scroll.y else c.input.scroll.y / 40;
        s.camera.zoomBy(std.math.pow(f32, 1.15, std.math.clamp(steps, -4, 4)));
        c.input.scroll = .{};
    }
}
