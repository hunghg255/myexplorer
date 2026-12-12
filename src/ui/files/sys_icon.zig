//! FileEntryIcon (ui-screens.md §25): with prefs.iconStyle == system, the
//! shell's own icon of the entry (glue/sys_icons.zig fetches it after the
//! frame), or a shell thumbnail for pictures in large grids; the Lucide
//! icon while it loads, when the shell has none, and with iconStyle lucide.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const icons = @import("../icons.zig");
const Win = glue.Win;

pub const Options = struct {
    /// The icon's side in points.
    size: f32,
    /// The box it is centered in (default: `size`).
    frame: ?f32 = null,
    git: ?icons.GitStatus = null,
    /// A thumbnail of pictures this many pixels long (grid xl / lg).
    thumbnail: ?u32 = null,
    /// The thumbnail's box (its longest side fits).
    thumb_box: ?ui.Size = null,
};

/// Whether system icons are on (the preference).
pub fn systemFor(w: *Win, e: fs.FileEntry) bool {
    _ = e;
    return w.ex.prefs.icon_style == .system;
}

pub fn draw(w: *Win, c: *ui.Context, e: fs.FileEntry, o: Options) void {
    const lucide = icons.forFile(e.name, e.is_dir, icons.kindOf(e.kind));
    const side = o.frame orelse o.size;
    if (systemFor(w, e)) {
        const cache = &w.ex.icons;
        const real = !app.paths.isArchiveView(e.path);
        if (o.thumbnail) |px| if (real and e.kind == .image and !cache.thumbnailFailed(e.path, px)) {
            if (cache.thumbnail(e.path, px)) |img| {
                const box = o.thumb_box orelse ui.Size{ .w = side, .h = side };
                const fit = fitIn(img.width, img.height, box.w, box.h);
                _ = c.open(.{ .width = .{ .px = box.w }, .height = .{ .px = box.h }, .align_items = .center, .justify = .end }, null);
                image(c, img, fit[0], fit[1], 4);
                badge(c, o.git, o.size, box.h);
                c.end();
                return;
            }
        };
        if (cache.icon(e.path, e.is_dir, e.extension)) |img| {
            _ = c.open(.{ .width = .{ .px = side }, .height = .{ .px = side }, .align_items = .center, .justify = .center }, null);
            image(c, img, o.size, o.size, 0);
            badge(c, o.git, o.size, side);
            c.end();
            return;
        }
    }
    icons.withGitBadge(c, lucide.name, .{ .size = o.size, .tone = lucide.tone, .frame = o.frame }, o.git);
}

fn badge(c: *ui.Context, status: ?icons.GitStatus, size: f32, side: f32) void {
    const s = status orelse return;
    const b = icons.gitBadgeSize(size);
    _ = c.open(.{ .absolute = true, .offset = .{ .x = -1, .y = side - b + 1 } }, null);
    icons.gitBadge(c, s, b);
    c.end();
}

/// `pw`×`ph` pixels fitted in `bw`×`bh` points (never stretched past 1:1 at 2×).
pub fn fitIn(pw: u32, ph: u32, bw: f32, bh: f32) [2]f32 {
    if (pw == 0 or ph == 0) return .{ bw, bh };
    const w: f32 = @floatFromInt(pw);
    const h: f32 = @floatFromInt(ph);
    const k = @min(bw / w, bh / h);
    return .{ @max(1, @round(w * k)), @max(1, @round(h * k)) };
}

/// Straight RGBA pixels shown `wd`×`ht` points, put in the window's image
/// atlas once (premultiplied BGRA), again if the atlas let them go.
pub fn image(c: *ui.Context, img: *const glue.sys_icons.Image, wd: f32, ht: f32, radius: f32) void {
    rgbaImage(c, img.key, img.width, img.height, img.rgba, wd, ht, radius);
}

pub fn rgbaImage(c: *ui.Context, key: u64, pw: u32, ph: u32, rgba: []const u8, wd: f32, ht: f32, radius: f32) void {
    const style: ui.Style = .{ .width = .{ .px = @max(1, wd) }, .height = .{ .px = @max(1, ht) }, .radius = radius };
    const n = @as(usize, pw) * ph * 4;
    if (pw == 0 or ph == 0 or rgba.len < n) {
        _ = c.leaf(style, .none, null);
        return;
    }
    const im = &c.text.images;
    const present = if (im.decoded.get(key)) |d| d != null else false;
    if (!present) {
        const bgra = im.gpa.alloc(u8, n) catch {
            _ = c.leaf(style, .none, null);
            return;
        };
        var i: usize = 0;
        while (i < n) : (i += 4) {
            const a: u32 = rgba[i + 3];
            bgra[i + 0] = @intCast((@as(u32, rgba[i + 2]) * a + 127) / 255);
            bgra[i + 1] = @intCast((@as(u32, rgba[i + 1]) * a + 127) / 255);
            bgra[i + 2] = @intCast((@as(u32, rgba[i + 0]) * a + 127) / 255);
            bgra[i + 3] = @intCast(a);
        }
        im.put(key, .{ .width = pw, .height = ph, .w = pw, .h = ph, .bgra = bgra });
    }
    _ = c.leaf(style, .{ .image = .{ .key = key, .bytes = "" } }, null);
}

/// After the frame: what the views asked for is fetched.
pub fn flush(w: *Win) void {
    glue.sys_icons.flush(w.ex);
}

test "fit" {
    const r = fitIn(200, 100, 100, 100);
    try std.testing.expectEqual(@as(f32, 100), r[0]);
    try std.testing.expectEqual(@as(f32, 50), r[1]);
}
