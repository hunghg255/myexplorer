//! Tab list operations of a `TabsStore` (open, close, reopen, pin, reorder,
//! duplicate, detach/adopt, settings/trash/disktree tabs, merge/split).
const std = @import("std");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const tabs = @import("tabs.zig");
const TabsStore = tabs.TabsStore;
const Tab = tabs.Tab;
const Pane = tabs.Pane;
const PaneId = tabs.PaneId;

/// Opens a tab at `path` (default: the default open location) and activates it.
pub fn openNewTab(s: *TabsStore, path: ?[]const u8, select: ?[]const u8) !void {
    const p = path orelse try s.defaultOpenPath();
    var tab = try s.makeTab(p, select);
    errdefer tab.deinit(s.env.gpa);
    try s.tabs.append(s.env.gpa, tab);
    s.active_tab_id = tab.id;
    s.editing_path = false;
    s.keyboard_zone = .files;
    if (select != null) {
        s.selection_scroll_seq +%= 1;
        if (!paths.isVirtualView(p)) s.focus_pane_seq +%= 1;
    }
    s.schedulePersist();
}

fn remembersOnClose(t: *const Tab) bool {
    return t.dual_pane or !paths.isSettingsView(t.left.path);
}

fn pushClosed(s: *TabsStore, t: *const Tab, index: usize) !void {
    const gpa = s.env.gpa;
    const snap = try tabs.dupeSnapshot(gpa, tabs.snapshotOf(t));
    errdefer tabs.freeSnapshot(gpa, snap);
    try s.closed.append(gpa, .{ .snap = snap, .index = index });
    while (s.closed.items.len > tabs.max_closed_tabs) tabs.freeSnapshot(gpa, s.closed.orderedRemove(0).snap);
}

/// Closes a tab (never the last); a single settings tab is not remembered.
pub fn closeTab(s: *TabsStore, id: u32) !void {
    if (s.tabs.items.len <= 1) return;
    const idx = s.tabIndex(id) orelse return;
    var closed = s.tabs.orderedRemove(idx);
    defer closed.deinit(s.env.gpa);
    if (remembersOnClose(&closed)) try pushClosed(s, &closed, idx);
    if (s.active_tab_id == id) s.active_tab_id = s.tabs.items[@min(idx, s.tabs.items.len - 1)].id;
    s.schedulePersist();
}

const Which = enum { others, right, left, all };

/// Closes unpinned tabs; a fresh default tab replaces them when none is left.
fn closeWhere(s: *TabsStore, which: Which, ref: usize, preferred: ?u32) !void {
    const gpa = s.env.gpa;
    var i: usize = 0;
    var orig: usize = 0;
    var any = false;
    while (i < s.tabs.items.len) : (orig += 1) {
        const t = &s.tabs.items[i];
        const close = !t.pinned and switch (which) {
            .others => orig != ref,
            .right => orig > ref,
            .left => orig < ref,
            .all => true,
        };
        if (!close) {
            i += 1;
            continue;
        }
        if (remembersOnClose(t)) try pushClosed(s, t, orig);
        var removed = s.tabs.orderedRemove(i);
        removed.deinit(gpa);
        any = true;
    }
    if (!any) return;
    if (s.tabs.items.len == 0) {
        const tab = try s.makeTab(try s.defaultOpenPath(), null);
        try s.tabs.append(gpa, tab);
    }
    if (s.tabIndex(s.active_tab_id) == null) {
        s.active_tab_id = if (preferred) |p| (if (s.tabIndex(p) != null) p else s.tabs.items[0].id) else s.tabs.items[0].id;
    }
    s.editing_path = false;
    s.schedulePersist();
}

pub fn closeOtherTabs(s: *TabsStore, id: u32) !void {
    const idx = s.tabIndex(id) orelse return;
    try closeWhere(s, .others, idx, id);
}
pub fn closeTabsToRight(s: *TabsStore, id: u32) !void {
    const idx = s.tabIndex(id) orelse return;
    try closeWhere(s, .right, idx, id);
}
pub fn closeTabsToLeft(s: *TabsStore, id: u32) !void {
    const idx = s.tabIndex(id) orelse return;
    if (idx == 0) return;
    try closeWhere(s, .left, idx, id);
}
pub fn closeAllTabs(s: *TabsStore) !void {
    try closeWhere(s, .all, 0, null);
}

/// Ctrl+Shift+T: the last closed tab back at its place (fresh history).
pub fn reopenClosedTab(s: *TabsStore) !void {
    const gpa = s.env.gpa;
    const entry = s.closed.pop() orelse return;
    defer tabs.freeSnapshot(gpa, entry.snap);
    const left = resolveReopen(s, entry.snap.left_path);
    const right = resolveReopen(s, entry.snap.right_path);
    var l = try Pane.init(gpa, left, null);
    errdefer l.deinit(gpa);
    var r = try Pane.init(gpa, right, null);
    errdefer r.deinit(gpa);
    const tab: Tab = .{ .id = tabs.nextTabId(), .pinned = entry.snap.pinned, .dual_pane = entry.snap.dual_pane, .active_pane = entry.snap.active_pane, .left = l, .right = r };
    try s.tabs.insert(gpa, @min(entry.index, s.tabs.items.len), tab);
    s.active_tab_id = tab.id;
    s.editing_path = false;
    s.schedulePersist();
}

fn resolveReopen(s: *TabsStore, p: []const u8) []const u8 {
    if (paths.isDiskTreeView(p) and !s.env.prefs.disk_tree_enabled) return paths.diskTreeTarget(p) orelse paths.home_view;
    return p;
}

pub fn selectTab(s: *TabsStore, id: u32) void {
    s.active_tab_id = id;
    s.editing_path = false;
    s.keyboard_zone = .files;
    s.schedulePersist();
}

pub fn togglePinTab(s: *TabsStore, id: u32) void {
    const idx = s.tabIndex(id) orelse return;
    s.tabs.items[idx].pinned = !s.tabs.items[idx].pinned;
    s.schedulePersist();
}

/// Moves a tab to insertion slot `slot` (0..len).
pub fn reorderTab(s: *TabsStore, id: u32, slot: usize) void {
    const from = s.tabIndex(id) orelse return;
    const clamped = @min(slot, s.tabs.items.len);
    const dest = if (clamped > from) clamped - 1 else clamped;
    if (dest == from) return;
    const moved = s.tabs.orderedRemove(from);
    s.tabs.insertAssumeCapacity(dest, moved);
    s.schedulePersist();
}

/// A copy at the end, unpinned, with fresh histories.
pub fn duplicateTab(s: *TabsStore, id: u32) !void {
    const gpa = s.env.gpa;
    const src = &s.tabs.items[s.tabIndex(id) orelse return];
    var l = try Pane.init(gpa, src.left.path, null);
    errdefer l.deinit(gpa);
    var r = try Pane.init(gpa, src.right.path, null);
    errdefer r.deinit(gpa);
    const copy: Tab = .{ .id = tabs.nextTabId(), .dual_pane = src.dual_pane, .active_pane = src.active_pane, .left = l, .right = r };
    try s.tabs.append(gpa, copy);
    s.active_tab_id = copy.id;
    s.editing_path = false;
    s.schedulePersist();
}

pub const DetachOptions = struct { allow_last: bool = false, preserve_pinned: bool = false };

/// Removes a tab for another window; the caller owns the result (`Tab.deinit`).
pub fn detachTab(s: *TabsStore, id: u32, o: DetachOptions) !?Tab {
    if (!o.allow_last and s.tabs.items.len <= 1) return null;
    const idx = s.tabIndex(id) orelse return null;
    var t = s.tabs.orderedRemove(idx);
    if (s.tabs.items.len > 0) {
        if (s.active_tab_id == id) s.active_tab_id = s.tabs.items[@min(idx, s.tabs.items.len - 1)].id;
        s.schedulePersist();
    }
    t.id = tabs.nextTabId();
    if (!o.preserve_pinned) t.pinned = false;
    t.left.clearSelection(s.env.gpa);
    t.right.clearSelection(s.env.gpa);
    return t;
}

/// Takes ownership of a tab from another window, inserts and activates it.
pub fn adoptTab(s: *TabsStore, tab: Tab, index: ?usize) !u32 {
    var t = tab;
    t.id = tabs.nextTabId();
    t.left.clearSelection(s.env.gpa);
    t.right.clearSelection(s.env.gpa);
    try s.tabs.insert(s.env.gpa, @min(index orelse s.tabs.items.len, s.tabs.items.len), t);
    s.active_tab_id = t.id;
    s.editing_path = false;
    s.keyboard_zone = .files;
    s.schedulePersist();
    return t.id;
}

fn findActive(s: *TabsStore, comptime pred: fn ([]const u8) bool) ?u32 {
    for (s.tabs.items) |t| if (pred(t.activePath())) return t.id;
    return null;
}

/// Reuses a settings tab, else opens one.
pub fn openSettings(s: *TabsStore) !void {
    if (findActive(s, paths.isSettingsView)) |id| return selectTab(s, id);
    try openNewTab(s, paths.settings_view, null);
}

fn closePage(s: *TabsStore, comptime pred: fn ([]const u8) bool) !void {
    const cur = s.activeTab();
    if (!pred(cur.activePath())) return;
    if (s.tabs.items.len > 1) return closeTab(s, cur.id);
    if (s.canGoBack(null)) return s.goBack(null);
    try s.navigate(paths.home_view, null, .{});
}

/// Closes the settings tab, else goes back, else home.
pub fn closeSettings(s: *TabsStore) !void {
    try closePage(s, paths.isSettingsView);
}

pub fn openTrash(s: *TabsStore) !void {
    try s.navigate(paths.trash_view, null, .{});
}

/// Opens (or reuses) the DiskTree tab of `target` (default: the current folder).
pub fn openDiskTree(s: *TabsStore, target: ?[]const u8) !void {
    if (!s.env.prefs.disk_tree_enabled) return;
    const gpa = s.env.gpa;
    const cand = str.trim(target orelse s.currentPath());
    const root = if (cand.len > 0 and !paths.isNonDirectoryPath(cand)) cand else s.env.backend.currentDir();
    const view = try gpa.print("{s}{s}", .{ paths.disktree_prefix, root });
    defer gpa.free(view);
    for (s.tabs.items) |t| if (str.eqlIgnoreCase(t.activePath(), view)) return selectTab(s, t.id);
    try openNewTab(s, view, null);
}

pub fn closeDiskTree(s: *TabsStore) !void {
    try closePage(s, paths.isDiskTreeView);
}

/// Closes every DiskTree tab (DiskTree turned off); keeps at least one tab.
pub fn closeOwnDiskTreeTabs(s: *TabsStore) !void {
    const gpa = s.env.gpa;
    if (findActive(s, paths.isDiskTreeView) == null) return;
    var i: usize = 0;
    while (i < s.tabs.items.len) {
        if (paths.isDiskTreeView(s.tabs.items[i].activePath()) and s.tabs.items.len > 1) {
            var t = s.tabs.orderedRemove(i);
            t.deinit(gpa);
        } else i += 1;
    }
    if (s.tabs.items.len == 1 and paths.isDiskTreeView(s.tabs.items[0].activePath())) {
        const t = &s.tabs.items[0];
        const p = t.pane(if (t.dual_pane) t.active_pane else .left);
        const fresh = try Pane.init(gpa, paths.home_view, null);
        p.deinit(gpa);
        p.* = fresh;
    }
    if (s.tabIndex(s.active_tab_id) == null) s.active_tab_id = s.tabs.items[0].id;
    s.schedulePersist();
}

/// Drops a single-pane tab into another tab as its `side`.
pub fn mergeTabIntoDualPane(s: *TabsStore, src_id: u32, dst_id: u32, side: PaneId) !bool {
    const gpa = s.env.gpa;
    if (src_id == dst_id) return false;
    const si = s.tabIndex(src_id) orelse return false;
    const di = s.tabIndex(dst_id) orelse return false;
    if (!tabs.canMergeIntoDualPane(&s.tabs.items[si]) or !tabs.canAcceptSplit(&s.tabs.items[di])) return false;
    var incoming = try s.tabs.items[si].left.cloneUnselected(gpa);
    errdefer incoming.deinit(gpa);
    var src = s.tabs.orderedRemove(si);
    src.deinit(gpa);
    const dst = &s.tabs.items[s.tabIndex(dst_id).?];
    if (dst.dual_pane) {
        dst.pane(side).deinit(gpa);
        dst.pane(side).* = incoming;
    } else if (side == .left) {
        dst.right.deinit(gpa);
        dst.right = dst.left;
        dst.left = incoming;
    } else {
        dst.right.deinit(gpa);
        dst.right = incoming;
    }
    dst.dual_pane = true;
    dst.active_pane = side;
    s.active_tab_id = dst_id;
    s.editing_path = false;
    s.keyboard_zone = .files;
    s.focus_pane_seq +%= 1;
    s.schedulePersist();
    return true;
}

/// Moves one side of a dual-pane tab into a new tab right after it.
pub fn splitPaneToNewTab(s: *TabsStore, side: PaneId, tab_id: ?u32) !bool {
    const gpa = s.env.gpa;
    const idx = s.tabIndex(tab_id orelse s.activeTab().id) orelse return false;
    const t = &s.tabs.items[idx];
    if (!t.dual_pane) return false;
    var detached = try t.pane(side).cloneUnselected(gpa);
    errdefer detached.deinit(gpa);
    var home = try Pane.init(gpa, s.env.backend.homeDir(), null);
    errdefer home.deinit(gpa);
    if (side == .left) std.mem.swap(Pane, &t.left, &t.right);
    t.right.deinit(gpa);
    t.right = home;
    t.dual_pane = false;
    t.active_pane = .left;
    var fresh = try Pane.init(gpa, s.env.backend.homeDir(), null);
    errdefer fresh.deinit(gpa);
    const nt: Tab = .{ .id = tabs.nextTabId(), .left = detached, .right = fresh };
    try s.tabs.insert(gpa, idx + 1, nt);
    s.active_tab_id = nt.id;
    s.editing_path = false;
    s.keyboard_zone = .files;
    s.focus_pane_seq +%= 1;
    s.schedulePersist();
    return true;
}

/// The title of a pane path: a folder name, or the view kind for views
/// ("Settings", "Recycle Bin", "WSL", "Home", tag, disktree; views localize these).
pub const PaneTitle = union(enum) {
    folder: []const u8,
    settings,
    trash,
    linux,
    home,
    tag: []const u8,
    disktree: []const u8,
};

pub fn paneTitle(path: []const u8) PaneTitle {
    if (paths.isSettingsView(path)) return .settings;
    if (paths.isTrashView(path)) return .trash;
    if (paths.isLinuxView(path)) return .linux;
    if (paths.isHomeView(path)) return .home;
    if (paths.diskTreeTarget(path)) |t| return .{ .disktree = paths.folderTitle(t) };
    if (paths.isTagView(path)) return .{ .tag = path[paths.tag_prefix.len..] };
    if (paths.isArchiveView(path)) {
        const rest = path[paths.archive_prefix.len..];
        if (std.mem.findScalar(u8, rest, '|')) |i| {
            const inner = std.mem.trim(u8, rest[i + 1 ..], "/\\");
            if (inner.len > 0) return .{ .folder = paths.folderTitle(inner) };
            return .{ .folder = paths.folderTitle(rest[0..i]) };
        }
        return .{ .folder = paths.folderTitle(rest) };
    }
    return .{ .folder = paths.folderTitle(path) };
}

/// Titles of a tab: one, or two when dual pane shows different titles.
pub fn title(s: *TabsStore, id: u32) struct { PaneTitle, ?PaneTitle } {
    const t = &s.tabs.items[s.tabIndex(id) orelse 0];
    const l = paneTitle(t.left.path);
    if (!t.dual_pane) return .{ l, null };
    const r = paneTitle(t.right.path);
    return .{ l, if (std.meta.eql(l, r) or sameFolder(l, r)) null else r };
}

fn sameFolder(a: PaneTitle, b: PaneTitle) bool {
    return a == .folder and b == .folder and std.mem.eql(u8, a.folder, b.folder);
}
