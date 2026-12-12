//! CommandBar (h 36; hidden for virtual views): New menu, the clipboard
//! group (cut, copy, paste, rename, shelf, delete, tags), undo / redo, the
//! Sort and View menus, and pin-to-favorites on the right.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const labels = @import("labels.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const actions = glue.actions;

pub const ButtonOptions = struct {
    label: []const u8 = "",
    tip: []const u8 = "",
    shortcut: []const u8 = "",
    disabled: bool = false,
    tone: icons.Tone = .default,
    chevron: bool = false,
    key: ?[]const u8 = null,
};

/// A toolbar button: an icon, an optional label and chevron, a tooltip.
pub fn button(c: *ui.Context, icon: []const u8, o: ButtonOptions) ui.Interaction {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .height = .{ .px = 28 }, .padding = .xy(if (o.label.len > 0) 10 else 7, 0), .gap = 6, .align_items = .center, .radius = theme.metrics(c).radius, .control = true }, o.key);
    var it = c.interact(box, .{ .focusable = !o.disabled, .keys = !o.disabled });
    if (o.disabled) it.clicked = false;
    if (it.hovered and !o.disabled) c.node(box).style.background = tk.hover;
    const color = if (o.disabled) th.muted.alpha(0.5) else null;
    icons.icon(c, icon, .{ .size = 15, .tone = if (o.disabled) .muted else o.tone, .color = color });
    if (o.label.len > 0) ui.text(c, o.label, .{ .size = theme.fontSize(c, 13), .color = color orelse th.text });
    if (o.chevron) icons.icon(c, "chevron-down", .{ .size = 12, .tone = .muted });
    c.end();
    c.describe(it.id, .{ .role = .button, .label = if (o.label.len > 0) o.label else o.tip, .disabled = o.disabled });
    if (o.tip.len > 0 and !it.pressed) common.tooltip(c, it, o.tip, o.shortcut);
    return it;
}

fn divider(c: *ui.Context) void {
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .{ .px = 20 }, .background = c.theme.border }, .none, null);
}

pub fn view(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    const m = theme.metrics(c);
    const ts = &w.tabs;
    const path = ts.currentPath();
    const ex = w.ex;
    const tag_or_linux = app.paths.isTagView(path) or app.paths.isLinuxView(path);
    const archive = app.paths.isArchiveView(path);
    const selected = ts.currentPane().selected.items.len;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.command_bar }, .padding = .xy(8, 4), .gap = 2, .align_items = .center, .background = th.surface.alpha(theme.active(c).materials.surface) }, "command-bar");
    defer c.end();

    if (!tag_or_linux and !archive) {
        const nb = button(c, "plus", .{ .label = L.commandBar.text(.new), .chevron = true, .key = "new-menu-trigger" });
        if (ui.buttonMenu(c, &w.view.new_menu, nb)) |p| {
            if (p.item(L.commandBar.text(.newFolderEllipsis), .{ .icon = "folder-plus", .shortcut = labels.shortcutLabel("⇧⌘N") })) w.ui.openNewEntryDialog(path, true) catch {};
            if (p.item(L.commandBar.text(.newTextFileEllipsis), .{ .icon = "file-plus" })) w.ui.openNewEntryDialog(path, false) catch {};
            p.end();
        }
        divider(c);
    }
    const none = selected == 0;
    if (button(c, "scissors", .{ .tip = L.common.text(.cut), .shortcut = labels.shortcutLabel("⌘X"), .disabled = none or archive }).clicked) actions.setClipboard(w, .cut);
    if (button(c, "copy", .{ .tip = L.common.text(.copy), .shortcut = labels.shortcutLabel("⌘C"), .disabled = none }).clicked) actions.setClipboard(w, .copy);
    const can_paste = ex.clipboard.hasPasteable() and !tag_or_linux and !archive;
    if (button(c, "clipboard-paste", .{ .tip = L.common.text(.paste), .shortcut = labels.shortcutLabel("⌘V"), .disabled = !can_paste }).clicked) actions.paste(w);
    if (button(c, "pencil", .{ .tip = if (selected > 1) L.common.text(.batchRename) else L.common.text(.rename), .shortcut = "F2", .disabled = none or archive, .key = "commandbar-rename-btn" }).clicked) glue.actions_extra.rename(w);
    if (button(c, "inbox", .{ .tip = L.shelf.text(.addToShelf), .disabled = none, .key = "commandbar-add-shelf-btn" }).clicked) actions.addToShelf(w);
    if (button(c, "trash-2", .{ .tip = L.common.text(.delete), .shortcut = "Del", .disabled = none or archive, .tone = .destructive }).clicked) glue.trash_ops.deleteSelection(w, false);
    if (ex.prefs.file_tags_enabled) {
        const tb = button(c, "tag", .{ .tip = L.common.text(.tags), .disabled = none, .chevron = true, .key = "tag-menu-trigger" });
        if (ui.buttonMenu(c, &w.view.tag_menu, tb)) |p| {
            tagItems(w, p);
            p.end();
        }
    }
    divider(c);
    if (button(c, "undo-2", .{ .tip = L.common.text(.undo), .shortcut = labels.shortcutLabel("⌘Z"), .disabled = !ex.history.canUndo() }).clicked) actions.undoRedo(w, .undo);
    if (button(c, "redo-2", .{ .tip = L.common.text(.redo), .shortcut = labels.shortcutLabel("⌘Y"), .disabled = !ex.history.canRedo() }).clicked) actions.undoRedo(w, .redo);
    divider(c);
    const sb = button(c, "arrow-up-down", .{ .label = L.commandBar.text(.sort), .chevron = true, .key = "sort-menu-trigger" });
    if (ui.buttonMenu(c, &w.view.sort_menu, sb)) |p| {
        sortItems(w, p, null, true);
        p.end();
    }
    const vb = button(c, "layout-grid", .{ .label = L.commandBar.text(.view), .chevron = true, .key = "view-menu-trigger" });
    if (ui.buttonMenu(c, &w.view.view_menu, vb)) |p| {
        viewItems(w, p, null);
        p.end();
    }
    archiveButtons(w, c, archive, selected);
    ui.spacer(c);
    if (ex.prefs.disk_tree_enabled and !app.paths.isNonDirectoryPath(path)) {
        if (button(c, "chart-pie", .{ .tip = L.commandBar.text(.analyzeSpaceTooltip), .key = "commandbar-disktree-btn" }).clicked) glue.actions_extra.openDiskTree(w, path);
    }
    if (!app.paths.isNonDirectoryPath(path)) {
        const fav = ex.prefs.isFavorite(path);
        if (button(c, if (fav) "pin-off" else "pin", .{ .tip = (if (fav) L.commandBar.text(.unpinFromFavorites) else L.commandBar.text(.pinToFavorites)) }).clicked) actions.toggleFavorite(w, path);
    }
}

/// In an archive: exit, extract selected, extract all. Elsewhere, with
/// one archive file chosen: extract all.
fn archiveButtons(w: *Win, c: *ui.Context, archive: bool, selected: usize) void {
    const ops = glue.archive_ops;
    const ts = &w.tabs;
    if (archive) {
        divider(c);
        if (button(c, "x", .{ .label = L.commandBar.text(.exitArchive), .key = "archive-exit-btn" }).clicked) {
            var buf: [4096]u8 = undefined;
            if (ops.currentArchive(w, null, &buf)) |a| if (app.paths.parentDir(a)) |parent| ts.navigate(parent, null, .{}) catch {};
        }
        if (button(c, "folder-input", .{ .label = L.commandBar.text(.extractSelected), .disabled = selected == 0, .key = "archive-extract-selected-btn" }).clicked) ops.extractSelected(w, null, null, null);
        if (button(c, "file-archive", .{ .label = L.commandBar.text(.extractAll), .key = "archive-extract-all-btn" }).clicked) ops.extractCurrentAll(w, null);
        return;
    }
    if (selected != 1) return;
    const e = ts.primarySelectedEntry() orelse return;
    if (e.is_dir or !app.archive_path.isBrowsable(e.path)) return;
    divider(c);
    if (button(c, "file-archive", .{ .label = L.commandBar.text(.extractAll), .key = "commandbar-extract-all-btn" }).clicked) ops.extractEntry(w, e, true, null, null, false);
}

/// The tag colors (checked when every chosen item has it) and "Clear tags".
pub fn tagItems(w: *Win, p: *ui.MenuPanel) void {
    const chosen = w.tabs.currentPane().selected.items;
    inline for (comptime std.enums.values(app.tags.Color)) |col| {
        var all = chosen.len > 0;
        for (chosen) |path| {
            const has = for (w.ex.tags.forPath(path)) |t| {
                if (t == col) break true;
            } else false;
            if (!has) all = false;
        }
        if (p.item(labels.tagName(col), .{ .checked = all, .icon = "tag" })) actions.toggleTag(w, col);
    }
    p.separator();
    if (p.item(L.tags.text(.clearTags), .{ .disabled = chosen.len == 0 })) actions.clearTags(w);
}

/// Sort key, direction, group by (a submenu when `with_group`) and
/// folder sizes, for pane `pane`.
pub fn sortItems(w: *Win, p: *ui.MenuPanel, pane: ?app.pane.PaneId, with_group: bool) void {
    const ts = &w.tabs;
    const path = ts.paneState(ts.resolve(pane)).path;
    const lay = ts.layout(pane);
    const lo = &w.ex.layouts;
    const keys = [_]struct { app.ordering.SortKey, []const u8 }{
        .{ .name, L.common.text(.name) },
        .{ .modified, L.common.text(.dateModified) },
        .{ .kind, L.common.text(.type) },
        .{ .size, L.common.text(.size) },
    };
    for (keys) |k| if (p.item(k[1], .{ .checked = lay.sort_key == k[0] })) {
        lo.setSort(path, k[0]) catch {};
    };
    p.separator();
    if (p.item(L.commandBar.text(.ascending), .{ .checked = lay.sort_dir == .asc })) lo.setSortDirection(path, .asc) catch {};
    if (p.item(L.commandBar.text(.descending), .{ .checked = lay.sort_dir == .desc })) lo.setSortDirection(path, .desc) catch {};
    p.separator();
    if (with_group) if (p.submenu(L.commandBar.text(.groupBy))) |sub| {
        groupItems(w, sub, pane);
        sub.end();
    };
    if (!app.paths.isNonDirectoryPath(path)) {
        if (p.item(L.commandBar.text(.calculateFolderSizes), .{})) calculateSizes(w, pane);
    }
}

/// Group by none / name / date / type / size, for pane `pane`.
pub fn groupItems(w: *Win, p: *ui.MenuPanel, pane: ?app.pane.PaneId) void {
    const ts = &w.tabs;
    const path = ts.paneState(ts.resolve(pane)).path;
    const lay = ts.layout(pane);
    const groups = [_]struct { app.ordering.GroupBy, []const u8 }{
        .{ .none, L.commandBar.text(.groupNone) },
        .{ .name, L.common.text(.name) },
        .{ .modified, L.common.text(.dateModified) },
        .{ .kind, L.common.text(.type) },
        .{ .size, L.common.text(.size) },
    };
    for (groups) |g| if (p.item(g[1], .{ .checked = lay.group_by == g[0] })) {
        w.ex.layouts.setGroupBy(path, g[0]) catch {};
    };
}

pub fn calculateSizes(w: *Win, pane: ?app.pane.PaneId) void {
    glue.actions_extra.calculateFolderSizes(w, pane);
}

/// View modes, grid sizes, compact view and the Show submenu, for `pane`.
pub fn viewItems(w: *Win, p: *ui.MenuPanel, pane: ?app.pane.PaneId) void {
    const ts = &w.tabs;
    const id = ts.resolve(pane);
    const path = ts.paneState(id).path;
    const lay = ts.layout(id);
    const lo = &w.ex.layouts;
    const prefs = &w.ex.prefs;
    const archive = app.paths.isArchiveView(path);
    const sizes = [_]struct { app.folder_layouts.GridSize, []const u8 }{
        .{ .xl, L.commandBar.text(.extraLargeIcons) },
        .{ .lg, L.commandBar.text(.largeIcons) },
        .{ .md, L.commandBar.text(.mediumIcons) },
        .{ .sm, L.commandBar.text(.smallIcons) },
    };
    for (sizes) |s| if (p.item(s[1], .{ .checked = lay.view_mode == .grid and lay.grid_size == s[0] })) {
        lo.setViewMode(path, .grid) catch {};
        lo.setGridSize(path, s[0]) catch {};
    };
    // Every row has a check column and no icon, so labels line up.
    p.separator();
    if (p.item(L.commandBar.text(.details), .{ .checked = lay.view_mode == .details })) lo.setViewMode(path, .details) catch {};
    if (!archive) if (p.item(L.commandBar.text(.columns), .{ .checked = lay.view_mode == .columns })) lo.setViewMode(path, .columns) catch {};
    p.separator();
    if (p.item(L.commandBar.text(.compactView), .{ .checked = prefs.compact_view })) prefs.toggle(.compact_view);
    p.separator();
    if (p.submenu(L.commandBar.text(.show))) |sub| {
        if (sub.item(L.commandBar.text(.fileNameExtensions), .{ .checked = prefs.show_file_extensions })) prefs.toggle(.show_file_extensions);
        if (!archive) if (sub.item(L.commandBar.text(.hiddenItems), .{ .checked = prefs.show_hidden })) prefs.toggle(.show_hidden);
        if (sub.item(L.commandBar.text(.detailsPane), .{ .checked = prefs.details_open })) prefs.toggleDetailsPane();
        sub.end();
    }
}
