//! Sidebar: Home, the quick-access grid, Favorites / Tags (tab switch),
//! cloud drives, This PC (drives with usage bars), Linux (WSL), the
//! Recycle Bin, and Settings in the footer. Rows open their folder; folder
//! rows and the Favorites list take dropped files; shortcuts reorder by
//! dragging within and between the grid and Favorites.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const menu_row = @import("../widgets/menu_row.zig");
const feedback = @import("../widgets/feedback.zig");
const labels = @import("../shell/labels.zig");
const drag = @import("../files/drag.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const Zone = app.prefs.ShortcutZone;

pub fn view(w: *Win, c: *ui.Context) void {
    const tk = theme.tokens(c);
    const ex = w.ex;
    const ts = &w.tabs;
    const cur = ts.currentPath();
    _ = c.open(.{ .width = .fill, .height = .fill, .background = tk.sidebar_bg }, "sidebar");
    defer c.end();
    _ = c.open(.{ .width = .fill, .grow = 1, .padding = .all(8), .gap = 2, .scroll = true }, "sidebar-scroll");
    if (navRow(w, c, "home", .primary, L.common.text(.home), "", app.paths.isHomeView(cur), null)) ts.navigate(app.paths.home_view, null, .{}) catch {};
    _ = c.leaf(.{ .height = .{ .px = 4 } }, .none, null);
    quickGrid(w, c);
    menu_row.separator(c);
    // Favorites / Tags.
    if (ex.prefs.file_tags_enabled) {
        _ = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(4, 2) }, "fav-tabs");
        _ = menu_row.segmented(c, &.{ .{ .label = L.common.text(.favorites) }, .{ .label = L.common.text(.tags) } }, &w.view.sidebar_tab);
        c.end();
    } else {
        w.view.sidebar_tab = 0;
        menu_row.heading(c, L.common.text(.favorites));
    }
    if (w.view.sidebar_tab == 0) favorites(w, c) else tags(w, c);
    // Cloud drives.
    if (ex.shared.cloud_drives.len > 0) {
        menu_row.heading(c, L.sidebar.text(.cloudDrives));
        for (ex.shared.cloud_drives, 0..) |d, i| {
            c.next_key_int = 0x300 + i;
            if (navRow(w, c, "cloud", .primary, d.label, d.path, app.paths.pathsEqual(cur, d.path), d.path)) ts.navigate(d.path, null, .{}) catch {};
        }
    }
    // This PC.
    menu_row.heading(c, L.common.text(.thisPc));
    for (ex.shared.drives, 0..) |d, i| {
        c.next_key_int = 0x400 + i;
        driveRow(w, c, d, app.paths.pathsEqual(cur, d.path));
    }
    if (ex.shared.wsl.len > 0) {
        menu_row.heading(c, L.sidebar.text(.wsl));
        if (navRow(w, c, "linux", .primary, L.sidebar.text(.wsl), "", app.paths.isLinuxView(cur), null)) ts.navigate(app.paths.linux_view, null, .{}) catch {};
        for (ex.shared.wsl, 0..) |d, i| {
            c.next_key_int = 0x500 + i;
            if (navRow(w, c, "terminal", .muted, d.name, d.path, app.paths.pathsEqual(cur, d.path), d.path)) ts.navigate(d.path, null, .{}) catch {};
        }
    }
    menu_row.separator(c);
    if (navRow(w, c, "trash-2", .muted, L.common.text(.recycleBin), "", app.paths.isTrashView(cur), null)) ts.openTrash() catch {};
    c.end();
    shortcutMenu(w, c);
    // Footer.
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 36 }, .padding = .xy(8, 4), .align_items = .center }, "sidebar-footer");
    if (navRow(w, c, "settings", .muted, L.common.text(.settings), "", app.paths.isSettingsView(cur), null)) ts.openSettings() catch {};
    c.end();
}

/// A sidebar row: true when clicked. `menu_path` gives it the shortcut menu.
fn navRow(w: *Win, c: *ui.Context, icon: []const u8, tone: icons.Tone, label: []const u8, tip: []const u8, on: bool, menu_path: ?[]const u8) bool {
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 30 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center, .radius = theme.metrics(c).radius, .control = true }, null);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.fast));
    if (on) c.node(box).style.background = tk.sidebar_accent else if (hover > 0.01) c.node(box).style.background = tk.hover.alpha(tk.hover.a * hover);
    icons.icon(c, icon, .{ .size = 16, .tone = tone });
    common.fitText(c, label, .{ .size = theme.fontSize(c, 13), .weight = if (on) .medium else .regular }, 170);
    c.end();
    c.describe(it.id, .{ .role = .button, .label = label, .selected = on });
    if (tip.len > 0) common.tooltip(c, it, tip, "");
    if (menu_path) |p| {
        drag.target(w, c, box, .{ .id = p, .kind = .sidebar, .dest_path = p, .priority = 20, .rect = undefined });
        if (it.hovered and c.input.right_pressed) openMenu(w, c, p);
    }
    return it.clicked;
}

fn openMenu(w: *Win, c: *ui.Context, path: []const u8) void {
    c.input.right_pressed = false;
    const v = &w.view;
    v.sidebar_menu_path.clearRetainingCapacity();
    v.sidebar_menu_path.appendSlice(v.gpa, path) catch return;
    v.sidebar_menu.openAt(c.input.mouse);
}

fn quickGrid(w: *Win, c: *ui.Context) void {
    const tk = theme.tokens(c);
    const prefs = &w.ex.prefs;
    const items = prefs.quick_grid.items;
    const cur = w.tabs.currentPath();
    var i: usize = 0;
    _ = c.open(.{ .width = .fill, .gap = 4 }, "sidebar-quick-grid");
    while (i < items.len) : (i += 3) {
        c.next_key_int = i;
        _ = c.open(.{ .direction = .row, .width = .fill, .gap = 4 }, null);
        for (items[i..@min(i + 3, items.len)], i..) |f, k| {
            c.next_key_int = k;
            const box = c.open(.{ .width = .fill, .height = .{ .px = 54 }, .gap = 4, .align_items = .center, .justify = .center, .radius = theme.metrics(c).radius, .control = true }, null);
            const it = c.interact(box, .{ .focusable = true, .keys = true });
            const on = app.paths.pathsEqual(cur, f.path);
            if (on) c.node(box).style.background = tk.sidebar_accent else if (it.hovered) c.node(box).style.background = tk.hover;
            const id = if (f.id) |x| @tagName(x) else "";
            icons.icon(c, icons.forQuickAccess(id), .{ .size = 18, .tone = quickTone(f.id) });
            common.fitText(c, f.label, .{ .size = theme.fontSize(c, 11) }, 64);
            c.end();
            c.describe(it.id, .{ .role = .button, .label = f.label, .selected = on });
            common.tooltip(c, it, f.path, "");
            shortcutDrag(w, c, box, it, .grid, f.path, k);
            if (it.clicked) w.tabs.navigate(f.path, null, .{}) catch {};
            if (it.hovered and c.input.right_pressed) openMenu(w, c, f.path);
        }
        c.end();
    }
    c.end();
}

fn quickTone(id: @FieldType(app.prefs.Favorite, "id")) icons.Tone {
    const x = id orelse return .folder;
    return switch (x) {
        .desktop => .primary,
        .downloads => .success,
        .documents => .code,
        .pictures => .archive,
        .music => .media,
        .videos => .destructive,
        .home => .primary,
    };
}

fn favorites(w: *Win, c: *ui.Context) void {
    const prefs = &w.ex.prefs;
    const cur = w.tabs.currentPath();
    const box = c.open(.{ .width = .fill, .gap = 2, .padding = .{ .bottom = 4 } }, "favorites");
    drag.target(w, c, box, .{ .id = app.drag_drop.favorites_sentinel, .kind = .favorites, .dest_path = app.drag_drop.favorites_sentinel, .priority = 15, .rect = undefined });
    if (prefs.favorites.items.len == 0) {
        _ = c.open(.{ .width = .fill, .padding = .xy(10, 6) }, null);
        ui.text(c, L.sidebar.text(.noPinnedFolders), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted });
        c.end();
    }
    for (prefs.favorites.items, 0..) |f, i| {
        c.next_key_int = 0x100 + i;
        const tk = theme.tokens(c);
        const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 30 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center, .radius = theme.metrics(c).radius, .control = true }, null);
        const it = c.interact(row, .{ .focusable = true, .keys = true });
        const on = app.paths.pathsEqual(cur, f.path);
        if (on) c.node(row).style.background = tk.sidebar_accent else if (it.hovered) c.node(row).style.background = tk.hover;
        icons.icon(c, "folder", .{ .size = 16, .tone = .folder });
        common.fitText(c, f.label, .{ .size = theme.fontSize(c, 13), .weight = if (on) .medium else .regular }, 170);
        c.end();
        c.describe(it.id, .{ .role = .button, .label = f.label, .selected = on });
        common.tooltip(c, it, f.path, "");
        drag.target(w, c, row, .{ .id = f.path, .kind = .sidebar, .dest_path = f.path, .priority = 20, .rect = undefined });
        shortcutDrag(w, c, row, it, .favorites, f.path, i);
        if (it.clicked) w.tabs.navigate(f.path, null, .{}) catch {};
        if (it.hovered and c.input.right_pressed) openMenu(w, c, f.path);
    }
    c.end();
}

/// Shortcut reordering: a press arms a sidebar drag; while one is active
/// this row is a slot (`zone:index`).
fn shortcutDrag(w: *Win, c: *ui.Context, box: u32, it: ui.Interaction, zone: Zone, path: []const u8, index: usize) void {
    const v = &w.view;
    if (it.pressed and c.input.pressed) {
        v.clearDrag();
        v.drag.pending = true;
        v.drag.from_sidebar = true;
        v.drag.from_zone = zone;
        v.drag.start = c.input.mouse;
        v.drag.label = app.paths.folderTitle(path);
        v.drag.icon = "folder";
        const copy = v.gpa.dupe(u8, path) catch return;
        v.drag.paths.append(v.gpa, copy) catch v.gpa.free(copy);
    }
    if (!v.drag.active or !v.drag.from_sidebar) return;
    const id = c.print("{s}:{d}", .{ @tagName(zone), index });
    drag.target(w, c, box, .{ .id = id, .kind = .sidebar, .dest_path = app.drag_drop.favorites_sentinel, .priority = 40, .rect = undefined });
}

/// A sidebar drag let go on a slot: the shortcut moves there.
pub fn dropShortcut(w: *Win, t: app.drag_drop.Target) bool {
    const v = &w.view;
    if (!v.drag.from_sidebar or v.drag.paths.items.len == 0) return false;
    const colon = std.mem.findScalar(u8, t.id, ':') orelse return false;
    const zone = std.meta.stringToEnum(Zone, t.id[0..colon]) orelse return false;
    const index = std.fmt.parseInt(usize, t.id[colon + 1 ..], 10) catch return false;
    w.ex.prefs.moveSidebarShortcut(v.drag.from_zone, v.drag.paths.items[0], zone, index) catch {};
    w.ex.saveNow();
    return true;
}

fn tags(w: *Win, c: *ui.Context) void {
    const counts = w.ex.tags.counts();
    const cur = w.tabs.currentPath();
    _ = c.open(.{ .width = .fill, .gap = 2, .padding = .{ .bottom = 4 } }, "tags");
    inline for (comptime std.enums.values(app.tags.Color), 0..) |col, i| {
        c.next_key_int = 0x200 + i;
        const tk = theme.tokens(c);
        const path = app.paths.tag_prefix ++ @tagName(col);
        const row = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 30 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center, .radius = theme.metrics(c).radius, .control = true }, null);
        const it = c.interact(row, .{ .focusable = true, .keys = true });
        const on = std.mem.eql(u8, cur, path);
        if (on) c.node(row).style.background = tk.sidebar_accent else if (it.hovered) c.node(row).style.background = tk.hover;
        icons.tagDot(c, @fromBackingInt(@as(u3, @intCast(@backingInt(col)))), 9);
        ui.text(c, labels.tagName(col), .{ .size = theme.fontSize(c, 13) });
        ui.spacer(c);
        const n = counts.get(col);
        if (n > 0) ui.text(c, c.print("{d}", .{n}), .{ .size = theme.fontSize(c, 11), .color = c.theme.muted });
        c.end();
        drag.target(w, c, row, .{ .id = path, .kind = .tag, .dest_path = @tagName(col), .priority = 22, .rect = undefined });
        if (it.clicked) w.tabs.navigate(path, null, .{}) catch {};
    }
    c.end();
}

fn driveRow(w: *Win, c: *ui.Context, d: app.shared.Drive, on: bool) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .width = .fill, .padding = .xy(10, 5), .gap = 4, .radius = theme.metrics(c).radius, .control = true }, null);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    if (on) c.node(box).style.background = tk.sidebar_accent else if (it.hovered) c.node(box).style.background = tk.hover;
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 10, .align_items = .center }, null);
    icons.icon(c, "hard-drive", .{ .size = 16, .tone = .muted });
    const name = if (d.label.len > 0) c.print("{s} ({s})", .{ d.label, std.mem.trimEnd(u8, d.path, "\\/") }) else d.path;
    common.fitText(c, name, .{ .size = theme.fontSize(c, 13), .weight = if (on) .medium else .regular }, 170);
    c.end();
    if (d.total_bytes > 0) {
        const used: f32 = 1 - @as(f32, @floatCast(@as(f64, @floatFromInt(d.free_bytes)) / @as(f64, @floatFromInt(d.total_bytes))));
        _ = c.open(.{ .width = .fill, .padding = .{ .left = 26 }, .gap = 3 }, null);
        feedback.bar(c, used, used >= 0.9);
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        ui.text(c, L.home.t(c, .freeOf, .{ .free = app.format.bytes(&b1, d.free_bytes), .total = app.format.bytes(&b2, d.total_bytes) }), .{ .size = theme.fontSize(c, 11), .color = th.muted });
        c.end();
    }
    c.end();
    c.describe(it.id, .{ .role = .button, .label = name, .selected = on });
    drag.target(w, c, box, .{ .id = d.path, .kind = .sidebar, .dest_path = d.path, .priority = 20, .rect = undefined });
    if (it.clicked) w.tabs.navigate(d.path, null, .{}) catch {};
    if (it.hovered and c.input.right_pressed) openMenu(w, c, d.path);
}

fn shortcutMenu(w: *Win, c: *ui.Context) void {
    const v = &w.view;
    const m = ui.menu(c, &v.sidebar_menu) orelse return;
    defer m.end();
    const path = c.alloc().dupe(u8, v.sidebar_menu_path.items) catch return;
    if (path.len == 0) return;
    const prefs = &w.ex.prefs;
    if (m.item(L.common.text(.open), .{ .icon = "folder-open" })) w.tabs.navigate(path, null, .{}) catch {};
    if (m.item(L.common.text(.openInNewTab), .{ .icon = "plus" })) glue.actions.openInNewTab(w, path);
    if (m.item(L.common.text(.openInNewWindow), .{ .icon = "app-window" })) w.ex.openWindow(.{ .initial_path = path }) catch {};
    const in_grid = for (prefs.quick_grid.items) |f| {
        if (std.mem.eql(u8, f.path, path)) break true;
    } else false;
    const fav = prefs.isFavorite(path);
    if (in_grid or fav) m.separator();
    if (in_grid and m.item(L.sidebar.text(.moveToFavorites), .{})) {
        prefs.moveSidebarShortcut(.grid, path, .favorites, prefs.favorites.items.len) catch {};
        w.ex.saveNow();
    }
    if (fav and m.item(L.sidebar.text(.moveToIconGrid), .{})) {
        prefs.moveSidebarShortcut(.favorites, path, .grid, prefs.quick_grid.items.len) catch {};
        w.ex.saveNow();
    }
    if (fav and m.item(L.commandBar.text(.unpinFromFavorites), .{ .icon = "pin-off" })) glue.actions.toggleFavorite(w, path);
    if (m.item(L.common.text(.copyPath), .{ .icon = "copy" })) w.ex.copyText(path);
    if (prefs.disk_tree_enabled and !app.paths.isNonDirectoryPath(path)) {
        if (m.item(L.fileList.text(.analyzeFolderSpaceMenu), .{ .icon = "chart-pie" })) glue.actions_extra.openDiskTree(w, path);
    }
}

test {
    _ = @import("sidebar_test.zig");
}
