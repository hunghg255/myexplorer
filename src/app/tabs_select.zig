//! Selection of the active tab's panes, in the visible order of the pane views
//! (methods of `TabsStore`).
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const pane_mod = @import("pane.zig");
const tabs = @import("tabs.zig");
const TabsStore = tabs.TabsStore;
const PaneId = pane_mod.PaneId;
const Allocator = std.mem.Allocator;

pub fn visibleEntries(s: *TabsStore, pane: ?PaneId) []const types.FileEntry {
    return s.views[@backingInt(s.resolve(pane))].visible();
}

fn focusPane(s: *TabsStore, id: PaneId) void {
    const tab = s.activeTab();
    tab.active_pane = if (tab.dual_pane) id else .left;
    s.keyboard_zone = .files;
    s.changed();
}

pub fn selectOnly(s: *TabsStore, path: []const u8, pane: ?PaneId) !void {
    const id = s.resolve(pane);
    try s.paneState(id).setSelection(s.env.gpa, &.{path}, path, path);
    focusPane(s, id);
}

/// Replaces the selection; anchor defaults to the first path, focus to the last.
pub fn setSelection(s: *TabsStore, sel: []const []const u8, pane: ?PaneId, anchor: ?[]const u8, focus: ?[]const u8) !void {
    const id = s.resolve(pane);
    const a = anchor orelse if (sel.len > 0) sel[0] else null;
    const f = focus orelse if (sel.len > 0) sel[sel.len - 1] else null;
    try s.paneState(id).setSelection(s.env.gpa, sel, a, f);
    focusPane(s, id);
}

pub fn toggleSelect(s: *TabsStore, path: []const u8, pane: ?PaneId) !void {
    const id = s.resolve(pane);
    try s.paneState(id).toggleSelect(s.env.gpa, path);
    focusPane(s, id);
}

pub fn selectRange(s: *TabsStore, target: []const u8, pane: ?PaneId, additive: bool) !void {
    const id = s.resolve(pane);
    if (!try s.paneState(id).selectRange(s.env.gpa, visibleEntries(s, id), target, additive))
        return selectOnly(s, target, id);
    focusPane(s, id);
}

/// Arrow keys: moves the focus by `delta` (clamped); `extend` selects a range.
pub fn moveSelection(s: *TabsStore, delta: i32, extend: bool, pane: ?PaneId) !void {
    const id = s.resolve(pane);
    const list = visibleEntries(s, id);
    if (list.len == 0) return;
    const p = s.paneState(id);
    const focus = p.focus orelse if (p.selected.items.len > 0) p.selected.items[p.selected.items.len - 1] else null;
    const cur = if (focus) |f| pane_mod.indexOf(list, f) else null;
    const next: usize = if (cur) |c|
        @intCast(std.math.clamp(@as(i64, @intCast(c)) + delta, 0, @as(i64, @intCast(list.len - 1))))
    else if (delta >= 0) 0 else list.len - 1;
    try selectTarget(s, list[next].path, id, extend);
}

fn selectTarget(s: *TabsStore, path: []const u8, id: PaneId, extend: bool) !void {
    const copy = try s.env.gpa.dupe(u8, path);
    defer s.env.gpa.free(copy);
    if (extend) try selectRange(s, copy, id, false) else try selectOnly(s, copy, id);
    s.selection_scroll_seq +%= 1;
}

/// Home/End.
pub fn selectEdge(s: *TabsStore, last: bool, extend: bool, pane: ?PaneId) !void {
    const id = s.resolve(pane);
    const list = visibleEntries(s, id);
    if (list.len == 0) return;
    try selectTarget(s, list[if (last) list.len - 1 else 0].path, id, extend);
}

pub fn selectAll(s: *TabsStore) !void {
    const id = s.activePane();
    const gpa = s.env.gpa;
    const list = visibleEntries(s, id);
    const all = try gpa.alloc([]const u8, list.len);
    defer gpa.free(all);
    for (list, all) |e, *a| a.* = e.path;
    try s.paneState(id).setSelection(gpa, all, if (all.len > 0) all[0] else null, if (all.len > 0) all[all.len - 1] else null);
    s.changed();
}

pub fn clearSelection(s: *TabsStore, pane: ?PaneId) void {
    s.paneState(s.resolve(pane)).clearSelection(s.env.gpa);
    s.changed();
}

/// Drops moved/deleted paths from every selection of every tab.
pub fn removePathsFromSelection(s: *TabsStore, removed: []const []const u8) !void {
    for (s.tabs.items) |*t| {
        _ = try t.left.prune(s.env.gpa, removed);
        _ = try t.right.prune(s.env.gpa, removed);
    }
    s.changed();
}

/// The selected entries of the active pane, in visible order (caller frees the slice).
pub fn selectedEntries(s: *TabsStore, gpa: Allocator) ![]types.FileEntry {
    const p = s.currentPane();
    var out: std.ArrayList(types.FileEntry) = .empty;
    errdefer out.deinit(gpa);
    for (visibleEntries(s, null)) |e| {
        for (p.selected.items) |sel| if (paths.pathsEqual(sel, e.path)) {
            try out.append(gpa, e);
            break;
        };
    }
    return out.toOwnedSlice(gpa);
}

/// The focused selected entry, else the first selected one.
pub fn primarySelectedEntry(s: *TabsStore) ?types.FileEntry {
    const p = s.currentPane();
    if (p.selected.items.len == 0) return null;
    var first: ?types.FileEntry = null;
    for (visibleEntries(s, null)) |e| {
        const sel = for (p.selected.items) |x| {
            if (paths.pathsEqual(x, e.path)) break true;
        } else false;
        if (!sel) continue;
        if (p.focus) |f| if (paths.pathsEqual(f, e.path)) return e;
        if (first == null) first = e;
    }
    return first;
}
