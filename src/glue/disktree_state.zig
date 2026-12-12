//! DiskTree tab sessions (VeloFiles' tabsDiskTree.ts + DiskTreeView's
//! state): one per disktree:// tab of a window, holding its scan, the
//! focused folder, list tab, filter, category, metric, sort and depth, the
//! last node view and search result. Sessions follow the tabs (a closed
//! tab cancels and releases its scan); the tick polls running scans.
const std = @import("std");
const app = @import("../app/app.zig");
const disktree = @import("../core/disktree/disktree.zig");
const explorer_mod = @import("explorer.zig");
const Explorer = explorer_mod.Explorer;
const Win = explorer_mod.Win;
const Allocator = std.mem.Allocator;

pub const ListTab = enum { items, largest, most_files };

/// Finished scans unused this long are dropped (they rescan when shown).
pub const idle_secs = 30 * 60;

pub const Session = struct {
    tab_id: u32,
    gpa: Allocator,
    root: []u8,
    scan_id: ?disktree.JobId = null,
    state: disktree.ScanState = .scanning,
    files: u64 = 0,
    dirs: u64 = 0,
    bytes: u64 = 0,
    elapsed_ms: u64 = 0,
    error_message: ?[]u8 = null,
    include_hidden: bool,
    apparent_size: bool,
    workers: u32,
    /// "" = the root.
    focused: std.ArrayList(u8) = .empty,
    list_tab: ListTab = .items,
    filter: std.ArrayList(u8) = .empty,
    category: ?disktree.Category = null,
    metric: disktree.Metric,
    sort: disktree.Sort,
    depth: u8,
    view: ?disktree.NodeView = null,
    view_arena: std.heap.ArenaAllocator,
    view_sig: u64 = 0,
    search: ?disktree.SearchResult = null,
    search_arena: std.heap.ArenaAllocator,
    search_sig: u64 = 0,
    /// Bumped by edits of the tree (a deletion).
    edits: u32 = 0,
    view_error: ?[]const u8 = null,

    fn deinit(s: *Session, ex: *Explorer) void {
        if (s.scan_id) |id| ex.disktree.releaseScan(id);
        s.gpa.free(s.root);
        if (s.error_message) |m| s.gpa.free(m);
        s.focused.deinit(s.gpa);
        s.filter.deinit(s.gpa);
        s.view_arena.deinit();
        s.search_arena.deinit();
    }

    pub fn focusedPath(s: *const Session) []const u8 {
        return if (s.focused.items.len > 0) s.focused.items else s.root;
    }

    pub fn scanning(s: *const Session) bool {
        return s.scan_id != null and s.state == .scanning;
    }

    pub fn filterActive(s: *const Session) bool {
        return std.mem.trim(u8, s.filter.items, " ").len > 0 or s.category != null;
    }

    /// Starts (or restarts) the scan with the session's options.
    pub fn rescan(s: *Session, ex: *Explorer) void {
        if (s.scan_id) |id| ex.disktree.releaseScan(id);
        s.scan_id = null;
        s.view = null;
        s.search = null;
        s.view_sig = 0;
        s.search_sig = 0;
        s.files = 0;
        s.dirs = 0;
        s.bytes = 0;
        s.elapsed_ms = 0;
        if (s.error_message) |m| s.gpa.free(m);
        s.error_message = null;
        s.state = .scanning;
        s.scan_id = ex.disktree.startScan(s.root, .{ .include_hidden = s.include_hidden, .apparent_size = s.apparent_size, .workers = s.workers }) catch null;
        if (s.scan_id == null) s.state = .failed;
        _ = s.poll(ex);
        ex.ensureTick();
    }

    pub fn cancel(s: *Session, ex: *Explorer) void {
        if (s.scan_id) |id| ex.disktree.cancelScan(id);
        _ = s.poll(ex);
    }

    /// Progress of a running scan; true when it changed.
    fn poll(s: *Session, ex: *Explorer) bool {
        const id = s.scan_id orelse return false;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const p = ex.disktree.pollStatus(arena.allocator(), id) catch return false;
        const changed = p.state != s.state or p.scanned_files != s.files or p.scanned_dirs != s.dirs;
        s.state = p.state;
        s.files = p.scanned_files;
        s.dirs = p.scanned_dirs;
        s.bytes = p.scanned_bytes;
        s.elapsed_ms = p.elapsed_ms;
        if (p.error_message) |m| if (s.error_message == null) {
            s.error_message = s.gpa.dupe(u8, m) catch null;
        };
        return changed;
    }

    /// Drills into folder `path` (the root when "" or the root itself).
    pub fn focus(s: *Session, path: []const u8) void {
        s.focused.clearRetainingCapacity();
        if (!app.paths.pathsEqual(path, s.root)) s.focused.appendSlice(s.gpa, path) catch {};
    }

    /// Up to the parent of the focused folder (not above the root).
    pub fn up(s: *Session) void {
        if (s.focused.items.len == 0) return;
        const parent = app.paths.parentDir(s.focused.items) orelse return s.focus(s.root);
        if (parent.len < s.root.len or app.paths.pathsEqual(parent, s.root)) return s.focus(s.root);
        const copy = s.gpa.dupe(u8, parent) catch return;
        defer s.gpa.free(copy);
        s.focus(copy);
    }

    pub fn setFilter(s: *Session, text: []const u8) void {
        s.filter.clearRetainingCapacity();
        s.filter.appendSlice(s.gpa, text) catch {};
    }

    pub fn toggleCategory(s: *Session, c: disktree.Category) void {
        s.category = if (s.category == c) null else c;
    }

    pub fn clearFilters(s: *Session) void {
        s.filter.clearRetainingCapacity();
        s.category = null;
    }

    /// A file or folder of the tree was deleted: it leaves the tree.
    pub fn removed(s: *Session, ex: *Explorer, path: []const u8) void {
        const id = s.scan_id orelse return;
        if (ex.disktree.removePath(id, path)) s.edits +%= 1;
        if (app.paths.pathsEqual(path, s.focusedPath())) s.up();
    }

    /// Refreshes the node view and the search when their inputs changed.
    pub fn refreshView(s: *Session, ex: *Explorer) void {
        const id = s.scan_id orelse return;
        if (s.state != .done) return;
        var h = std.hash.Wyhash.init(5);
        h.update(s.focusedPath());
        const knobs = [_]u32{ id, @backingInt(s.metric), @backingInt(s.sort), s.depth, s.edits };
        h.update(std.mem.asBytes(&knobs));
        const sig = h.final() | 1;
        if (sig != s.view_sig) {
            s.view_sig = sig;
            s.search_sig = 0;
            _ = s.view_arena.reset(.retain_capacity);
            s.view_error = null;
            s.view = ex.disktree.inspectNode(s.view_arena.allocator(), id, if (s.focused.items.len > 0) s.focused.items else "", .{
                .max_children = 400,
                .treemap_depth = s.depth,
                .treemap_limit = 100,
                .metric = s.metric,
                .sort = s.sort,
            }) catch |e| blk: {
                if (e == error.ScanNotFound) {
                    // Pruned while idle: scan again.
                    s.scan_id = null;
                    s.rescan(ex);
                    return;
                }
                s.view_error = disktree.message(e);
                break :blk null;
            };
        }
        if (!s.filterActive()) {
            s.search = null;
            return;
        }
        var hs = std.hash.Wyhash.init(s.view_sig);
        hs.update(s.filter.items);
        const cat: u8 = if (s.category) |c| @backingInt(c) else 255;
        hs.update(std.mem.asBytes(&cat));
        const ssig = hs.final() | 1;
        if (ssig == s.search_sig) return;
        s.search_sig = ssig;
        _ = s.search_arena.reset(.retain_capacity);
        const q = std.mem.trim(u8, s.filter.items, " ");
        s.search = ex.disktree.searchFiles(s.search_arena.allocator(), id, if (s.focused.items.len > 0) s.focused.items else "", q, if (s.category) |c| c.key() else "", 100) catch null;
    }
};

pub const Sessions = struct {
    list: std.ArrayList(*Session) = .empty,

    pub fn deinit(ss: *Sessions, ex: *Explorer) void {
        for (ss.list.items) |s| {
            s.deinit(ex);
            ex.gpa.destroy(s);
        }
        ss.list.deinit(ex.gpa);
    }

    pub fn get(ss: *Sessions, tab_id: u32) ?*Session {
        for (ss.list.items) |s| if (s.tab_id == tab_id) return s;
        return null;
    }

    /// The session of the active tab, when it shows a DiskTree.
    pub fn active(ss: *Sessions, w: *Win) ?*Session {
        const t = w.tabs.activeTab();
        if (!app.paths.isDiskTreeView(t.activePath())) return null;
        return ss.get(t.id);
    }

    /// Sessions follow the tabs: new disktree tabs scan, gone ones release.
    pub fn sync(ss: *Sessions, w: *Win) void {
        const ex = w.ex;
        var i: usize = 0;
        while (i < ss.list.items.len) {
            const s = ss.list.items[i];
            const keep = for (w.tabs.tabs.items) |t| {
                if (t.id != s.tab_id) continue;
                const root = app.paths.diskTreeTarget(t.activePath()) orelse break false;
                break std.mem.eql(u8, root, s.root);
            } else false;
            if (keep and ex.prefs.disk_tree_enabled) {
                i += 1;
                continue;
            }
            _ = ss.list.orderedRemove(i);
            s.deinit(ex);
            ex.gpa.destroy(s);
        }
        if (!ex.prefs.disk_tree_enabled) return;
        const t = w.tabs.activeTab();
        const root = app.paths.diskTreeTarget(t.activePath()) orelse return;
        if (ss.get(t.id) != null or root.len == 0) return;
        const s = ex.gpa.create(Session) catch return;
        const p = &ex.prefs;
        s.* = .{
            .tab_id = t.id,
            .gpa = ex.gpa,
            .root = ex.gpa.dupe(u8, root) catch return ex.gpa.destroy(s),
            .include_hidden = p.disk_tree_show_hidden,
            .apparent_size = p.disk_tree_apparent_size,
            .workers = resolveWorkers(p.disk_tree_worker_preset),
            .metric = if (p.disk_tree_metric == .files) .files else .size,
            .sort = switch (p.disk_tree_sort) {
                .metric => .metric,
                .oldest => .oldest,
                .newest => .newest,
            },
            .depth = std.math.clamp(p.disk_tree_depth, 1, 3),
            .view_arena = .init(ex.gpa),
            .search_arena = .init(ex.gpa),
        };
        ss.list.append(ex.gpa, s) catch {
            s.deinit(ex);
            ex.gpa.destroy(s);
            return;
        };
        s.rescan(ex);
    }

    pub fn busy(ss: *const Sessions) bool {
        for (ss.list.items) |s| if (s.scanning()) return true;
        return false;
    }

    /// The tick: running scans report progress; true when one changed.
    pub fn poll(ss: *Sessions, ex: *Explorer) bool {
        var changed = false;
        for (ss.list.items) |s| if (s.scanning()) {
            if (s.poll(ex)) changed = true;
        };
        return changed;
    }

    /// A path was deleted: every session drops it from its tree.
    pub fn removed(ss: *Sessions, ex: *Explorer, path: []const u8) void {
        for (ss.list.items) |s| s.removed(ex, path);
    }
};

/// This machine's hardware threads.
pub fn cpuCount() u32 {
    return @intCast(disktree.cpuCount());
}

/// Scan workers for a preset on this machine (app prefs' rule).
pub fn resolveWorkers(preset: app.prefs.WorkerPreset) u32 {
    return app.prefs.diskTreeWorkers(preset, disktree.cpuCount());
}

/// The tick for every window; idle finished scans are pruned.
pub fn tick(ex: *Explorer) bool {
    var changed = false;
    for (ex.wins.items) |w| if (w.disktree.poll(ex)) {
        changed = true;
    };
    _ = ex.disktree.pruneIdleScans(idle_secs);
    return changed;
}

pub fn busy(ex: *const Explorer) bool {
    for (ex.wins.items) |w| if (w.disktree.busy()) return true;
    return false;
}
