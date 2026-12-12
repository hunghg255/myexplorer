//! Home view (`home://`): favorites, drives with usage bars, and recent
//! locations, as cards; a click opens in the current tab.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const feedback = @import("../widgets/feedback.zig");
const labels = @import("../shell/labels.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;

pub fn view(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    const ex = w.ex;
    const vid = c.peekId("home-view");
    const width = if (c.rects.get(vid)) |r| r.w else c.size.w;
    const per_row: usize = @intFromFloat(@max(1, @floor((width - 48 + 10) / 230)));
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(24), .gap = 22, .scroll = true, .background = th.surface.alpha(theme.active(c).materials.surface) }, "home-view");
    defer c.end();
    // Quick access and favorites.
    section(c, L.common.text(.favorites), "home-sec-favs");
    const pinned = ex.prefs.quick_grid.items.len + ex.prefs.favorites.items.len;
    if (pinned == 0) {
        ui.text(c, L.sidebar.text(.noPinnedFolders), .{ .size = theme.fontSize(c, 13), .color = th.muted });
    } else favoriteCards(w, c, per_row);
    c.end();
    // Drives.
    if (ex.shared.drives.len > 0) {
        section(c, L.common.text(.drives), "home-sec-drives");
        var df: Flow = .{ .c = c, .per_row = per_row };
        df.begin("home-drives");
        for (ex.shared.drives, 0..) |d, i| {
            df.item();
            c.next_key_int = i;
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            const detail = if (d.total_bytes > 0) L.home.t(c, .freeOf, .{ .free = app.format.bytes(&b1, d.free_bytes), .total = app.format.bytes(&b2, d.total_bytes) }) else d.path;
            const used: ?f32 = if (d.total_bytes > 0) 1 - @as(f32, @floatCast(@as(f64, @floatFromInt(d.free_bytes)) / @as(f64, @floatFromInt(d.total_bytes)))) else null;
            const name = labels.driveName(c, d);
            if (card(c, "hard-drive", .muted, name, detail, used)) w.tabs.navigate(d.path, null, .{}) catch {};
        }
        df.end();
        c.end();
    }
    // Recent locations.
    section(c, L.home.text(.recentLocations), "home-sec-recent");
    defer c.end();
    if (w.tabs.recent.items.len == 0) {
        ui.text(c, L.home.text(.noRecentFolders), .{ .size = theme.fontSize(c, 13), .color = th.muted });
        return;
    }
    recentRows(w, c);
}

/// A section: its heading, then content until the caller's `c.end()`.
fn section(c: *ui.Context, title: []const u8, key: []const u8) void {
    _ = c.open(.{ .width = .fill, .gap = 10 }, key);
    heading(c, title);
}

fn favoriteCards(w: *Win, c: *ui.Context, per_row: usize) void {
    const ex = w.ex;
    var flow: Flow = .{ .c = c, .per_row = per_row };
    flow.begin("home-favs");
    var k: usize = 0;
    for (ex.prefs.quick_grid.items) |f| {
        flow.item();
        c.next_key_int = k;
        k += 1;
        if (card(c, icons.forQuickAccess(if (f.id) |id| @tagName(id) else ""), .folder, f.label, "", null)) w.tabs.navigate(f.path, null, .{}) catch {};
    }
    for (ex.prefs.favorites.items) |f| {
        flow.item();
        c.next_key_int = k;
        k += 1;
        if (card(c, "star", .warning, f.label, f.path, null)) w.tabs.navigate(f.path, null, .{}) catch {};
    }
    flow.end();
}

fn recentRows(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .gap = 2 }, "home-recent");
    for (w.tabs.recent.items, 0..) |p, i| {
        c.next_key_int = i;
        const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 32 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center, .radius = 6, .control = true }, null);
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        if (it.hovered) c.node(box).style.background = theme.tokens(c).hover;
        const lk = labels.look(p);
        icons.icon(c, lk.icon, .{ .size = 16, .tone = lk.tone });
        ui.text(c, labels.pathTitle(c, p), .{ .size = theme.fontSize(c, 13), .weight = .medium });
        common.fitText(c, p, .{ .size = theme.fontSize(c, 12), .color = th.muted }, 600);
        c.end();
        if (it.clicked) {
            const copy = c.alloc().dupe(u8, p) catch continue;
            w.tabs.navigate(copy, null, .{}) catch {};
            break;
        }
    }
    c.end();
}

fn heading(c: *ui.Context, s: []const u8) void {
    ui.text(c, s, .{ .size = theme.fontSize(c, 13), .weight = .semibold, .color = c.theme.muted });
}

/// A card: icon, title, detail, an optional usage bar. True when clicked.
fn card(c: *ui.Context, icon: []const u8, tone: icons.Tone, title: []const u8, detail: []const u8, used: ?f32) bool {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .width = .{ .px = 220 }, .padding = .all(12), .gap = 6, .radius = 10, .background = th.surface, .border = th.border, .control = true }, null);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    if (it.hovered) c.node(box).style.background = tk.hover.mix(th.surface, 0.4);
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    icons.icon(c, icon, .{ .size = 22, .tone = tone });
    _ = c.open(.{ .gap = 2 }, null);
    common.fitText(c, title, .{ .size = theme.fontSize(c, 13), .weight = .medium }, 160);
    if (detail.len > 0) common.fitText(c, detail, .{ .size = theme.fontSize(c, 11), .color = th.muted }, 160);
    c.end();
    c.end();
    if (used) |u| {
        _ = c.open(.{ .width = .fill }, null);
        feedback.bar(c, u, false);
        c.end();
    }
    c.end();
    c.describe(it.id, .{ .role = .button, .label = title });
    return it.clicked;
}

/// Cards in rows of `per_row` (the layout has no wrapping rows).
const Flow = struct {
    c: *ui.Context,
    per_row: usize,
    n: usize = 0,
    rows: usize = 0,

    fn begin(f: *Flow, key: []const u8) void {
        _ = f.c.open(.{ .width = .fill, .gap = 10 }, key);
    }

    fn item(f: *Flow) void {
        if (f.n % f.per_row == 0) {
            if (f.n > 0) f.c.end();
            f.c.next_key_int = 0x5000_0000 + f.rows;
            f.rows += 1;
            _ = f.c.open(.{ .direction = .row, .gap = 10 }, null);
        }
        f.n += 1;
    }

    fn end(f: *Flow) void {
        if (f.n > 0) f.c.end();
        f.c.end();
    }
};
