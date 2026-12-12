//! A pane's context menus: one for the chosen entries, one for blank space.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const labels = @import("../shell/labels.zig");
const command_bar = @import("../shell/command_bar.zig");
const select = @import("select.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const actions = glue.actions;
const PaneId = app.pane.PaneId;

pub fn view(w: *Win, c: *ui.Context, id: PaneId) void {
    entryMenu(w, c, id);
    blankMenu(w, c, id);
}

fn entryMenu(w: *Win, c: *ui.Context, id: PaneId) void {
    const p = &w.view.panes[@backingInt(id)];
    const m = ui.menu(c, &p.entry_menu) orelse return;
    defer m.end();
    const ts = &w.tabs;
    const chosen = select.chosen(w, c, id);
    if (chosen.len == 0) return;
    const one = chosen.len == 1;
    const first = chosen[0];
    const archive = app.paths.isArchiveView(ts.paneState(id).path);
    const dual = ts.activeTab().dual_pane;
    if (m.item(L.common.text(.open), .{ .icon = if (first.is_dir) "folder-open" else "external-link", .shortcut = "Enter" })) actions.openEntry(w, first, id);
    if (first.is_dir) {
        if (m.item(L.common.text(.openInNewTab), .{ .icon = "plus" })) for (chosen) |e| if (e.is_dir) actions.openInNewTab(w, e.path);
        if (one and m.item(L.common.text(.openInNewWindow), .{ .icon = "app-window" })) w.ex.openWindow(.{ .initial_path = first.path }) catch {};
    }
    m.separator();
    if (!archive and m.item(L.common.text(.cut), .{ .icon = "scissors", .shortcut = labels.shortcutLabel("⌘X") })) actions.setClipboard(w, .cut);
    if (m.item(L.common.text(.copy), .{ .icon = "copy", .shortcut = labels.shortcutLabel("⌘C") })) actions.setClipboard(w, .copy);
    if (first.is_dir and one and w.ex.clipboard.hasPasteable() and !archive) {
        if (m.item(L.common.text(.pasteHere), .{ .icon = "clipboard-paste" })) pasteInto(w, first.path);
    }
    if (!archive and m.item(L.common.text(.rename), .{ .icon = "pencil", .shortcut = "F2" })) actions.startRename(w);
    if (m.item(if (first.is_dir and one) L.common.text(.copyFolderPath) else L.common.text(.copyPath), .{ .icon = "copy", .shortcut = labels.shortcutLabel("⇧⌘C") })) actions.copyPaths(w);
    if (m.item(L.shelf.text(.addToShelf), .{ .icon = "inbox" })) actions.addToShelf(w);
    if (w.ex.prefs.file_tags_enabled and !archive) if (m.submenu(L.common.text(.tags))) |sub| {
        command_bar.tagItems(w, sub);
        sub.end();
    };
    if (first.is_dir and !archive) {
        const fav = w.ex.prefs.isFavorite(first.path);
        if (m.item((if (fav) L.commandBar.text(.unpinFromFavorites) else L.commandBar.text(.pinToFavorites)), .{ .icon = if (fav) "pin-off" else "pin" })) {
            if (fav) actions.toggleFavorite(w, first.path) else actions.pinSelection(w);
        }
    }
    if (dual and !archive) {
        m.separator();
        if (m.item(L.fileList.text(.copyToOtherPane), .{ .icon = "copy" })) actions.toOtherPane(w, id, .copy);
        if (m.item(L.fileList.text(.moveToOtherPane), .{ .icon = "folder-input" })) actions.toOtherPane(w, id, .move);
    }
    m.separator();
    if (m.item(L.common.text(.properties), .{ .icon = "info", .shortcut = labels.shortcutLabel("⌥↩") })) {
        // The properties dialog is not built yet: the details pane shows the facts.
        if (!w.ex.prefs.details_open) w.ex.prefs.toggleDetailsPane();
    }
    if (!archive and m.item(L.common.text(.deletePermanentlyEllipsis), .{ .icon = "trash-2", .shortcut = labels.shortcutLabel("⇧Del") })) actions.requestDelete(w);
}

fn pasteInto(w: *Win, dir: []const u8) void {
    const clip = &w.ex.clipboard;
    if (!clip.hasPasteable()) return;
    const cut = clip.mode == .cut;
    actions.startTransfer(w, if (cut) .move else .copy, clip.paths.items, dir, cut);
}

fn blankMenu(w: *Win, c: *ui.Context, id: PaneId) void {
    const p = &w.view.panes[@backingInt(id)];
    const m = ui.menu(c, &p.blank_menu) orelse return;
    defer m.end();
    const ts = &w.tabs;
    const path = ts.paneState(id).path;
    const real = !app.paths.isNonDirectoryPath(path);
    if (m.submenu(L.commandBar.text(.view))) |sub| {
        command_bar.viewItems(w, sub, id);
        sub.end();
    }
    if (m.submenu(L.commandBar.text(.sort))) |sub| {
        command_bar.sortItems(w, sub, id);
        sub.end();
    }
    m.separator();
    if (real) {
        if (m.item(L.commandBar.text(.newFolderEllipsis), .{ .icon = "folder-plus", .shortcut = labels.shortcutLabel("⇧⌘N") })) {
            ts.setActivePane(id);
            w.ui.openNewEntryDialog(path, true) catch {};
        }
        if (m.item(L.commandBar.text(.newTextFileEllipsis), .{ .icon = "file-plus" })) {
            ts.setActivePane(id);
            w.ui.openNewEntryDialog(path, false) catch {};
        }
        if (m.item(L.common.text(.pasteHere), .{ .icon = "clipboard-paste", .disabled = !w.ex.clipboard.hasPasteable() })) {
            ts.setActivePane(id);
            actions.paste(w);
        }
        m.separator();
    }
    if (m.item(L.common.text(.refresh), .{ .icon = "refresh-cw", .shortcut = "F5" })) ts.bumpRefreshTick(id);
    if (real and m.item(L.common.text(.copyFolderPath), .{ .icon = "copy" })) w.ex.copyText(path);
}
