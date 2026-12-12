//! One side of a tab: its folder, history, selection and search
//! (VeloFiles' PaneState). Every string is owned by the pane's allocator.
const std = @import("std");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const types = @import("../core/fs/types.zig");
const Allocator = std.mem.Allocator;

pub const PaneId = enum { left, right };
pub const SearchScope = enum { folder, global };

pub const Pane = struct {
    path: []const u8,
    history: std.ArrayList([]const u8) = .empty,
    history_index: usize = 0,
    selected: std.ArrayList([]const u8) = .empty,
    anchor: ?[]const u8 = null,
    focus: ?[]const u8 = null,
    search_query: []const u8,
    search_scope: SearchScope = .folder,

    /// A pane at `path` with a one-item history, optionally selecting `select`.
    pub fn init(gpa: Allocator, path: []const u8, select: ?[]const u8) !Pane {
        var p: Pane = .{ .path = try gpa.dupe(u8, path), .search_query = try gpa.dupe(u8, "") };
        errdefer p.deinit(gpa);
        try p.history.append(gpa, try gpa.dupe(u8, path));
        if (select) |s| try p.setSelection(gpa, &.{s}, s, s);
        return p;
    }

    pub fn deinit(p: *Pane, gpa: Allocator) void {
        gpa.free(p.path);
        str.freeList(gpa, &p.history);
        str.freeList(gpa, &p.selected);
        if (p.anchor) |a| gpa.free(a);
        if (p.focus) |f| gpa.free(f);
        gpa.free(p.search_query);
    }

    /// A copy with the same path, history and search, without a selection.
    pub fn cloneUnselected(p: *const Pane, gpa: Allocator) !Pane {
        var c: Pane = .{ .path = try gpa.dupe(u8, p.path), .search_query = try gpa.dupe(u8, p.search_query), .search_scope = p.search_scope, .history_index = p.history_index };
        errdefer c.deinit(gpa);
        for (p.history.items) |h| try c.history.append(gpa, try gpa.dupe(u8, h));
        return c;
    }

    pub fn canGoBack(p: *const Pane) bool {
        return p.history_index > 0;
    }

    pub fn canGoForward(p: *const Pane) bool {
        return p.history_index + 1 < p.history.items.len;
    }

    pub fn isSelected(p: *const Pane, path: []const u8) bool {
        for (p.selected.items) |s| if (std.mem.eql(u8, s, path)) return true;
        return false;
    }

    fn setOpt(gpa: Allocator, slot: *?[]const u8, value: ?[]const u8) !void {
        const copy: ?[]const u8 = if (value) |v| try gpa.dupe(u8, v) else null;
        if (slot.*) |old| gpa.free(old);
        slot.* = copy;
    }

    pub fn clearSearch(p: *Pane, gpa: Allocator) !void {
        try str.set(gpa, &p.search_query, "");
        p.search_scope = .folder;
    }

    /// Replaces the selection (duplicates dropped).
    pub fn setSelection(p: *Pane, gpa: Allocator, sel: []const []const u8, anchor: ?[]const u8, focus: ?[]const u8) !void {
        var next: std.ArrayList([]const u8) = .empty;
        errdefer str.freeList(gpa, &next);
        outer: for (sel) |s| {
            for (next.items) |n| if (std.mem.eql(u8, n, s)) continue :outer;
            try next.append(gpa, try gpa.dupe(u8, s));
        }
        // Copy anchor/focus before freeing: they may point into the old selection.
        const a: ?[]const u8 = if (anchor) |x| try gpa.dupe(u8, x) else null;
        errdefer if (a) |x| gpa.free(x);
        const f: ?[]const u8 = if (focus) |x| try gpa.dupe(u8, x) else null;
        str.freeList(gpa, &p.selected);
        p.selected = next;
        if (p.anchor) |old| gpa.free(old);
        if (p.focus) |old| gpa.free(old);
        p.anchor = a;
        p.focus = f;
    }

    pub fn clearSelection(p: *Pane, gpa: Allocator) void {
        str.freeList(gpa, &p.selected);
        p.selected = .empty;
        if (p.anchor) |a| gpa.free(a);
        if (p.focus) |f| gpa.free(f);
        p.anchor = null;
        p.focus = null;
    }

    /// Ctrl+click: adds or removes `path`.
    pub fn toggleSelect(p: *Pane, gpa: Allocator, path: []const u8) !void {
        for (p.selected.items, 0..) |s, i| if (std.mem.eql(u8, s, path)) {
            const removed = p.selected.orderedRemove(i);
            defer gpa.free(removed);
            const next_focus: ?[]const u8 = if (p.selected.items.len > 0) p.selected.items[p.selected.items.len - 1] else null;
            const anchor_was = p.anchor != null and std.mem.eql(u8, p.anchor.?, path);
            if (anchor_was) try setOpt(gpa, &p.anchor, next_focus);
            try setOpt(gpa, &p.focus, next_focus);
            return;
        };
        try p.selected.append(gpa, try gpa.dupe(u8, path));
        try setOpt(gpa, &p.anchor, path);
        try setOpt(gpa, &p.focus, path);
    }

    /// Shift+click: anchor..target in `visible` order; `additive` keeps the old selection.
    /// Returns false when the target or anchor is not visible (caller selects only the target).
    pub fn selectRange(p: *Pane, gpa: Allocator, visible: []const types.FileEntry, target: []const u8, additive: bool) !bool {
        const ti = indexOf(visible, target) orelse return false;
        const anchor = p.anchor orelse (if (p.selected.items.len > 0) p.selected.items[0] else return false);
        const ai = indexOf(visible, anchor) orelse return false;
        const lo = @min(ai, ti);
        const hi = @max(ai, ti);
        var next: std.ArrayList([]const u8) = .empty;
        defer next.deinit(gpa);
        if (additive) try next.appendSlice(gpa, p.selected.items);
        for (visible[lo .. hi + 1]) |e| try next.append(gpa, e.path);
        const anchor_copy = try gpa.dupe(u8, anchor);
        defer gpa.free(anchor_copy);
        try p.setSelection(gpa, next.items, anchor_copy, target);
        return true;
    }

    /// Drops `removed` paths (ASCII case-insensitive); true when something changed.
    pub fn prune(p: *Pane, gpa: Allocator, removed: []const []const u8) !bool {
        var changed = false;
        var i: usize = 0;
        while (i < p.selected.items.len) {
            if (contains(removed, p.selected.items[i])) {
                gpa.free(p.selected.orderedRemove(i));
                changed = true;
            } else i += 1;
        }
        if (!changed) return false;
        const fallback: ?[]const u8 = if (p.selected.items.len > 0) p.selected.items[0] else null;
        if (p.focus == null or contains(removed, p.focus.?)) try setOpt(gpa, &p.focus, fallback);
        if (p.anchor == null or contains(removed, p.anchor.?)) try setOpt(gpa, &p.anchor, fallback);
        return true;
    }

    fn contains(list: []const []const u8, s: []const u8) bool {
        for (list) |x| if (str.eqlIgnoreCase(x, s)) return true;
        return false;
    }

    /// Goes to `target`: history truncated after the current point; selection
    /// and search cleared. False when already there (only the search clears).
    pub fn navigateTo(p: *Pane, gpa: Allocator, target: []const u8) !bool {
        if (std.mem.eql(u8, p.path, target)) {
            try p.clearSearch(gpa);
            return false;
        }
        while (p.history.items.len > p.history_index + 1) gpa.free(p.history.pop().?);
        try p.history.append(gpa, try gpa.dupe(u8, target));
        p.history_index = p.history.items.len - 1;
        try str.set(gpa, &p.path, target);
        p.clearSelection(gpa);
        try p.clearSearch(gpa);
        return true;
    }

    /// Moves to history entry `idx`, clearing selection and search.
    pub fn goToHistory(p: *Pane, gpa: Allocator, idx: usize) !void {
        p.history_index = idx;
        try str.set(gpa, &p.path, p.history.items[idx]);
        p.clearSelection(gpa);
        try p.clearSearch(gpa);
    }
};

pub fn indexOf(visible: []const types.FileEntry, path: []const u8) ?usize {
    for (visible, 0..) |e, i| if (std.mem.eql(u8, e.path, path)) return i;
    return null;
}

test "pane history and selection" {
    const t = std.testing;
    const gpa = t.allocator;
    var p = try Pane.init(gpa, "C:\\a", "C:\\a\\x");
    defer p.deinit(gpa);
    try t.expectEqualStrings("C:\\a\\x", p.focus.?);
    try t.expect(try p.navigateTo(gpa, "C:\\b"));
    try t.expect(try p.navigateTo(gpa, "C:\\c"));
    try t.expectEqual(@as(usize, 0), p.selected.items.len);
    try p.goToHistory(gpa, 0);
    try t.expect(p.canGoForward());
    try t.expect(try p.navigateTo(gpa, "C:\\d"));
    try t.expectEqual(@as(usize, 2), p.history.items.len);
    try t.expect(!(try p.navigateTo(gpa, "C:\\d")));

    const vis = [_]types.FileEntry{
        str.testEntry("C:\\d", "1", false), str.testEntry("C:\\d", "2", false),
        str.testEntry("C:\\d", "3", false), str.testEntry("C:\\d", "4", false),
    };
    try p.toggleSelect(gpa, vis[1].path);
    try t.expect(try p.selectRange(gpa, &vis, vis[3].path, false));
    try t.expectEqual(@as(usize, 3), p.selected.items.len);
    try t.expectEqualStrings(vis[1].path, p.anchor.?);
    try t.expectEqualStrings(vis[3].path, p.focus.?);
    try p.toggleSelect(gpa, vis[0].path);
    try t.expect(try p.selectRange(gpa, &vis, vis[2].path, true));
    try t.expectEqual(@as(usize, 4), p.selected.items.len);
    try p.toggleSelect(gpa, vis[0].path);
    try t.expect(!p.isSelected(vis[0].path));
    try t.expect(try p.prune(gpa, &.{"c:\\D\\3"}));
    try t.expect(!p.isSelected(vis[2].path));
    var c = try p.cloneUnselected(gpa);
    defer c.deinit(gpa);
    try t.expectEqual(@as(usize, 0), c.selected.items.len);
    try t.expectEqual(p.history.items.len, c.history.items.len);
}
