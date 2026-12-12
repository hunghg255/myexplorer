//! The Windows shell's rows in our context menus (VeloFiles'
//! ShellContextMenu.tsx): pinned verbs and packaged commands in the main
//! menu, the classic verbs under "More options" (loading / none / error
//! states), each with its shell icon, submenu and shortcut, a pin toggle,
//! and "Show native Windows menu". The query runs while the menu is open
//! (glue/shell_menu.zig).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const sys_icon = @import("sys_icon.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const sm = glue.shell_menu;
const Item = sm.Item;

/// Called each frame a menu is open: starts the query the first frame.
/// `owner` tells the menus apart (entry / blank, left / right).
pub fn begin(w: *Win, owner: u32, paths: []const []const u8, background: bool, first_is_dir: bool) void {
    const m = &w.shell_menu;
    if (m.owner == owner and m.state != .idle) return;
    m.owner = owner;
    sm.open(w, paths, background, sm.contextOf(background, first_is_dir));
}

/// Called each frame a menu is closed: ends its session.
pub fn ended(w: *Win, owner: u32) void {
    const m = &w.shell_menu;
    if (m.owner != owner) return;
    sm.close(w);
    if (m.state == .idle) m.owner = 0;
}

/// Pinned verbs and packaged commands, then a separator, when any.
pub fn mainRows(w: *Win, c: *ui.Context, p: *ui.MenuPanel) void {
    const a = c.alloc();
    const m = &w.shell_menu;
    const pinned = sm.pinnedRows(a, w.ex, m);
    const packaged = sm.packagedRows(a, w.ex, m);
    if (pinned.len == 0 and packaged.len == 0) return;
    for (pinned, 0..) |it, i| node(w, c, p, it, true, 1000 + i);
    for (packaged, 0..) |it, i| node(w, c, p, it, false, 2000 + i);
    p.separator();
}

/// "More options ▸": the classic verbs, and the native menu.
pub fn moreOptions(w: *Win, c: *ui.Context, p: *ui.MenuPanel) void {
    const sub = p.submenu(L.shellMenu.text(.moreOptions)) orelse return;
    defer sub.end();
    const m = &w.shell_menu;
    const rows = sm.classicRows(c.alloc(), m);
    switch (m.state) {
        .loading => _ = sub.item(L.shellMenu.text(.loadingExtensions), .{ .disabled = true }),
        .failed => _ = sub.item(L.shellMenu.text(.loadError), .{ .disabled = true }),
        else => if (rows.len == 0) {
            _ = sub.item(L.shellMenu.text(.noExtensions), .{ .disabled = true });
        } else for (rows, 0..) |it, i| node(w, c, sub, it, true, 3000 + i),
    }
    // The native menu is Windows' own (Shift+right-click shows it too).
    if (@import("builtin").os.tag != .windows) return;
    sub.separator();
    if (sub.item(L.shellMenu.text(.showNativeMenu), .{ .icon = "external-link" })) {
        const paths = m.paths;
        const bg = m.background;
        sm.showNative(w, paths, bg);
    }
}

fn node(w: *Win, c: *ui.Context, p: *ui.MenuPanel, it: Item, pinnable: bool, key: usize) void {
    if (it.separator) return p.separator();
    if (it.children.len > 0) {
        if (p.submenu(it.label)) |sub| {
            for (it.children, 0..) |ch, i| node(w, c, sub, ch, false, key * 64 + i);
            sub.end();
        }
        return;
    }
    if (row(w, c, p, it, pinnable and it.key.len > 0, key)) {
        p.menu.state.open = false;
        c.changed = true;
        sm.invoke(w, it);
    }
}

/// A row: the shell's icon, label, shortcut and pin toggle; true when chosen.
fn row(w: *Win, c: *ui.Context, p: *ui.MenuPanel, it: Item, pinnable: bool, key: usize) bool {
    const th = c.theme;
    c.next_key_int = key;
    const disabled = !it.enabled;
    const box = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(8, 4), .radius = 5, .gap = 8, .align_items = .center, .opacity = if (disabled) 0.4 else 1, .control = true }, null);
    const hit = c.interact(box, .{});
    c.describe(hit.id, .{ .role = .menu_item, .label = it.label, .disabled = disabled });
    if (hit.hovered and !disabled) c.node(box).style.background = th.surface_hover;
    if (it.icon) |im| {
        var h = std.hash.Wyhash.init(0x5e11);
        h.update(it.key);
        h.update(it.label);
        sys_icon.rgbaImage(c, h.final() | 1, im.width, im.height, im.rgba, 16, 16, 0);
    } else _ = c.leaf(.{ .width = .{ .px = 16 }, .height = .{ .px = 16 } }, .none, null);
    _ = c.open(.{ .grow = 1 }, null);
    ui.text(c, it.label, .{ .size = 13, .color = th.text });
    c.end();
    if (it.shortcut) |s| ui.text(c, s, .{ .size = 12, .color = th.muted });
    var pin_clicked = false;
    if (pinnable) {
        const pinned = w.ex.prefs.isVerbPinned(it.key);
        const pb = c.open(.{ .width = .{ .px = 20 }, .height = .{ .px = 20 }, .align_items = .center, .justify = .center, .radius = 4, .control = true }, "pin");
        const pi = c.interact(pb, .{});
        c.describe(pi.id, .{ .role = .button, .label = if (pinned) L.shellMenu.t(c, .unpinNamed, .{ .label = it.label }) else L.shellMenu.t(c, .pinNamedToMain, .{ .label = it.label }) });
        if (pi.hovered) c.node(pb).style.background = theme.tokens(c).hover;
        if (pinned or hit.hovered) icons.icon(c, if (pinned) "pin-off" else "pin", .{ .size = 12, .tone = .muted });
        c.end();
        if (pi.clicked) {
            pin_clicked = true;
            sm.togglePin(w, it);
        }
    }
    c.end();
    _ = p;
    return hit.clicked and !disabled and !pin_clicked;
}

/// Shift+right-click / Shift+F10 on `paths` (a folder's blank area with
/// `background`).
pub fn native(w: *Win, paths: []const []const u8, background: bool) void {
    if (app.paths.isNonDirectoryPath(if (paths.len > 0) paths[0] else "")) return;
    sm.showNative(w, paths, background);
}
