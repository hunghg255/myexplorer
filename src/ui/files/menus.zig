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
const shell_menu = @import("shell_menu.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const actions = glue.actions;
const PaneId = app.pane.PaneId;

const sa = glue.shell_actions;

pub fn view(w: *Win, c: *ui.Context, id: PaneId) void {
    entryMenu(w, c, id);
    blankMenu(w, c, id);
}

fn owner(id: PaneId, blank: bool) u32 {
    return 1 + @as(u32, @backingInt(id)) * 2 + @intFromBool(blank);
}

fn entryMenu(w: *Win, c: *ui.Context, id: PaneId) void {
    const p = &w.view.panes[@backingInt(id)];
    const m = ui.menu(c, &p.entry_menu) orelse return shell_menu.ended(w, owner(id, false));
    defer m.end();
    const ts = &w.tabs;
    const chosen = select.chosen(w, c, id);
    if (chosen.len == 0) return;
    var paths: std.ArrayList([]const u8) = .empty;
    for (chosen) |e| paths.append(c.alloc(), e.path) catch {};
    shell_menu.begin(w, owner(id, false), paths.items, false, chosen[0].is_dir);
    const one = chosen.len == 1;
    const first = chosen[0];
    const archive = app.paths.isArchiveView(ts.paneState(id).path);
    const dual = ts.activeTab().dual_pane;
    if (archive) {
        archiveInnerItems(w, m, id, chosen);
        return;
    }
    const browsable = !first.is_dir and app.archive_path.isBrowsable(first.path);
    if (browsable) {
        const label = if (app.archive_path.is3mf(first.path)) L.fileList.text(.browse3mf) else L.fileList.text(.browseArchive);
        if (m.item(label, .{ .icon = "folder-open", .shortcut = "Enter" })) glue.archive_ops.browse(w, first.path, false, id);
        if (m.item(L.fileList.text(.browseInNewTab), .{ .icon = "plus" })) glue.archive_ops.browse(w, first.path, true, id);
        if (m.item(L.common.text(.openWithDefaultApp), .{ .icon = "external-link" })) sa.run(w, .open, first.path);
    } else if (m.item(if (first.is_dir) L.common.text(.open) else L.common.text(.openWithDefaultApp), .{ .icon = if (first.is_dir) "folder-open" else "external-link", .shortcut = "Enter" })) actions.openEntry(w, first, id);
    if (first.is_dir) {
        if (m.item(L.common.text(.openInNewTab), .{ .icon = "plus" })) for (chosen) |e| if (e.is_dir) actions.openInNewTab(w, e.path);
        if (one and m.item(L.common.text(.openInNewWindow), .{ .icon = "app-window" })) w.ex.openWindow(.{ .initial_path = first.path }) catch {};
    }
    if (!app.ui_state.quickLookDisabled(first) and m.item(L.common.text(.quickLook), .{ .icon = "eye", .shortcut = "Space" })) w.ui.openQuickLook(first) catch {};
    launchItems(w, m, id, first, one);
    archiveItems(w, c, m, id, chosen, archive);
    m.separator();
    if (!archive and m.item(L.common.text(.cut), .{ .icon = "scissors", .shortcut = labels.shortcutLabel("⌘X") })) actions.setClipboard(w, .cut);
    if (m.item(L.common.text(.copy), .{ .icon = "copy", .shortcut = labels.shortcutLabel("⌘C") })) actions.setClipboard(w, .copy);
    if (first.is_dir and one and w.ex.clipboard.hasPasteable() and !archive) {
        if (m.item(L.common.text(.pasteHere), .{ .icon = "clipboard-paste" })) pasteInto(w, first.path);
    }
    if (!archive and m.item(L.common.text(.rename), .{ .icon = "pencil", .shortcut = "F2" })) actions.startRename(w);
    if (!archive and !one and m.item(L.common.text(.batchRenameEllipsis), .{ .icon = "pencil" })) glue.actions_extra.openBatchRename(w);
    if (m.item(if (first.is_dir and one) L.common.text(.copyFolderPath) else L.common.text(.copyPath), .{ .icon = "link-2", .shortcut = labels.shortcutLabel("⇧⌘C") })) actions.copyPaths(w);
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
    if (first.is_dir and one and !archive and w.ex.prefs.disk_tree_enabled) {
        if (m.item(L.fileList.text(.analyzeFolderSpaceMenu), .{ .icon = "chart-pie" })) glue.actions_extra.openDiskTree(w, first.path);
    }
    if (!archive and m.item(L.common.text(.properties), .{ .icon = "info", .shortcut = labels.shortcutLabel("⌥↩") })) glue.props.open(w, first);
    if (!archive and m.item(L.common.text(.moveToRecycleBin), .{ .icon = "trash-2", .shortcut = "Del" })) glue.trash_ops.deleteSelection(w, false);
    if (!archive and m.item(L.common.text(.deletePermanentlyEllipsis), .{ .icon = "trash-2", .shortcut = labels.shortcutLabel("⇧Del") })) actions.requestDelete(w);
    if (archive) return;
    m.separator();
    shell_menu.mainRows(w, c, m);
    shell_menu.moreOptions(w, c, m);
}

/// Open with…, run as administrator, wallpaper, file location, terminal,
/// VS Code (VeloFiles' FileListContextMenus + actionsShell).
fn launchItems(w: *Win, m: *ui.MenuPanel, id: PaneId, first: fs.FileEntry, one: bool) void {
    const file = one and !first.is_dir;
    if (!first.is_dir and m.item(L.common.text(.openWith), .{ .icon = "settings" })) sa.run(w, .open_with, first.path);
    if (file and sa.isShortcutExt(first.extension) and m.item(L.fileList.text(.openFileLocation), .{ .icon = "folder-symlink" })) sa.openFileLocation(w, first.path);
    if (file and w.tabs.isGlobalSearch(id) and !sa.isShortcutExt(first.extension) and m.item(L.fileList.text(.openFileLocation), .{ .icon = "folder-open" })) sa.openContainingFolder(w, first.path);
    if (file and sa.isAdminRunnableExt(first.extension) and m.item(L.fileList.text(.runAsAdmin), .{ .icon = "shield" })) sa.run(w, .run_as_admin, first.path);
    if (file and sa.isWallpaperExt(first.extension) and m.item(L.fileList.text(.setDesktopWallpaper), .{ .icon = "image" })) sa.run(w, .wallpaper, first.path);
    if (first.is_dir and one and m.item(L.sidebar.text(.openInTerminal), .{ .icon = "terminal", .shortcut = labels.shortcutLabel("⌘`") })) sa.openInTerminal(w, first.path);
    if (one and m.item(L.common.text(.openInVsCode), .{ .icon = "file-code" })) sa.openInVsCode(w, first.path);
}

/// Browse / extract an archive file, compress the selection, extract
/// the items chosen inside an archive.
fn archiveItems(w: *Win, c: *ui.Context, m: *ui.MenuPanel, id: PaneId, chosen: []const fs.FileEntry, archive: bool) void {
    const ops = glue.archive_ops;
    const first = chosen[0];
    if (archive) return;
    const is_archive = chosen.len == 1 and !first.is_dir and app.archive_path.isBrowsable(first.path);
    m.separator();
    if (is_archive) {
        if (m.item(L.fileList.text(.extractHere), .{ .icon = "file-archive" })) ops.extractEntry(w, first, false, id, null, false);
        if (m.item(L.fileList.t(c, .extractToFolder, .{ .name = app.archive_path.stemName(first.name) }), .{ .icon = "folder-input" })) ops.extractEntry(w, first, true, id, null, false);
        if (m.item(L.fileList.text(.extractToCustom), .{ .icon = "folder-symlink" })) ops.openExtractDialog(w, first, id);
    }
    if (m.item(L.fileList.text(.compressToZip), .{ .icon = "file-archive" })) {
        const a = w.ex.gpa;
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(a);
        for (chosen) |e| list.append(a, e.path) catch return;
        var name: ?[]const u8 = null;
        if (chosen.len == 1) name = if (first.is_dir) first.name else app.archive_path.stemName(first.name);
        ops.startCompress(w, list.items, w.tabs.paneState(id).path, .zip, name, null, id);
    }
    if (m.item(L.fileList.text(.compressAs), .{ .icon = "file-archive" })) ops.openCompressDialog(w, null, id);
}

/// Entries inside an archive view (VeloFiles' ArchiveEntryContextMenuItems):
/// open / Quick Look / open externally, then extract here or to the
/// other pane, copy, path, shelf.
fn archiveInnerItems(w: *Win, m: *ui.MenuPanel, id: PaneId, chosen: []const fs.FileEntry) void {
    const ops = glue.archive_ops;
    const first = chosen[0];
    if (first.is_dir) {
        if (m.item(L.common.text(.open), .{ .icon = "folder-open", .shortcut = "Enter" })) actions.openEntry(w, first, id);
    } else {
        if (m.item(L.common.text(.quickLook), .{ .icon = "eye", .shortcut = "Space" })) w.ui.openQuickLook(first) catch {};
        if (m.item(L.common.text(.openExternally), .{ .icon = "external-link" })) ops.openInner(w, first.path);
    }
    m.separator();
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(w.ex.gpa);
    for (chosen) |e| list.append(w.ex.gpa, e.path) catch return;
    if (m.item(L.fileList.text(.extractToHostFolder), .{ .icon = "folder-plus" })) ops.extractSelected(w, list.items, null, id);
    if (otherRealPaneDir(w, id)) |dest| {
        if (m.item(L.fileList.text(.extractToOtherPane), .{ .icon = "arrow-right" })) ops.extractSelected(w, list.items, dest, id);
    }
    m.separator();
    if (m.item(L.common.text(.copy), .{ .icon = "copy", .shortcut = labels.shortcutLabel("⌘C") })) actions.setClipboard(w, .copy);
    if (m.item(L.common.text(.copyPath), .{ .icon = "link-2", .shortcut = labels.shortcutLabel("⇧⌘C") })) actions.copyPaths(w);
    if (m.item(L.shelf.text(.addToShelf), .{ .icon = "inbox" })) actions.addToShelf(w);
}

/// The other pane's folder in dual pane, when it is a real folder.
pub fn otherRealPaneDir(w: *Win, id: PaneId) ?[]const u8 {
    if (!w.tabs.activeTab().dual_pane) return null;
    const other: PaneId = if (id == .left) .right else .left;
    const p = w.tabs.paneState(other).path;
    if (p.len == 0 or app.paths.isNonDirectoryPath(p)) return null;
    return p;
}

fn pasteInto(w: *Win, dir: []const u8) void {
    if (!w.ex.clipboard.hasPasteable()) return;
    sa.pasteInto(w, dir);
}

fn blankMenu(w: *Win, c: *ui.Context, id: PaneId) void {
    const p = &w.view.panes[@backingInt(id)];
    const m = ui.menu(c, &p.blank_menu) orelse return shell_menu.ended(w, owner(id, true));
    defer m.end();
    const ts = &w.tabs;
    const path = ts.paneState(id).path;
    const real = !app.paths.isNonDirectoryPath(path);
    if (app.paths.isArchiveView(path)) return archiveBlankItems(w, m, id);
    if (real) shell_menu.begin(w, owner(id, true), &.{path}, true, true);
    if (real) undoRedoItems(w, c, m);
    if (m.submenu(L.commandBar.text(.view))) |sub| {
        command_bar.viewItems(w, sub, id);
        sub.end();
    }
    if (m.submenu(L.commandBar.text(.sortBy))) |sub| {
        command_bar.sortItems(w, sub, id, false);
        sub.end();
    }
    if (m.submenu(L.commandBar.text(.groupBy))) |sub| {
        command_bar.groupItems(w, sub, id);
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
    if (real and m.item(L.sidebar.text(.openInTerminal), .{ .icon = "terminal", .shortcut = labels.shortcutLabel("⌘`") })) sa.openInTerminal(w, path);
    if (real and w.ex.prefs.disk_tree_enabled and m.item(L.fileList.text(.analyzeFolderSpaceMenu), .{ .icon = "chart-pie" })) glue.actions_extra.openDiskTree(w, path);
    if (real) {
        m.separator();
        if (m.item(L.common.text(.properties), .{ .icon = "info" })) glue.props.open(w, .{ .name = app.paths.folderTitle(path), .path = path, .is_dir = true, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = "", .kind = .folder });
        m.separator();
        shell_menu.mainRows(w, c, m);
        shell_menu.moreOptions(w, c, m);
    }
}

/// Undo / Redo with what they would undo, as in VeloFiles' quick bar.
fn undoRedoItems(w: *Win, c: *ui.Context, m: *ui.MenuPanel) void {
    const h = &w.ex.history;
    const undo = if (h.undoLabel()) |l| L.commandBar.t(c, .undoAction, .{ .action = glue.hist_text.alloc(c.alloc(), l) catch "" }) else L.common.text(.undo);
    const redo = if (h.redoLabel()) |l| L.commandBar.t(c, .redoAction, .{ .action = glue.hist_text.alloc(c.alloc(), l) catch "" }) else L.common.text(.redo);
    if (m.item(undo, .{ .icon = "undo-2", .shortcut = labels.shortcutLabel("⌘Z"), .disabled = !h.canUndo() })) actions.undoRedo(w, .undo);
    if (m.item(redo, .{ .icon = "redo-2", .shortcut = labels.shortcutLabel("⌘Y"), .disabled = !h.canRedo() })) actions.undoRedo(w, .redo);
    m.separator();
}

/// Blank space inside an archive view: extract all, refresh.
fn archiveBlankItems(w: *Win, m: *ui.MenuPanel, id: PaneId) void {
    if (m.item(L.commandBar.text(.extractAll), .{ .icon = "file-archive" })) glue.archive_ops.extractCurrentAll(w, id);
    m.separator();
    if (m.item(L.common.text(.refresh), .{ .icon = "refresh-cw", .shortcut = "F5" })) w.tabs.bumpRefreshTick(id);
}
