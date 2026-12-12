//! TopTabTitleBar: the sidebar toggle, the tab strip (select, close, new,
//! pin, reorder, context menu, drag out to detach) and room for the
//! window's caption buttons. The empty part moves the window.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const common = @import("../widgets/common.zig");
const tab_strip = @import("../widgets/tab_strip.zig");
const labels = @import("labels.zig");
const tab_drag = @import("tab_drag.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;

/// Room for the caption buttons when no native window says (tests).
const caption_fallback: f32 = 138;

fn captionRoom(w: *Win) f32 {
    const n = w.native orelse return caption_fallback;
    const win: *myzig.Window = @ptrCast(@alignCast(n));
    const area = win.titleBar();
    return @floatCast(area.right);
}

pub fn view(w: *Win, c: *ui.Context) void {
    const m = theme.metrics(c);
    const ts = &w.tabs;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.title_bar }, .align_items = .center }, "title-bar");
    defer c.end();
    _ = c.open(.{ .padding = .{ .left = 8, .top = 4 } }, "sidebar-toggle");
    const open = w.ex.prefs.sidebar_open;
    if (common.iconButton(c, "panel-left", .{ .size = 28, .icon_size = 16, .selected = open, .label = (if (open) L.tabs.text(.hideSidebar) else L.tabs.text(.showSidebar)) }).clicked) {
        w.ex.prefs.toggle(.sidebar_open);
    }
    c.end();

    const split_id: ?u32 = switch (w.view.tab_drag.tab_target) {
        .split => |id| id,
        else => null,
    };
    w.view.tab_drag.bar_bottom = m.title_bar;
    const list = c.alloc().alloc(tab_strip.Tab, ts.tabs.items.len) catch return;
    var active: usize = 0;
    for (ts.tabs.items, list, 0..) |*t, *o, i| {
        const titles = ts.title(t.id);
        const name = if (titles[1]) |r| c.print("{s} | {s}", .{ labels.title(c, titles[0]), labels.title(c, r) }) else labels.title(c, titles[0]);
        const lk = labels.look(t.activePath());
        o.* = .{
            .title = name,
            .icon = if (t.dual_pane) "columns-2" else lk.icon,
            .tone = if (t.dual_pane) .primary else lk.tone,
            .pinned = t.pinned,
            .closable = ts.tabs.items.len > 1,
            .drop_hover = w.view.hovered(c.print("tab:{d}", .{t.id})) or split_id == t.id,
            .key = t.id,
        };
        if (t.id == ts.active_tab_id) active = i;
    }
    const r = tab_strip.tabStrip(c, &w.view.strip, list, active, .{
        .height = m.title_bar,
        .new_tab_label = L.tabs.text(.newTab),
        .new_tab_shortcut = labels.shortcutLabel("⌘T"),
        .close_label = L.tabs.text(.closeTab),
        .unpin_label = L.tabs.text(.unpinTab),
        .split_target = tab_drag.splitIndex(w),
    });
    // A drop onto a tab or the workspace (dual pane) is handled there.
    const handled = tab_drag.followTab(w, c, r.drag);
    if (r.selected) |i| ts.selectTab(ts.tabs.items[i].id);
    if (r.closed) |i| ts.closeTab(ts.tabs.items[i].id) catch {};
    if (r.unpinned) |i| ts.togglePinTab(ts.tabs.items[i].id);
    if (r.new_tab) ts.openNewTab(null, null) catch {};
    if (r.moved) |mv| if (!handled and mv.from < ts.tabs.items.len) ts.reorderTab(ts.tabs.items[mv.from].id, mv.to);
    if (r.menu) |i| {
        w.view.tab_menu_for = ts.tabs.items[i].id;
        w.view.tab_menu.openAt(r.menu_at);
    }
    if (r.drag) |d| if (!handled and d.released and d.outside and d.pos.y > m.title_bar + 24 and d.index < ts.tabs.items.len) detach(w, ts.tabs.items[d.index].id);
    _ = c.leaf(.{ .width = .{ .px = captionRoom(w) } }, .none, "caption-room");
    tabMenu(w, c);
}

/// Moves tab `id` to a new window (a drag out of the strip, the menu).
pub fn detach(w: *Win, id: u32) void {
    if (w.tabs.tabs.items.len <= 1) return;
    const new_id = (app.windows.moveTabToNewWindow(&w.ex.registry, &w.tabs, id, null) catch return) orelse return;
    if (w.ex.hooks.open_window) |f| f(w.ex.hooks.ctx, new_id) else _ = w.ex.attachWindow(new_id) catch {};
}

fn tabMenu(w: *Win, c: *ui.Context) void {
    const ts = &w.tabs;
    const m = ui.menu(c, &w.view.tab_menu) orelse return;
    defer m.end();
    const id = w.view.tab_menu_for orelse return;
    const idx = ts.tabIndex(id) orelse return;
    const t = &ts.tabs.items[idx];
    const many = ts.tabs.items.len > 1;
    if (t.dual_pane) {
        if (m.item(L.tabs.text(.splitIntoSeparate), .{ .icon = "columns-2" })) _ = ts.splitPaneToNewTab(.right, id) catch {};
    }
    if (m.item((if (t.pinned) L.tabs.text(.unpinTab) else L.tabs.text(.pinTab)), .{ .icon = if (t.pinned) "pin-off" else "pin" })) ts.togglePinTab(id);
    if (m.item(L.tabs.text(.duplicateTab), .{ .icon = "copy" })) ts.duplicateTab(id) catch {};
    if (many and m.item(L.tabs.text(.moveToNewWindow), .{ .icon = "external-link" })) detach(w, id);
    m.separator();
    if (m.item(L.tabs.text(.reopenClosedTab), .{ .shortcut = labels.shortcutLabel("⇧⌘T"), .disabled = !ts.canReopenClosedTab() })) ts.reopenClosedTab() catch {};
    if (m.item(L.tabs.text(.closeTab), .{ .shortcut = labels.shortcutLabel("⌘W"), .disabled = !many })) ts.closeTab(id) catch {};
    if (m.item(L.tabs.text(.closeOtherTabs), .{ .disabled = !many })) ts.closeOtherTabs(id) catch {};
    if (m.item(L.tabs.text(.closeTabsToLeft), .{ .disabled = idx == 0 })) ts.closeTabsToLeft(id) catch {};
    if (m.item(L.tabs.text(.closeTabsToRight), .{ .disabled = idx + 1 >= ts.tabs.items.len })) ts.closeTabsToRight(id) catch {};
    if (m.item(L.tabs.text(.closeAllTabs), .{})) ts.closeAllTabs() catch {};
}
