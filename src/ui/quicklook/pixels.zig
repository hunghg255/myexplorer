//! Pictures the previews decoded themselves (premultiplied BGRA) put in
//! myzig's image atlas and shown as image leaves, as `ui.canvas` shows the
//! pictures it renders. A `Slot` keeps one picture: put once, replaced in
//! place when its pixels change, put again if the atlas let it go.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const preview = @import("../../core/preview/preview.zig");

pub const Slot = struct {
    key: u64,
    /// Bumped by the owner when the pixels change.
    version: u32 = 1,
    shown: u32 = 0,

    pub fn of(owner: *const anyopaque, index: u32) Slot {
        var h = std.hash.Wyhash.init(0x9f1c_0a11);
        h.update(std.mem.asBytes(&@intFromPtr(owner)));
        h.update(std.mem.asBytes(&index));
        return .{ .key = h.final() | 1 };
    }

    pub fn changed(s: *Slot) void {
        s.version +%= 1;
    }

    /// Lets the picture go.
    pub fn release(s: *Slot, c: *ui.Context) void {
        if (s.shown != 0) c.text.images.remove(s.key);
        s.shown = 0;
    }
};

/// Shows `img` in a box `w`×`h` points large (it is stretched to the box).
pub fn show(c: *ui.Context, s: *Slot, img: preview.Image, w: f32, h: f32, radius: f32) void {
    showRaw(c, s, img.width, img.height, img.bgra, w, h, radius);
}

pub fn showRaw(c: *ui.Context, s: *Slot, pw: u32, ph: u32, bgra: []const u8, w: f32, h: f32, radius: f32) void {
    const style: ui.Style = .{ .width = .{ .px = @max(1, w) }, .height = .{ .px = @max(1, h) }, .radius = radius };
    if (pw == 0 or ph == 0 or bgra.len < @as(usize, pw) * ph * 4) {
        _ = c.leaf(style, .none, null);
        return;
    }
    const im = &c.text.images;
    const present = if (im.decoded.get(s.key)) |d| d != null else false;
    if (!present or s.shown != s.version) {
        const copy = im.gpa.dupe(u8, bgra[0 .. @as(usize, pw) * ph * 4]) catch {
            _ = c.leaf(style, .none, null);
            return;
        };
        const d: @TypeOf(im.decoded.get(s.key).?.?) = .{ .width = pw, .height = ph, .w = pw, .h = ph, .bgra = copy };
        if (present) im.replace(s.key, d) else im.put(s.key, d);
        s.shown = s.version;
    }
    _ = c.leaf(style, .{ .image = .{ .key = s.key, .bytes = "" } }, null);
}

/// `img` scaled to fit `max_w`×`max_h` points (never above its pixels at
/// the window's scale times `up`).
pub fn fit(c: *const ui.Context, pw: u32, ph: u32, max_w: f32, max_h: f32, up: f32) [2]f32 {
    if (pw == 0 or ph == 0) return .{ 0, 0 };
    const w: f32 = @as(f32, @floatFromInt(pw)) / c.scale;
    const h: f32 = @as(f32, @floatFromInt(ph)) / c.scale;
    const k = @min(up, @min(@max(max_w, 1) / w, @max(max_h, 1) / h));
    return .{ @round(w * k), @round(h * k) };
}

/// The size box `key` (a child of the open box) had in the last layout,
/// or `fallback` before the first.
pub fn lastSize(c: *ui.Context, key: []const u8, fallback: ui.Size) ui.Size {
    const r = c.rects.get(c.peekId(key)) orelse {
        c.animationFrame();
        return fallback;
    };
    return .{ .w = r.w, .h = r.h };
}
