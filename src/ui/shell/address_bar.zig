//! AddressBar (h 44): back, forward, up, refresh; the breadcrumb omnibar
//! with its edit mode and folder autocomplete; the search box with its
//! folder / all-disks scope pill; the dual pane and details pane toggles.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const breadcrumb = @import("../widgets/breadcrumb.zig");
const labels = @import("labels.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;

pub fn view(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    const m = theme.metrics(c);
    const ts = &w.tabs;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.address_bar }, .padding = .xy(8, 6), .gap = 4, .align_items = .center, .background = th.surface }, "address-bar");
    defer c.end();
    if (common.iconButton(c, "arrow-left", .{ .label = L.addressBar.text(.back), .shortcut = labels.shortcutLabel("⌥←"), .disabled = !ts.canGoBack(null) }).clicked) ts.goBack(null) catch {};
    if (common.iconButton(c, "arrow-right", .{ .label = L.addressBar.text(.forward), .shortcut = labels.shortcutLabel("⌥→"), .disabled = !ts.canGoForward(null) }).clicked) ts.goForward(null) catch {};
    if (common.iconButton(c, "arrow-up", .{ .label = L.addressBar.text(.upToParent), .shortcut = labels.shortcutLabel("⌥↑"), .disabled = !ts.canGoUp(null) }).clicked) ts.goUp(null) catch {};
    if (common.iconButton(c, "refresh-cw", .{ .label = L.common.text(.refresh), .shortcut = "F5" }).clicked) {
        ts.refresh();
        w.ex.refreshDrives();
    }
    omnibar(w, c);
    searchBox(w, c);
    const dual = ts.activeTab().dual_pane;
    if (common.iconButton(c, "columns-2", .{ .label = (if (dual) L.addressBar.text(.closeDualPane) else L.addressBar.text(.dualPane)), .shortcut = labels.shortcutLabel("⌥⇧P"), .selected = dual }).clicked) ts.toggleDualPane() catch {};
    const det = w.ex.prefs.details_open;
    if (common.iconButton(c, "panel-right", .{ .label = (if (det) L.addressBar.text(.hideDetailsPane) else L.addressBar.text(.showDetailsPane)), .selected = det }).clicked) w.ex.prefs.toggleDetailsPane();
}

fn omnibar(w: *Win, c: *ui.Context) void {
    const ts = &w.tabs;
    const path = ts.currentPath();
    const a = c.alloc();
    var segs: std.ArrayList(breadcrumb.Segment) = .empty;
    const crumbs = app.listing.segmentsFor(a, path, &w.ex.shared) catch &.{};
    if (crumbs.len == 0) {
        const lk = labels.look(path);
        segs.append(a, .{ .label = labels.pathTitle(c, path), .icon = lk.icon }) catch {};
    } else for (crumbs, 0..) |cr, i| {
        const label = if (std.mem.eql(u8, cr.path, app.paths.linux_view)) L.sidebar.text(.wsl) else cr.label;
        segs.append(a, .{ .label = label, .icon = if (i == 0 and labels.isDriveRoot(cr.path)) "hard-drive" else null }) catch {};
    }
    const v = &w.view;
    if (ts.editing_path and !v.crumbs.editing) v.crumbs.startEdit(if (app.paths.isNonDirectoryPath(path)) "" else path);
    var sugg: []const breadcrumb.Suggestion = &.{};
    if (v.crumbs.editing) {
        const list = glue.suggest.suggestions(w, a, v.crumbs.text());
        const out: []breadcrumb.Suggestion = a.alloc(breadcrumb.Suggestion, list.len) catch &.{};
        for (list, out) |s, *o| o.* = .{
            .label = s.label,
            .path = s.path,
            .icon = switch (s.kind) {
                .drive => "hard-drive",
                .recent => "folder-open",
                .folder => "folder",
            },
            .detail = s.detail,
        };
        sugg = out;
    }
    const items = chevronItems(w, a, crumbs);
    _ = c.open(.{ .direction = .row, .grow = 1, .padding = .xy(4, 0) }, "omnibar");
    const r = breadcrumb.breadcrumb(c, &v.crumbs, segs.items, .{
        .edit_text = if (app.paths.isNonDirectoryPath(path)) "" else path,
        .placeholder = L.addressBar.text(.enterFolderPath),
        .suggestions = sugg,
        .suggestions_header = L.addressBar.text(.foldersAndDrives),
        .suggestions_hint = L.addressBar.text(.autocompleteHint),
        .menu_items = items,
        .home_label = L.addressBar.text(.goToHome),
        .overflow_label = L.addressBar.text(.hiddenFolders),
    });
    c.end();
    if (r.home) ts.navigate(app.paths.home_view, null, .{}) catch {};
    if (r.navigate) |i| if (i < crumbs.len) ts.navigate(crumbs[i].path, null, .{}) catch {};
    if (r.menu_pick) |k| if (k < items.len) {
        const base = if (r.menu_segment < crumbs.len) crumbs[r.menu_segment].path else path;
        const target = app.paths.join(a, base, items[k].label) catch "";
        if (target.len > 0) ts.navigate(target, null, .{}) catch {};
    };
    if (r.started_edit) ts.setEditingPath(true);
    if (r.complete) {
        if (app.autocomplete.tabCompletion(a, v.crumbs.text(), glue.suggest.suggestions(w, a, v.crumbs.text()), v.crumbs.highlight) catch null) |next| {
            v.crumbs.buffer.set(next);
            v.crumbs.highlight = null;
        }
    }
    if (r.commit) |text| {
        const t = app.strings.trim(text);
        ts.setEditingPath(false);
        if (t.len > 0) ts.navigate(trimPath(t), null, .{}) catch {};
    }
    if (r.cancelled) ts.setEditingPath(false);
    if (!v.crumbs.editing and ts.editing_path and !r.started_edit) ts.setEditingPath(false);
}

/// The chevron menu of a segment: subfolders, known only for the current folder.
fn chevronItems(w: *Win, a: std.mem.Allocator, crumbs: []const app.listing.Crumb) []const breadcrumb.MenuItem {
    const v = &w.view;
    const seg = v.crumbs.chevron_for orelse return &.{};
    if (seg >= crumbs.len) return &.{};
    if (!app.paths.pathsEqual(crumbs[seg].path, w.tabs.currentPath())) return &.{};
    var out: std.ArrayList(breadcrumb.MenuItem) = .empty;
    for (w.tabs.visibleEntries(null)) |e| if (e.is_dir) {
        out.append(a, .{ .label = e.name }) catch break;
        if (out.items.len >= 40) break;
    };
    return out.items;
}

fn searchBox(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const ts = &w.tabs;
    const path = ts.currentPath();
    if (app.paths.isSettingsView(path) or app.paths.isTrashView(path) or app.paths.isDiskTreeView(path)) return;
    const quick = w.ex.prefs.quick_search_enabled;
    if (app.paths.isHomeView(path) and !quick) return;
    const v = &w.view;
    const pane = ts.currentPane();
    // The box follows the pane's query (it clears on navigation).
    const sig = std.hash.Wyhash.hash(@intFromPtr(pane), pane.search_query);
    if (sig != v.search_for and !std.mem.eql(u8, v.search.text(), pane.search_query)) v.search.set(pane.search_query);
    const global = ts.searchScope(null) == .global;
    const width: f32 = if (quick) 256 else 176;
    _ = c.open(.{ .direction = .row, .width = .{ .px = width }, .height = .{ .px = 32 }, .padding = .{ .left = 10, .right = 4 }, .gap = 6, .align_items = .center, .radius = 999, .background = th.surface, .border = tk.input_border }, "search");
    icons.icon(c, if (global) "hard-drive" else "search", .{ .size = 14, .tone = if (global) .primary else .muted });
    const id = c.peekId(null);
    if (v.search_focus) {
        c.focus = id;
        v.search_focus = false;
    }
    if (c.focus == id) if (c.input.key) |k| switch (k) {
        .escape => {
            c.input.key = null;
            if (v.search.text().len > 0) {
                v.search.clear();
                ts.clearSearch(null) catch {};
            } else ts.requestPaneFocus();
            c.changed = true;
        },
        .down => {
            c.input.key = null;
            ts.requestPaneFocus();
            c.changed = true;
        },
        else => {},
    };
    const r = ui.textField(c, &v.search, .{ .bare = true, .width = .fill, .size = theme.fontSize(c, 13), .placeholder = (if (global) L.addressBar.text(.searchAllDisks) else L.addressBar.text(.filterFolder)), .label = L.addressBar.text(.filterCurrentFolder) });
    if (r.changed) {
        if (app.paths.isHomeView(path) and quick) ts.setSearchScope(.global, null);
        ts.setSearchQuery(v.search.text()) catch {};
    }
    if (r.submitted) ts.requestPaneFocus();
    v.search_for = std.hash.Wyhash.hash(@intFromPtr(pane), pane.search_query);
    if (v.search.text().len > 0) {
        if (common.iconButton(c, "x", .{ .size = 22, .icon_size = 12, .round = true, .tone = .muted, .label = L.common.text(.clearFilter) }).clicked) {
            v.search.clear();
            ts.clearSearch(null) catch {};
        }
    }
    if (quick and !app.paths.isHomeView(path)) scopePill(w, c, global);
    c.end();
}

fn scopePill(w: *Win, c: *ui.Context, global: bool) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .height = .{ .px = 22 }, .padding = .xy(8, 0), .align_items = .center, .radius = 999, .background = if (global) th.accent.alpha(0.15) else tk.secondary, .control = true }, "scope-pill");
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    ui.text(c, (if (global) L.addressBar.text(.scopeGlobalShort) else L.addressBar.text(.scopeFolderShort)), .{ .size = theme.fontSize(c, 11), .weight = .medium, .color = if (global) th.accentInk() else th.muted });
    c.end();
    common.tooltip(c, it, (if (global) L.addressBar.text(.switchToFolderSearch) else L.addressBar.text(.switchToGlobalSearch)), labels.shortcutLabel("⌘K"));
    if (it.clicked) w.tabs.toggleSearchScope(null);
}

/// "C:\\Users\\" → "C:\\Users"; drive roots and "/" keep their separator.
fn trimPath(t: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, t, "\\/");
    if (trimmed.len == 0) return t[0..1];
    if (trimmed.len == 2 and trimmed[1] == ':') return t[0..@min(t.len, 3)];
    return trimmed;
}
