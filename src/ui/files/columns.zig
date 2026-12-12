//! Columns (Miller) view: one column per ancestor of the folder (loaded by
//! glue's dircache), then the folder's own entries; choosing a folder in
//! an ancestor column opens it, Right opens the chosen folder, Left goes up.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const miller = @import("../widgets/miller.zig");
const entry = @import("entry.zig");
const select = @import("select.zig");
const Win = glue.Win;
const PaneId = app.pane.PaneId;

/// Ancestor columns shown at most before the folder's own.
const max_ancestors = 4;

pub fn view(w: *Win, c: *ui.Context, id: PaneId) void {
    const ts = &w.tabs;
    const idx: u1 = @intCast(@backingInt(id));
    const p = &w.view.panes[idx];
    const path = ts.paneState(id).path;
    const a = c.alloc();
    // Refreshes and the hidden-items switch reload the ancestors.
    const sig = std.hash.Wyhash.hash(ts.refresh_tick[idx], std.mem.asBytes(&w.ex.prefs.show_hidden));
    if (sig != p.miller_sig) {
        p.clearMiller();
        p.miller_sig = sig;
    }
    // The chain of ancestors, nearest last.
    var chain: std.ArrayList([]const u8) = .empty;
    var cur: []const u8 = path;
    while (app.paths.parentDir(cur)) |parent| {
        if (parent.len == 0 or std.mem.eql(u8, parent, cur)) break;
        chain.insert(a, 0, parent) catch break;
        cur = parent;
        if (chain.items.len >= max_ancestors) break;
    }
    const n = chain.items.len + 1;
    const cols = a.alloc(miller.Column, n) catch return;
    const lists = a.alloc([]const fs.FileEntry, n) catch return;
    for (chain.items, 0..) |dir, i| {
        const l = glue.dircache.get(w, idx, dir);
        lists[i] = if (l) |x| x.entries else &.{};
        const child = if (i + 1 < chain.items.len) chain.items[i + 1] else path;
        cols[i] = .{ .count = lists[i].len, .selected = indexOf(lists[i], child) };
    }
    const own = ts.visibleEntries(id);
    lists[n - 1] = own;
    select.sync(w, c, id);
    cols[n - 1] = .{ .count = own.len, .selected = p.sel.cursor orelse p.sel.first() };
    if (p.miller.focus_column + 1 < n and cols[n - 1].selected != null) p.miller.focus_column = n - 1;
    var m = miller.begin(c, &p.miller, cols, .{ .row_height = theme.metrics(c).row, .key = "columns-view" });
    while (m.nextColumn()) |ci| {
        while (m.next()) |ri| {
            const e = lists[ci][ri];
            const fi = entry.icon(e);
            icons.withGitBadge(c, fi.name, .{ .size = theme.metrics(c).file_icon, .tone = fi.tone }, entry.gitStatus(w, e));
            common.fitText(c, app.format.displayName(e, w.ex.prefs.show_file_extensions), .{ .size = theme.fontSize(c, 13) }, 160);
            ui.spacer(c);
            if (e.is_dir) icons.icon(c, "chevron-right", .{ .size = 12, .tone = .muted });
        }
    }
    const r = m.end();
    if (r.select) |pos| {
        if (pos.column + 1 == n) {
            if (pos.row < own.len) {
                ts.selectOnly(own[pos.row].path, id) catch {};
                ts.setActivePane(id);
            }
        } else if (pos.row < lists[pos.column].len) {
            const e = lists[pos.column][pos.row];
            if (e.is_dir) ts.navigate(e.path, id, .{}) catch {} else {
                const parent = chain.items[pos.column];
                ts.setActivePane(id);
                ts.navigateAndSelect(parent, e.path) catch {};
            }
        }
    }
    if (r.open) |pos| if (pos.column + 1 == n and pos.row < own.len and own[pos.row].is_dir) {
        ts.navigate(own[pos.row].path, id, .{}) catch {};
    };
    if (r.back) |_| ts.goUp(id) catch {};
    if (r.activated) |pos| if (pos.row < lists[pos.column].len) glue.actions.openEntry(w, lists[pos.column][pos.row], id);
    if (r.menu) |pos| if (pos.column + 1 == n and pos.row < own.len) {
        ts.selectOnly(own[pos.row].path, id) catch {};
        p.entry_menu.openAt(r.menu_at);
    };
}

fn indexOf(list: []const fs.FileEntry, path: []const u8) ?usize {
    for (list, 0..) |e, i| if (app.paths.pathsEqual(e.path, path)) return i;
    return null;
}
