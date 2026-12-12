//! The window's keyboard shortcuts (docs/port/ui-keymaps.md). Runs after
//! the views built, so that focused widgets (text fields, menus, dialogs,
//! the file lists' arrows) took their keys first.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const Win = glue.Win;
const actions = glue.actions;
const trash_view = @import("../trash/trash.zig");
const files_menu = @import("../files/shell_menu.zig");

fn sc(c: *ui.Context, key: u21, mods: struct { cmd: bool = false, alt: bool = false, shift: bool = false }) bool {
    return c.shortcut(.{ .key = key, .cmd = mods.cmd, .alt = mods.alt, .shift = mods.shift });
}

/// A modal (dialog, conflict, confirm, Quick Look, the launcher) is open:
/// only it takes keys.
fn modal(w: *Win) bool {
    if (w.ex.services) |s| if (s.search.launcher.open and !w.ex.prefs.floating_launcher) return true;
    return w.confirm != null or w.ui.dialog != null or w.ui.conflict != null or w.ui.properties != null or
        w.ui.quick_look != null or w.recycle_fallback != null or w.trash.confirm != .none;
}

pub fn handle(w: *Win, c: *ui.Context) void {
    if (modal(w)) return;
    const ts = &w.tabs;
    const ex = w.ex;
    const S = ui.Shortcut;
    // Always (even in a text field).
    if (sc(c, 'l', .{ .cmd = true })) {
        ts.setEditingPath(true);
        w.view.crumbs.startEdit(if (app.paths.isNonDirectoryPath(ts.currentPath())) "" else ts.currentPath());
        return;
    }
    if (sc(c, 'f', .{ .cmd = true })) {
        w.view.search_focus = true;
        return;
    }
    // Window level.
    if (sc(c, ' ', .{ .alt = true })) {
        if (ex.services) |s| s.toggleLauncher(w);
        return;
    }
    if (sc(c, S.left, .{ .alt = true })) return ts.goBack(null) catch {};
    if (sc(c, S.right, .{ .alt = true })) return ts.goForward(null) catch {};
    if (sc(c, S.up, .{ .alt = true })) return ts.goUp(null) catch {};
    if (c.input.key == .f5 or sc(c, 'r', .{ .cmd = true })) {
        c.input.key = null;
        c.changed = true;
        ts.refresh();
        ex.refreshDrives();
        return;
    }
    if (sc(c, 'n', .{ .cmd = true })) return ex.openWindow(.{}) catch {};
    if (sc(c, 't', .{ .cmd = true, .shift = true })) return ts.reopenClosedTab() catch {};
    if (sc(c, 't', .{ .cmd = true })) return ts.openNewTab(null, null) catch {};
    if (sc(c, 'w', .{ .cmd = true })) {
        if (ts.tabs.items.len == 1 and ex.wins.items.len > 1) return ex.requestClose(w);
        return ts.closeTab(ts.active_tab_id) catch {};
    }
    if (sc(c, 'k', .{ .cmd = true })) {
        if (!ex.prefs.quick_search_enabled) return;
        ts.setSearchScope(.global, null);
        w.view.search_focus = true;
        return;
    }
    if (sc(c, 'n', .{ .cmd = true, .shift = true })) {
        if (!app.paths.isNonDirectoryPath(ts.currentPath())) w.ui.openNewEntryDialog(ts.currentPath(), true) catch {};
        return;
    }
    if (sc(c, ',', .{ .cmd = true })) return ts.openSettings() catch {};
    if (sc(c, 'p', .{ .alt = true, .shift = true })) return ts.toggleDualPane() catch {};
    if (app.paths.isTrashView(ts.currentPath())) return trash_view.keys(w, c);
    if (c.input.key == .escape) return escape(w, c);
    // Not while editing text or renaming.
    if (c.text_had_keys or ts.editing_path or w.ui.inline_rename != null) return;
    if (sc(c, '`', .{ .cmd = true })) {
        const dir = ts.currentPath();
        if (!app.paths.isNonDirectoryPath(dir)) glue.shell_actions.openInTerminal(w, dir);
        return;
    }
    if (c.input.key == .f2) {
        c.input.key = null;
        c.changed = true;
        return glue.actions_extra.rename(w);
    }
    if (sc(c, S.enter, .{ .alt = true })) return glue.props.openSelection(w);
    if (sc(c, 's', .{ .alt = true, .shift = true })) return glue.actions_extra.toggleShelf(w);
    if (sc(c, 'c', .{ .cmd = true, .shift = true })) return actions.copyPaths(w);
    if (sc(c, 'c', .{ .cmd = true })) return actions.setClipboard(w, .copy);
    if (sc(c, 'x', .{ .cmd = true })) return actions.setClipboard(w, .cut);
    if (sc(c, 'v', .{ .cmd = true })) return actions.paste(w);
    if (sc(c, 'z', .{ .cmd = true, .shift = true }) or sc(c, 'y', .{ .cmd = true })) return actions.undoRedo(w, .redo);
    if (sc(c, 'z', .{ .cmd = true })) return actions.undoRedo(w, .undo);
    if (sc(c, 'a', .{ .cmd = true })) return ts.selectAll() catch {};
    if (sc(c, S.delete, .{ .shift = true })) return glue.trash_ops.deleteSelection(w, true);
    if (c.input.key == .delete) {
        c.input.key = null;
        c.changed = true;
        return glue.trash_ops.deleteSelection(w, false);
    }
    if (!canNavigateFileList(w)) return;
    if (c.input.key == .f10 and c.input.shift) {
        c.input.key = null;
        c.changed = true;
        return nativeMenu(w, c);
    }
    if (sc(c, ' ', .{}) or std.mem.eql(u8, c.input.chars, " ")) {
        c.input.chars = "";
        c.changed = true;
        const e = ts.primarySelectedEntry() orelse return;
        if (app.ui_state.quickLookDisabled(e)) return;
        return w.ui.toggleQuickLook(e) catch {};
    }
    if (c.input.key == .backspace) {
        c.input.key = null;
        c.changed = true;
        return ts.goUp(null) catch {};
    }
    if (c.input.key == .tab and ts.activeTab().dual_pane) {
        c.input.key = null;
        c.changed = true;
        ts.switchActivePane();
        ts.requestPaneFocus();
        return;
    }
}

/// Shift+F10: the native Windows menu of the selection, else of the folder.
fn nativeMenu(w: *Win, c: *ui.Context) void {
    const ts = &w.tabs;
    const sel = ts.currentPane().selected.items;
    if (sel.len > 0) return files_menu.native(w, sel, false);
    _ = c;
    files_menu.native(w, &.{ts.currentPath()}, true);
}

pub fn canNavigateFileList(w: *Win) bool {
    const ts = &w.tabs;
    if (modal(w) or w.ui.inline_rename != null or ts.editing_path) return false;
    const path = ts.currentPath();
    if (app.paths.isVirtualView(path) and !ts.isGlobalSearch(null)) return false;
    return ts.keyboard_zone == .files;
}

/// The Escape chain: the first that applies wins.
fn escape(w: *Win, c: *ui.Context) void {
    const ts = &w.tabs;
    const take = struct {
        fn f(cx: *ui.Context) void {
            cx.input.key = null;
            cx.changed = true;
        }
    }.f;
    if (w.ui.inline_rename != null) {
        take(c);
        w.ui.cancelInlineRename();
        return;
    }
    if (w.view.drag.active or w.view.drag.pending) {
        take(c);
        w.view.clearDrag();
        return;
    }
    if (ts.editing_path) {
        take(c);
        ts.setEditingPath(false);
        w.view.crumbs.stopEdit();
        return;
    }
    if (ts.currentPane().search_query.len > 0) {
        take(c);
        w.view.search.clear();
        ts.clearSearch(null) catch {};
        return;
    }
    if (ts.currentPane().selected.items.len > 0) {
        take(c);
        ts.clearSelection(null);
    }
}
