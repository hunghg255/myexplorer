//! The file panes: one, or two side by side (dual pane) with headers. Each
//! shows its state (loading, error, empty, no match) or its entries in the
//! folder's view mode; the Home view replaces a pane at `home://`.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const labels = @import("../shell/labels.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const PaneId = app.pane.PaneId;

pub const details = @import("details.zig");
pub const grid = @import("grid.zig");
pub const columns = @import("columns.zig");
pub const home = @import("home.zig");
pub const details_pane = @import("details_pane.zig");
pub const drag = @import("drag.zig");
pub const select = @import("select.zig");
pub const menus = @import("menus.zig");
pub const entry = @import("entry.zig");

test {
    _ = @import("menus_test.zig");
}

pub fn view(w: *Win, c: *ui.Context) void {
    const ts = &w.tabs;
    const tab = ts.activeTab();
    if (!tab.dual_pane) {
        if (app.paths.isHomeView(tab.left.path) and !ts.isGlobalSearch(.left)) return home.view(w, c);
        return pane(w, c, .left, false);
    }
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .fill }, "dual");
    pane(w, c, .left, true);
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = theme.tokens(c).sidebar_border }, .none, null);
    pane(w, c, .right, true);
    c.end();
}

fn pane(w: *Win, c: *ui.Context, id: PaneId, dual: bool) void {
    const th = c.theme;
    const ts = &w.tabs;
    const path = ts.paneState(id).path;
    const active = ts.activePane() == id;
    const box = c.open(.{ .width = .fill, .min_width = 0, .height = .fill, .background = th.surface.alpha(theme.active(c).materials.surface) }, if (id == .left) "pane-left" else "pane-right");
    defer c.end();
    if (dual) header(w, c, id, active);
    if (!app.paths.isNonDirectoryPath(path)) drag.target(w, c, box, .{ .id = if (id == .left) "pane:left" else "pane:right", .kind = .pane, .dest_path = path, .priority = 10, .rect = undefined });
    if (dual and app.paths.isHomeView(path)) {
        home.view(w, c);
        return;
    }
    content(w, c, id);
    menus.view(w, c, id);
}

fn content(w: *Win, c: *ui.Context, id: PaneId) void {
    const ts = &w.tabs;
    const pv = &ts.views[@backingInt(id)];
    const pane_state = ts.paneState(id);
    const list = ts.visibleEntries(id);
    const in_archive = app.paths.isArchiveView(pane_state.path);
    if (in_archive) archiveBanner(w, c, id);
    if (pv.state == .failed and pv.listing == null) {
        if (in_archive and glue.archive_ops.isPasswordError(pv.error_message orelse "")) {
            const wrong = std.mem.eql(u8, pv.error_message.?, "InvalidPassword");
            return state(w, c, id, "lock", if (wrong) L.dialogs.text(.wrongPasswordTitle) else L.dialogs.text(.encryptedArchiveTitle), L.dialogs.text(.encryptedArchiveDesc), .unlock);
        }
        return state(w, c, id, "alert-circle", L.fileList.text(.couldNotOpenFolder), glue.native_errors.shown(pv.error_message orelse ""), .retry);
    }
    if (pv.listing == null and pv.loading()) {
        // Slow loads show after a moment.
        const since = w.loading_since[@backingInt(id)];
        if (w.ex.now() - since < 180) {
            c.animationFrame();
            return;
        }
        return state(w, c, id, "loader-circle", L.fileList.text(.loadingFolder), "", .none);
    }
    if (list.len == 0 and pv.listing != null) {
        if (pane_state.search_query.len > 0) return state(w, c, id, "search", L.fileList.t(c, .noMatchingItems, .{ .query = pane_state.search_query }), L.fileList.text(.noMatchingItemsDesc), .clear_filter);
        if (in_archive) return state(w, c, id, "file-archive", L.fileList.text(.emptyArchiveFolder), L.fileList.text(.emptyArchiveFolderDesc), .none);
        return state(w, c, id, "folder-open", L.fileList.text(.emptyFolder), L.fileList.text(.emptyFolderDesc), if (app.paths.isNonDirectoryPath(pane_state.path)) .none else .new_folder);
    }
    const lay = ts.layout(id);
    const mode = if (lay.view_mode == .columns and (ts.activeTab().dual_pane or ts.isGlobalSearch(id) or app.paths.isArchiveView(pane_state.path))) .details else lay.view_mode;
    switch (mode) {
        .details => details.view(w, c, id),
        .grid => grid.view(w, c, id),
        .columns => columns.view(w, c, id),
    }
}

/// An archive view's strip: the archive's name and folder inside, unlock
/// when it needs a password (exit and extract live in the command bar).
fn archiveBanner(w: *Win, c: *ui.Context, id: PaneId) void {
    const th = c.theme;
    var buf: [4096]u8 = undefined;
    const a = glue.archive_ops.currentArchive(w, id, &buf) orelse return;
    const pv = &w.tabs.views[@backingInt(id)];
    const locked = pv.state == .failed and glue.archive_ops.isPasswordError(pv.error_message orelse "");
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .padding = .xy(12, 6), .align_items = .center, .background = th.accent.alpha(0.06) }, "archive-banner");
    icons.icon(c, "file-archive", .{ .size = 15, .tone = .archive });
    _ = c.open(.{ .grow = 1 }, null);
    const inner = glue.archive_ops.innerOf(w.tabs.paneState(id).path) orelse "";
    common.fitText(c, if (inner.len > 0) c.print("{s}  ›  {s}", .{ app.paths.folderTitle(a), inner }) else app.paths.folderTitle(a), .{ .size = theme.fontSize(c, 13), .weight = .semibold }, 600);
    c.end();
    if (inner.len == 0) ui.text(c, L.fileList.text(.archiveRootReadOnly), .{ .size = theme.fontSize(c, 11), .color = th.muted });
    _ = c.open(.{ .direction = .row, .gap = 6 }, "archive-banner-actions");
    if (locked and ui.button(c, L.dialogs.text(.unlockAction), .{ .size = 12, .icon = "lock" }).clicked) {
        glue.archive_ops.unlock(w, a, std.mem.eql(u8, pv.error_message.?, "InvalidPassword"));
    }
    c.end();
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
}

const StateAction = enum { none, retry, clear_filter, new_folder, unlock };

/// An empty state: icon, title, description, one action.
fn state(w: *Win, c: *ui.Context, id: PaneId, icon: []const u8, title: []const u8, desc: []const u8, action: StateAction) void {
    const th = c.theme;
    const p = &w.view.panes[@backingInt(id)];
    const box = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 8, .padding = .all(24) }, "pane-state");
    const it = c.interact(box, .{});
    icons.icon(c, icon, .{ .size = 40, .tone = .muted });
    ui.text(c, title, .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    if (desc.len > 0) common.centeredText(c, desc, .{ .size = theme.fontSize(c, 13), .color = th.muted }, @max(120, @min(420, (if (c.rects.get(it.id)) |r| r.w else c.size.w) - 48)));
    const ts = &w.tabs;
    switch (action) {
        .none => {},
        .retry => {
            _ = c.open(.{ .direction = .row, .gap = 8, .padding = .{ .top = 6 } }, null);
            if (ui.button(c, L.common.text(.retry), .{ .size = 13, .variant = .primary }).clicked) ts.bumpRefreshTick(id);
            if (ui.button(c, L.fileList.text(.goHome), .{ .size = 13 }).clicked) ts.navigate(app.paths.home_view, id, .{}) catch {};
            c.end();
        },
        .clear_filter => if (ui.button(c, L.common.text(.clearFilter), .{ .size = 13 }).clicked) {
            w.view.search.clear();
            ts.clearSearch(id) catch {};
        },
        .unlock => if (ui.button(c, L.dialogs.text(.enterPasswordAction), .{ .size = 13, .variant = .primary, .icon = "lock" }).clicked) {
            var buf: [4096]u8 = undefined;
            const pv = &ts.views[@backingInt(id)];
            const wrong = std.mem.eql(u8, pv.error_message orelse "", "InvalidPassword");
            if (glue.archive_ops.currentArchive(w, id, &buf)) |a| glue.archive_ops.unlock(w, a, wrong);
        },
        .new_folder => if (ui.button(c, L.commandBar.text(.newFolderEllipsis), .{ .size = 13, .icon = "folder-plus" }).clicked) {
            ts.setActivePane(id);
            w.ui.openNewEntryDialog(ts.paneState(id).path, true) catch {};
        },
    }
    c.end();
    if (it.pressed and c.input.pressed) {
        ts.setActivePane(id);
        ts.setKeyboardZone(.files);
    }
    if (it.hovered and c.input.right_pressed and !app.paths.isNonDirectoryPath(ts.paneState(id).path)) {
        c.input.right_pressed = false;
        p.blank_menu.openAt(c.input.mouse);
    }
}

/// A dual pane's header: back, up, home, the folder's title, view toggle,
/// sync to the other pane, swap, close the second pane.
fn header(w: *Win, c: *ui.Context, id: PaneId, active: bool) void {
    const th = c.theme;
    const m = theme.metrics(c);
    const ts = &w.tabs;
    const path = ts.paneState(id).path;
    const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.pane_header }, .padding = .xy(6, 0), .gap = 2, .align_items = .center, .background = if (active) th.accent.alpha(0.08) else th.background.alpha(0.4) }, "pane-header");
    const it = c.interact(box, .{});
    if (active) _ = c.leaf(.{ .absolute = true, .offset = .{ .x = 0, .y = 0 }, .width = .fill, .height = .{ .px = 2 }, .background = th.accent }, .none, "active-edge");
    const sm: common.IconButtonOptions = .{ .size = 24, .icon_size = 14 };
    // No i18n key names the sides yet (reported); VeloFiles passed these too.
    const side = if (id == .left) "Left" else "Right";
    var o = sm;
    o.label = L.fileList.t(c, .paneBack, .{ .pane = side });
    o.disabled = !ts.canGoBack(id);
    if (common.iconButton(c, "arrow-left", o).clicked) ts.goBack(id) catch {};
    o = sm;
    o.label = L.fileList.t(c, .paneUp, .{ .pane = side });
    o.disabled = !ts.canGoUp(id);
    if (common.iconButton(c, "arrow-up", o).clicked) ts.goUp(id) catch {};
    o = sm;
    o.label = L.fileList.t(c, .paneHome, .{ .pane = side });
    if (common.iconButton(c, "home", o).clicked) ts.navigate(app.paths.home_view, id, .{}) catch {};
    const lk = labels.look(path);
    icons.icon(c, lk.icon, .{ .size = 14, .tone = lk.tone });
    _ = c.open(.{ .grow = 1, .padding = .xy(4, 0) }, null);
    common.fitText(c, paneCrumb(c, path), .{ .size = theme.fontSize(c, 13), .weight = if (active) .semibold else .medium, .color = if (active) th.text else th.muted }, 400);
    c.end();
    const lay = ts.layout(id);
    o = sm;
    o.label = (if (lay.view_mode == .grid) L.fileList.text(.switchPaneDetails) else L.fileList.text(.switchPaneGrid));
    if (common.iconButton(c, if (lay.view_mode == .grid) "list" else "layout-grid", o).clicked) {
        w.ex.layouts.setViewMode(path, if (lay.view_mode == .grid) .details else .grid) catch {};
    }
    o = sm;
    o.label = (if (id == .left) L.fileList.text(.syncLeftToRight) else L.fileList.text(.syncRightToLeft));
    if (common.iconButton(c, if (id == .left) "arrow-right" else "arrow-left", o).clicked) ts.syncPaneToOther(id) catch {};
    o = sm;
    o.label = L.fileList.text(.swapPanes);
    if (common.iconButton(c, "arrow-left-right", o).clicked) ts.swapDualPanes();
    if (id == .right) {
        o = sm;
        o.label = L.fileList.text(.detachRightPane);
        if (common.iconButton(c, "external-link", o).clicked) _ = ts.splitPaneToNewTab(.right, null) catch {};
        o = sm;
        o.label = L.fileList.text(.closeSecondPane);
        if (common.iconButton(c, "x", o).clicked) ts.toggleDualPane() catch {};
    }
    c.end();
    if (it.pressed and c.input.pressed) {
        if (!active) ts.setActivePane(id);
        // Dragged: onto the tab bar detaches, onto the other half swaps.
        @import("../shell/tab_drag.zig").pressHeader(w, c, id);
    }
}

/// The last two segments of a path ("…\parent\folder").
fn paneCrumb(c: *ui.Context, path: []const u8) []const u8 {
    if (app.paths.isNonDirectoryPath(path)) return labels.pathTitle(c, path);
    const parent = app.paths.parentDir(path) orelse return path;
    if (parent.len == 0 or std.mem.eql(u8, parent, path)) return path;
    const sep: []const u8 = if (std.mem.findScalar(u8, path, '\\') != null) "\\" else "/";
    return c.print("…{s}{s}{s}{s}", .{ sep, app.paths.folderTitle(parent), sep, app.paths.folderTitle(path) });
}
