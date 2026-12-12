//! The tabs of one window (VeloFiles' createTabsStore): tabs, panes,
//! navigation, selection, search, dual pane. Tab list operations live in
//! tabs_ops.zig, listings in listing.zig, session rules in session.zig.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const archive_path = @import("archive_path.zig");
const pane_mod = @import("pane.zig");
const prefs_mod = @import("prefs.zig");
const layouts_mod = @import("folder_layouts.zig");
const shared_mod = @import("shared.zig");
const listing_mod = @import("listing.zig");
const ops = @import("tabs_ops.zig");
const sel = @import("tabs_select.zig");
const Backend = @import("backend.zig").Backend;
const Allocator = std.mem.Allocator;

pub const Pane = pane_mod.Pane;
pub const PaneId = pane_mod.PaneId;
pub const SearchScope = pane_mod.SearchScope;
pub const KeyboardZone = enum { files, sidebar_grid, sidebar_favorites, sidebar_tree };

pub const max_closed_tabs = 20;
pub const max_recent_paths = 8;

/// What a tabs store reads from the rest of the app.
pub const Env = struct {
    gpa: Allocator,
    backend: Backend,
    prefs: *prefs_mod.Prefs,
    layouts: *layouts_mod.FolderLayouts,
    shared: *shared_mod.Shared,
};

var next_tab_number: u32 = 1;

pub fn nextTabId() u32 {
    defer next_tab_number += 1;
    return next_tab_number;
}

pub const Tab = struct {
    id: u32,
    pinned: bool = false,
    dual_pane: bool = false,
    active_pane: PaneId = .left,
    left: Pane,
    right: Pane,

    pub fn deinit(t: *Tab, gpa: Allocator) void {
        t.left.deinit(gpa);
        t.right.deinit(gpa);
    }

    pub fn pane(t: *Tab, id: PaneId) *Pane {
        return if (id == .left) &t.left else &t.right;
    }

    pub fn paneConst(t: *const Tab, id: PaneId) *const Pane {
        return if (id == .left) &t.left else &t.right;
    }

    /// The pane the tab shows when single, or its active side.
    pub fn activePath(t: *const Tab) []const u8 {
        return if (t.dual_pane) t.paneConst(t.active_pane).path else t.left.path;
    }
};

/// Saved form of a tab (session and reopen stack). Paths are owned by whoever holds it.
pub const Snapshot = struct {
    pinned: bool,
    dual_pane: bool,
    active_pane: PaneId,
    left_path: []const u8,
    right_path: []const u8,
};

pub const ClosedTab = struct { snap: Snapshot, index: usize };

pub const InitOptions = struct {
    window_id: []const u8 = "main",
    is_primary: bool = false,
    initial_path: ?[]const u8 = null,
    select_path: ?[]const u8 = null,
    skip_session_restore: bool = false,
};

pub const TabsStore = struct {
    env: Env,
    window_id: []const u8,
    is_primary: bool,
    tabs: std.ArrayList(Tab) = .empty,
    active_tab_id: u32 = 0,
    closed: std.ArrayList(ClosedTab) = .empty,
    recent: std.ArrayList([]const u8) = .empty,
    editing_path: bool = false,
    keyboard_zone: KeyboardZone = .files,
    /// Bumped to ask the file list to scroll the focus into view / take focus.
    selection_scroll_seq: u32 = 0,
    focus_pane_seq: u32 = 0,
    grid_columns: [2]u8 = .{ 6, 6 },
    refresh_tick: [2]u32 = .{ 0, 0 },
    views: [2]listing_mod.PaneView = .{ .{}, .{} },
    /// Tabs changed since start (session restore is skipped once true).
    user_mutated: bool = false,
    session_pending: bool = false,
    session_pending_since: ?i64 = null,
    version: u32 = 0,

    pub fn init(env: Env, o: InitOptions) !TabsStore {
        const gpa = env.gpa;
        var s: TabsStore = .{ .env = env, .window_id = try gpa.dupe(u8, o.window_id), .is_primary = o.is_primary };
        errdefer s.deinit();
        const initial = o.initial_path orelse if (o.is_primary) env.backend.currentDir() else try s.defaultOpenPath();
        const tab = try s.makeTab(initial, o.select_path);
        try s.tabs.append(gpa, tab);
        s.active_tab_id = tab.id;
        s.user_mutated = o.initial_path != null or o.skip_session_restore;
        if (o.select_path != null) s.selection_scroll_seq = 1;
        if (!paths.isNonDirectoryPath(initial)) try s.recent.append(gpa, try gpa.dupe(u8, initial));
        return s;
    }

    pub fn deinit(s: *TabsStore) void {
        const gpa = s.env.gpa;
        for (s.tabs.items) |*t| t.deinit(gpa);
        s.tabs.deinit(gpa);
        for (s.closed.items) |c| freeSnapshot(gpa, c.snap);
        s.closed.deinit(gpa);
        str.freeList(gpa, &s.recent);
        for (&s.views) |*v| v.deinit(gpa);
        gpa.free(s.window_id);
    }

    pub fn makeTab(s: *TabsStore, path: []const u8, select: ?[]const u8) !Tab {
        const gpa = s.env.gpa;
        var left = try Pane.init(gpa, path, select);
        errdefer left.deinit(gpa);
        return .{ .id = nextTabId(), .left = left, .right = try Pane.init(gpa, s.env.backend.homeDir(), null) };
    }

    /// Where new tabs open (`defaultOpenLocation` pref).
    pub fn defaultOpenPath(s: *const TabsStore) ![]const u8 {
        const loc = s.env.prefs.default_open_location;
        switch (loc) {
            .home => return paths.home_view,
            .user => return s.env.backend.homeDir(),
            .desktop, .downloads, .documents => {
                const id: types.QuickAccessId = switch (loc) {
                    .desktop => .desktop,
                    .downloads => .downloads,
                    else => .documents,
                };
                for (s.env.backend.quickAccess()) |q| if (q.id == id and q.path.len > 0) return q.path;
                return paths.home_view;
            },
        }
    }

    // Reading.

    pub fn activeTab(s: *TabsStore) *Tab {
        for (s.tabs.items) |*t| if (t.id == s.active_tab_id) return t;
        return &s.tabs.items[0];
    }

    pub fn tabIndex(s: *const TabsStore, id: u32) ?usize {
        for (s.tabs.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    pub fn activePane(s: *TabsStore) PaneId {
        const t = s.activeTab();
        return if (t.dual_pane) t.active_pane else .left;
    }

    pub fn paneState(s: *TabsStore, id: PaneId) *Pane {
        return s.activeTab().pane(id);
    }

    pub fn currentPane(s: *TabsStore) *Pane {
        return s.paneState(s.activePane());
    }

    pub fn currentPath(s: *TabsStore) []const u8 {
        return s.currentPane().path;
    }

    pub fn resolve(s: *TabsStore, pane: ?PaneId) PaneId {
        return pane orelse s.activePane();
    }

    /// Search scope, forced to `folder` while quick search is off.
    pub fn searchScope(s: *TabsStore, pane: ?PaneId) SearchScope {
        if (!s.env.prefs.quick_search_enabled) return .folder;
        return s.paneState(s.resolve(pane)).search_scope;
    }

    pub fn isGlobalSearch(s: *TabsStore, pane: ?PaneId) bool {
        const id = s.resolve(pane);
        return s.searchScope(id) == .global and str.trim(s.paneState(id).search_query).len > 0;
    }

    pub fn canGoBack(s: *TabsStore, pane: ?PaneId) bool {
        return s.paneState(s.resolve(pane)).canGoBack();
    }
    pub fn canGoForward(s: *TabsStore, pane: ?PaneId) bool {
        return s.paneState(s.resolve(pane)).canGoForward();
    }
    pub fn canGoUp(s: *TabsStore, pane: ?PaneId) bool {
        const cur = s.paneState(s.resolve(pane)).path;
        if (paths.isArchiveView(cur) or s.env.shared.isWslRoot(cur)) return true;
        return !paths.isNonDirectoryPath(cur) and paths.parentDir(cur) != null;
    }

    pub fn settingsOpen(s: *TabsStore) bool {
        return paths.isSettingsView(s.currentPath());
    }

    pub fn canReopenClosedTab(s: *const TabsStore) bool {
        return s.closed.items.len > 0;
    }

    pub fn changed(s: *TabsStore) void {
        s.version +%= 1;
    }

    /// Marks the tab session for saving (debounced 150 ms, see `sessionSaveDue`).
    pub fn schedulePersist(s: *TabsStore) void {
        s.user_mutated = true;
        s.changed();
        if (!s.is_primary) return;
        s.session_pending = true;
        s.session_pending_since = null;
    }

    /// True once 150 ms passed since the last tab change; the caller then saves.
    pub fn sessionSaveDue(s: *TabsStore, now_ms: i64) bool {
        if (!s.session_pending) return false;
        const since = s.session_pending_since orelse {
            s.session_pending_since = now_ms;
            return false;
        };
        if (now_ms - since < 150) return false;
        s.session_pending = false;
        s.session_pending_since = null;
        return true;
    }

    // Small state.

    pub fn setKeyboardZone(s: *TabsStore, z: KeyboardZone) void {
        s.keyboard_zone = z;
        s.changed();
    }
    pub fn requestPaneFocus(s: *TabsStore) void {
        s.keyboard_zone = .files;
        s.focus_pane_seq +%= 1;
    }
    pub fn setEditingPath(s: *TabsStore, on: bool) void {
        s.editing_path = on;
        s.changed();
    }
    pub fn setGridColumns(s: *TabsStore, pane: ?PaneId, cols: i32) void {
        s.grid_columns[@backingInt(s.resolve(pane))] = @intCast(std.math.clamp(cols, 2, 14));
    }

    /// Reloads listings and drops folder size caches of the panes (`pane` or both).
    pub fn bumpRefreshTick(s: *TabsStore, pane: ?PaneId) void {
        if (pane != .right) s.refresh_tick[0] +%= 1;
        if (pane != .left) s.refresh_tick[1] +%= 1;
        s.changed();
    }

    fn addRecent(s: *TabsStore, p: []const u8) !void {
        const gpa = s.env.gpa;
        var i: usize = 0;
        while (i < s.recent.items.len) {
            if (std.mem.eql(u8, s.recent.items[i], p)) gpa.free(s.recent.orderedRemove(i)) else i += 1;
        }
        try s.recent.insert(gpa, 0, try gpa.dupe(u8, p));
        while (s.recent.items.len > max_recent_paths) gpa.free(s.recent.pop().?);
    }

    // Navigation.

    pub const NavOptions = struct { keep_zone: bool = false };

    /// Opens `next` in a pane: history pushed, selection and search cleared.
    pub fn navigate(s: *TabsStore, next: []const u8, pane: ?PaneId, o: NavOptions) !void {
        const gpa = s.env.gpa;
        const target = try gpa.dupe(u8, str.trim(next));
        defer gpa.free(target);
        if (target.len == 0) return;
        const id = s.resolve(pane);
        s.editing_path = false;
        if (!paths.isNonDirectoryPath(target)) try s.addRecent(target);
        const tab = s.activeTab();
        _ = try tab.pane(id).navigateTo(gpa, target);
        tab.active_pane = if (tab.dual_pane) id else .left;
        if (!o.keep_zone) {
            s.keyboard_zone = .files;
            if (!paths.isVirtualView(target)) s.focus_pane_seq +%= 1;
        }
        s.schedulePersist();
    }

    /// Opens `parent_dir` (or stays) and selects `target`.
    pub fn navigateAndSelect(s: *TabsStore, parent_dir: []const u8, target: []const u8) !void {
        const gpa = s.env.gpa;
        const dir = try gpa.dupe(u8, str.trim(parent_dir));
        defer gpa.free(dir);
        if (dir.len == 0) return;
        const id = s.activePane();
        s.editing_path = false;
        if (!paths.isVirtualView(dir)) try s.addRecent(dir);
        const tab = s.activeTab();
        const p = tab.pane(id);
        if (!str.eqlIgnoreCase(p.path, dir)) {
            _ = try p.navigateTo(gpa, dir);
        } else {
            try p.clearSearch(gpa);
        }
        try str.set(gpa, &p.path, dir);
        try p.setSelection(gpa, &.{target}, target, target);
        tab.active_pane = if (tab.dual_pane) id else .left;
        s.selection_scroll_seq +%= 1;
        if (!paths.isVirtualView(dir)) s.focus_pane_seq +%= 1;
        s.schedulePersist();
    }

    /// Selects `targets` in the tab showing `folder` (activating it); false if none does.
    pub fn selectItemsInFolder(s: *TabsStore, folder: []const u8, targets: []const []const u8) !bool {
        if (str.trim(folder).len == 0 or targets.len == 0) return false;
        const cur = s.activeTab();
        const match: *Tab = if (paths.pathsEqual(cur.activePath(), folder)) cur else for (s.tabs.items) |*t| {
            if (paths.pathsEqual(t.activePath(), folder)) break t;
        } else return false;
        const id: PaneId = if (match.dual_pane) match.active_pane else .left;
        s.active_tab_id = match.id;
        try match.pane(id).setSelection(s.env.gpa, targets, targets[0], targets[0]);
        s.selection_scroll_seq +%= 1;
        if (!paths.isVirtualView(folder)) s.focus_pane_seq +%= 1;
        s.changed();
        return true;
    }

    fn stepHistory(s: *TabsStore, pane: ?PaneId, forward: bool) !void {
        const id = s.resolve(pane);
        const tab = s.activeTab();
        const p = tab.pane(id);
        if (if (forward) !p.canGoForward() else !p.canGoBack()) return;
        s.editing_path = false;
        try p.goToHistory(s.env.gpa, if (forward) p.history_index + 1 else p.history_index - 1);
        tab.active_pane = if (tab.dual_pane) id else .left;
        s.keyboard_zone = .files;
        if (!paths.isVirtualView(p.path)) s.focus_pane_seq +%= 1;
        s.schedulePersist();
    }

    pub fn goBack(s: *TabsStore, pane: ?PaneId) !void {
        try s.stepHistory(pane, false);
    }
    pub fn goForward(s: *TabsStore, pane: ?PaneId) !void {
        try s.stepHistory(pane, true);
    }

    /// Up: archive inner -> archive root -> host folder; WSL distro root -> `linux://`; else parent.
    pub fn goUp(s: *TabsStore, pane: ?PaneId) !void {
        const gpa = s.env.gpa;
        const id = s.resolve(pane);
        const cur = s.paneState(id).path;
        if (try archive_path.parse(gpa, cur)) |parsed| {
            defer parsed.deinit(gpa);
            const target = (try archive_path.parentView(gpa, cur, paths.parentDir(parsed.archive))) orelse return;
            defer gpa.free(target);
            return s.navigate(target, id, .{});
        }
        if (s.env.shared.isWslRoot(cur)) return s.navigate(paths.linux_view, id, .{});
        const parent = try gpa.dupe(u8, paths.parentDir(cur) orelse return);
        defer gpa.free(parent);
        try s.navigate(parent, id, .{});
    }

    /// Refresh button: reload listings, trash and drives.
    pub fn refresh(s: *TabsStore) void {
        s.bumpRefreshTick(null);
        s.env.shared.bumpTrash();
    }

    // Search.

    pub fn setSearchQuery(s: *TabsStore, q: []const u8) !void {
        try str.set(s.env.gpa, &s.currentPane().search_query, q);
        s.changed();
    }
    /// `global` only while quick search is on.
    pub fn setSearchScope(s: *TabsStore, scope: SearchScope, pane: ?PaneId) void {
        const resolved: SearchScope = if (scope == .global and s.env.prefs.quick_search_enabled) .global else .folder;
        s.paneState(s.resolve(pane)).search_scope = resolved;
        s.changed();
    }
    pub fn toggleSearchScope(s: *TabsStore, pane: ?PaneId) void {
        const id = s.resolve(pane);
        s.setSearchScope(if (s.searchScope(id) == .global) .folder else .global, id);
    }
    pub fn clearSearch(s: *TabsStore, pane: ?PaneId) !void {
        try s.paneState(s.resolve(pane)).clearSearch(s.env.gpa);
        s.changed();
    }

    // Selection (tabs_select.zig).
    pub const visibleEntries = sel.visibleEntries;
    pub const selectOnly = sel.selectOnly;
    pub const setSelection = sel.setSelection;
    pub const toggleSelect = sel.toggleSelect;
    pub const selectRange = sel.selectRange;
    pub const moveSelection = sel.moveSelection;
    pub const selectEdge = sel.selectEdge;
    pub const selectAll = sel.selectAll;
    pub const clearSelection = sel.clearSelection;
    pub const removePathsFromSelection = sel.removePathsFromSelection;
    pub const selectedEntries = sel.selectedEntries;
    pub const primarySelectedEntry = sel.primarySelectedEntry;

    // Dual pane.

    pub fn setActivePane(s: *TabsStore, id: PaneId) void {
        s.keyboard_zone = .files;
        const tab = s.activeTab();
        if (!tab.dual_pane or tab.active_pane == id) return;
        s.editing_path = false;
        tab.active_pane = id;
        s.schedulePersist();
    }

    /// Tab key in dual pane.
    pub fn switchActivePane(s: *TabsStore) void {
        const tab = s.activeTab();
        if (!tab.dual_pane) return;
        s.setActivePane(if (tab.active_pane == .left) .right else .left);
        s.focus_pane_seq +%= 1;
    }

    pub fn swapDualPanes(s: *TabsStore) void {
        const tab = s.activeTab();
        if (!tab.dual_pane) return;
        s.editing_path = false;
        std.mem.swap(Pane, &tab.left, &tab.right);
        std.mem.swap(listing_mod.PaneView, &s.views[0], &s.views[1]);
        s.schedulePersist();
    }

    /// Opens the other pane at this pane's folder.
    pub fn syncPaneToOther(s: *TabsStore, src: PaneId) !void {
        const tab = s.activeTab();
        if (!tab.dual_pane) return;
        const path = try s.env.gpa.dupe(u8, tab.pane(src).path);
        defer s.env.gpa.free(path);
        try s.navigate(path, if (src == .left) .right else .left, .{});
    }

    /// Turns dual pane on (right side opens the left folder) or off.
    pub fn toggleDualPane(s: *TabsStore) !void {
        const gpa = s.env.gpa;
        const tab = s.activeTab();
        if (!tab.dual_pane) {
            const right = try Pane.init(gpa, tab.left.path, null);
            tab.right.deinit(gpa);
            tab.right = right;
        }
        tab.dual_pane = !tab.dual_pane;
        if (!tab.dual_pane) tab.active_pane = .left;
        s.schedulePersist();
    }

    // Folder layout of a pane.

    pub fn layout(s: *TabsStore, pane: ?PaneId) layouts_mod.FolderLayouts.Effective {
        const id = s.resolve(pane);
        var e = s.env.layouts.effective(s.paneState(id).path);
        if (s.isGlobalSearch(id)) e.view_mode = .details;
        return e;
    }

    // Tab list operations (tabs_ops.zig).
    pub const openNewTab = ops.openNewTab;
    pub const closeTab = ops.closeTab;
    pub const closeOtherTabs = ops.closeOtherTabs;
    pub const closeTabsToRight = ops.closeTabsToRight;
    pub const closeTabsToLeft = ops.closeTabsToLeft;
    pub const closeAllTabs = ops.closeAllTabs;
    pub const reopenClosedTab = ops.reopenClosedTab;
    pub const selectTab = ops.selectTab;
    pub const togglePinTab = ops.togglePinTab;
    pub const reorderTab = ops.reorderTab;
    pub const duplicateTab = ops.duplicateTab;
    pub const detachTab = ops.detachTab;
    pub const adoptTab = ops.adoptTab;
    pub const openSettings = ops.openSettings;
    pub const closeSettings = ops.closeSettings;
    pub const openTrash = ops.openTrash;
    pub const openDiskTree = ops.openDiskTree;
    pub const closeDiskTree = ops.closeDiskTree;
    pub const closeOwnDiskTreeTabs = ops.closeOwnDiskTreeTabs;
    pub const mergeTabIntoDualPane = ops.mergeTabIntoDualPane;
    pub const splitPaneToNewTab = ops.splitPaneToNewTab;
    pub const title = ops.title;
};

pub fn snapshotOf(t: *const Tab) Snapshot {
    return .{ .pinned = t.pinned, .dual_pane = t.dual_pane, .active_pane = t.active_pane, .left_path = t.left.path, .right_path = t.right.path };
}

pub fn dupeSnapshot(gpa: Allocator, s: Snapshot) !Snapshot {
    var out = s;
    out.left_path = try gpa.dupe(u8, s.left_path);
    errdefer gpa.free(out.left_path);
    out.right_path = try gpa.dupe(u8, s.right_path);
    return out;
}

pub fn freeSnapshot(gpa: Allocator, s: Snapshot) void {
    gpa.free(s.left_path);
    gpa.free(s.right_path);
}

/// True when a single-pane tab can be dropped into another as one side.
pub fn canMergeIntoDualPane(t: *const Tab) bool {
    return !t.dual_pane and paths.isSplitEligiblePath(t.left.path);
}

pub fn canAcceptSplit(t: *const Tab) bool {
    return paths.isSplitEligiblePath(t.activePath());
}

test {
    _ = @import("tabs_test.zig");
}
