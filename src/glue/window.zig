//! One explorer window's model: its tabs store, action UI (dialogs,
//! rename, toasts), the views' widget state, and the listing loads of its
//! panes. `sync` runs before each frame: it starts listing jobs for panes
//! whose inputs changed and reorders the visible entries.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const jobs = @import("../core/jobs.zig");
const ViewState = @import("../ui/shell/state.zig").ViewState;
const explorer_mod = @import("explorer.zig");
const archive_ops = @import("archive_ops.zig");
const disktree_state = @import("disktree_state.zig");
const trash_ops = @import("trash_ops.zig");
const trash_bin = @import("trash_bin.zig");
const shell_menu = @import("shell_menu.zig");
const name_order = @import("name_order.zig");
const quicklook = @import("../ui/quicklook/quicklook.zig");
const Explorer = explorer_mod.Explorer;
const Allocator = std.mem.Allocator;
const PaneId = app.pane.PaneId;

/// A dialog of the shell's own (not in `WindowUi`): confirm a permanent delete.
pub const Confirm = struct {
    paths: [][]const u8,
    names: []const u8,
};

/// A paste or drop waiting on a conflict answer.
pub const Pending = struct {
    planner: app.transfer_flow.Planner,
    kind: fs.TransferKind,
    from_cut: bool,
};

pub const Win = struct {
    ex: *Explorer,
    serial: u32,
    id: []const u8,
    tabs: app.TabsStore,
    ui: app.ui_state.WindowUi,
    view: ViewState,
    order_sig: [2]u64 = .{ 0, 0 },
    listing_gen: [2]u32 = .{ 0, 0 },
    loading_since: [2]i64 = .{ 0, 0 },
    confirm: ?Confirm = null,
    pending: ?Pending = null,
    /// The native window (`*myzig.Window`), set by main.
    native: ?*anyopaque = null,
    watched_sig: u64 = 0,
    /// The archive operation waiting on a prompt or a job (archive_ops.zig).
    archive_op: ?archive_ops.Op = null,
    /// What each pane's git query was started for, and its refresh tick.
    git_sig: [2]u64 = .{ 0, 0 },
    git_tick: [2]u32 = .{ 0, 0 },
    /// What each pane's automatic folder sizes were started for.
    auto_size_sig: [2]u64 = .{ 0, 0 },
    /// DiskTree sessions of this window's disktree:// tabs.
    disktree: disktree_state.Sessions = .{},
    /// The Properties dialog's data (props.zig).
    props: ?*@import("props.zig").Props = null,
    /// The bin refused a recycle: the alert offering a permanent delete.
    recycle_fallback: ?trash_ops.FallbackPrompt = null,
    /// The Recycle Bin view's filter, sort, selection and confirms.
    trash: trash_bin.View,
    /// The shell's rows of the open context menu.
    shell_menu: shell_menu.Menu,
    /// Each pane's OS name order (Windows collation), from its listing job.
    names: [2]name_order.Ranks,
    /// Quick Look's modal and the details pane's preview (their address
    /// must not change: `Win` is heap-allocated and never moves).
    ql: quicklook.State,
    ql_panel: quicklook.State,

    pub fn init(w: *Win, ex: *Explorer, spec: *app.windows.Spec) !void {
        const gpa = ex.gpa;
        const id = try gpa.dupe(u8, spec.id);
        errdefer gpa.free(id);
        var tabs = try app.TabsStore.init(ex.env(), .{
            .window_id = id,
            .is_primary = spec.is_primary,
            .initial_path = spec.initial_path,
            .select_path = spec.select_path,
            .skip_session_restore = spec.skip_session_restore,
        });
        errdefer tabs.deinit();
        if (ex.registry.takeInitialTab(spec.id)) |moved| {
            const first = tabs.tabs.items[0].id;
            _ = try tabs.adoptTab(moved, null);
            tabs.closeTab(first) catch {};
            tabs.closed.clearRetainingCapacity();
        }
        w.* = .{ .ex = ex, .serial = ex.next_serial, .id = id, .tabs = tabs, .ui = .init(gpa), .view = .init(gpa), .trash = .init(gpa), .shell_menu = .init(gpa), .names = .{ .init(gpa), .init(gpa) }, .ql = .init(gpa, ex.io), .ql_panel = .initPanel(gpa, ex.io) };
        ex.next_serial += 1;
    }

    pub fn deinit(w: *Win) void {
        const gpa = w.ex.gpa;
        archive_ops.deinitWin(w);
        w.disktree.deinit(w.ex);
        @import("props.zig").close(w);
        w.clearConfirm();
        if (w.recycle_fallback) |*f| f.deinit(gpa);
        w.trash.deinit();
        w.shell_menu.deinit(w.ex);
        for (&w.names) |*n| n.deinit();
        // The pictures' atlas goes with the window's context.
        w.ql.deinit();
        w.ql_panel.deinit();
        if (w.pending) |*p| p.planner.deinit();
        w.view.deinit();
        w.ui.deinit();
        w.tabs.deinit();
        gpa.free(w.id);
    }

    pub fn clearConfirm(w: *Win) void {
        const c = w.confirm orelse return;
        app.strings.freeSlices(w.ex.gpa, c.paths);
        w.ex.gpa.free(c.names);
        w.confirm = null;
    }

    pub fn pv(w: *Win, id: PaneId) *app.listing.PaneView {
        return &w.tabs.views[@backingInt(id)];
    }

    /// The panes shown: left, and right in dual pane.
    pub fn shownPanes(w: *Win) []const PaneId {
        return if (w.tabs.activeTab().dual_pane) &.{ .left, .right } else &.{.left};
    }

    fn sourceVersion(w: *Win, path: []const u8) u32 {
        if (app.paths.isTagView(path)) return w.ex.tags.version;
        if (app.paths.isLinuxView(path)) return w.ex.shared.wsl_version;
        if (app.paths.isArchiveView(path)) return w.ex.passwords.version;
        return 0;
    }

    /// Before each frame: loads and orders what the panes show.
    pub fn sync(w: *Win) void {
        for (w.shownPanes()) |id| {
            w.syncLoad(id);
            w.syncOrder(id);
            w.ex.git.syncPane(w, id);
            w.syncAutoSizes(id);
        }
        w.syncWatch();
        w.disktree.sync(w);
        if (app.paths.isTrashView(w.tabs.currentPath())) trash_bin.sync(w.ex);
    }

    fn syncLoad(w: *Win, id: PaneId) void {
        const p = w.tabs.paneState(id);
        if (app.paths.isNonDirectoryPath(p.path) and !app.paths.isTagView(p.path) and !app.paths.isLinuxView(p.path) and !app.paths.isArchiveView(p.path)) {
            const v = w.pv(id);
            if (v.listing != null or v.key != null) {
                v.deinit(w.ex.gpa);
                w.order_sig[@backingInt(id)] = 0;
            }
            return;
        }
        const i = @backingInt(id);
        const key = app.listing.Key.of(p.path, w.ex.prefs.show_hidden, w.tabs.refresh_tick[i], w.sourceVersion(p.path));
        if (!w.pv(id).begin(key)) return;
        w.loading_since[i] = w.ex.now();
        LoadJob.start(w, id, key, p.path) catch {
            w.pv(id).apply(w.ex.gpa, key, error.OutOfMemory);
        };
    }

    fn sizeOf(ctx: *const anyopaque, e: fs.FileEntry) ?u64 {
        const ex: *const Explorer = @ptrCast(@alignCast(ctx));
        return if (ex.sizes.sizeFor(e.path, null)) |c| c.bytes else null;
    }

    fn syncOrder(w: *Win, id: PaneId) void {
        const i = @backingInt(id);
        const v = w.pv(id);
        const p = w.tabs.paneState(id);
        const lay = w.tabs.layout(id);
        const global = w.tabs.isGlobalSearch(id);
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&w.listing_gen[i]));
        h.update(std.mem.asBytes(&lay));
        h.update(p.search_query);
        h.update(std.mem.asBytes(&global));
        const sized = lay.sort_key == .size or lay.group_by == .size;
        if (sized) h.update(std.mem.asBytes(&w.ex.sizes.version));
        const sig = h.final() | 1;
        if (sig == w.order_sig[i]) return;
        w.order_sig[i] = sig;
        v.reorder(w.ex.gpa, p.search_query, global, .{
            .sort_key = lay.sort_key,
            .sort_dir = lay.sort_dir,
            .group_by = lay.group_by,
            .folder_size = .{ .ctx = w.ex, .get = sizeOf },
            .names = w.names[i].order(),
            .now_ms = w.ex.now(),
            .tz_min = w.ex.tz_min,
        }) catch {};
        w.view.panes[i].listingChanged();
    }

    /// Folder sizes of the pane's folders, when the pref asks for them.
    fn syncAutoSizes(w: *Win, id: PaneId) void {
        const i = @backingInt(id);
        const ex = w.ex;
        const path = w.tabs.paneState(id).path;
        if (!ex.prefs.auto_calculate_folder_sizes or app.paths.isNonDirectoryPath(path) or w.pv(id).state != .ready) {
            w.auto_size_sig[i] = 0;
            return;
        }
        var h = std.hash.Wyhash.init(11);
        h.update(path);
        h.update(std.mem.asBytes(&w.listing_gen[i]));
        const sig = h.final() | 1;
        if (sig == w.auto_size_sig[i]) return;
        w.auto_size_sig[i] = sig;
        var name: [24]u8 = undefined;
        const channel = std.fmt.bufPrint(&name, "auto:{d}:{d}", .{ w.serial, i }) catch "auto";
        const entries = if (w.pv(id).listing) |l| l.entries else return;
        ex.sizes.calculate(ex.backend, entries, .{ .channel = channel }) catch {};
        ex.ensureTick();
    }

    /// Watches the folders shown by every window (tick.zig drains changes).
    fn syncWatch(w: *Win) void {
        var h = std.hash.Wyhash.init(0);
        for (w.ex.wins.items) |o| for (o.shownPanes()) |id| h.update(o.tabs.paneState(id).path);
        const sig = h.final();
        if (sig == w.watched_sig) return;
        w.watched_sig = sig;
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(w.ex.gpa);
        for (w.ex.wins.items) |o| for (o.shownPanes()) |id| {
            const p = o.tabs.paneState(id).path;
            if (!app.paths.isNonDirectoryPath(p)) list.append(w.ex.gpa, p) catch {};
        };
        w.ex.backend.setWatchedDirs(list.items);
    }

    /// Selected paths of the active pane, in visible order (frame arena or `a`).
    pub fn selectedPaths(w: *Win, a: Allocator) ![]const []const u8 {
        const p = w.tabs.currentPane();
        const vis = w.tabs.visibleEntries(null);
        var out: std.ArrayList([]const u8) = .empty;
        for (vis) |e| if (p.isSelected(e.path)) try out.append(a, e.path);
        if (out.items.len < p.selected.items.len) {
            for (p.selected.items) |s| {
                const found = for (out.items) |o| {
                    if (std.mem.eql(u8, o, s)) break true;
                } else false;
                if (!found) try out.append(a, s);
            }
        }
        return out.items;
    }
};

/// Loads a pane's listing on a worker. The result goes to the window that
/// asked if it is still open (looked up by serial).
const LoadJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    ex: *Explorer,
    serial: u32,
    pane: PaneId,
    key: app.listing.Key,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    show_hidden: bool,
    wsl: []const app.shared.WslDistro,
    tagged: []const []const u8,
    archive_password: ?[]const u8 = null,
    result: anyerror!fs.Listing = error.Cancelled,
    /// The OS name order of the listing's names (Windows), in `arena`.
    ranks: ?[]u32 = null,

    fn start(w: *Win, id: PaneId, key: app.listing.Key, path: []const u8) !void {
        const ex = w.ex;
        const j = try ex.gpa.create(LoadJob);
        errdefer ex.gpa.destroy(j);
        j.* = .{ .ex = ex, .serial = w.serial, .pane = id, .key = key, .arena = .init(ex.gpa), .path = "", .show_hidden = ex.prefs.show_hidden, .wsl = &.{}, .tagged = &.{} };
        errdefer j.arena.deinit();
        const a = j.arena.allocator();
        j.path = try a.dupe(u8, path);
        if (app.paths.isTagView(path)) {
            if (app.tags.colorFromPath(path)) |c| {
                const list = try ex.tags.pathsForColor(a, c);
                j.tagged = try app.strings.dupeList(a, list);
            }
        }
        if (app.paths.isLinuxView(path)) {
            const list = try a.alloc(app.shared.WslDistro, ex.shared.wsl.len);
            for (ex.shared.wsl, list) |d, *o| o.* = .{ .name = try a.dupe(u8, d.name), .path = try a.dupe(u8, d.path), .version = d.version, .is_default = d.is_default };
            j.wsl = list;
        }
        if (try app.archive_path.parse(a, path)) |parsed| {
            if (ex.passwords.get(parsed.archive)) |pw| j.archive_password = try a.dupe(u8, pw);
        }
        jobs.submit(&j.job);
    }

    fn run(jb: *jobs.Job) void {
        const j: *LoadJob = @fieldParentPtr("job", jb);
        if (app.archive_path.parse(j.arena.allocator(), j.path) catch null) |parsed| {
            j.result = j.ex.archives.listArchiveDir(parsed.archive, parsed.inner, j.archive_password);
            return;
        }
        j.result = app.listing.load(j.ex.gpa, j.ex.backend, j.path, j.show_hidden, j.wsl, j.tagged);
        j.ranks = name_order.rank(j.ex.os, j.arena.allocator(), j.result);
    }

    fn done(jb: *jobs.Job) void {
        const j: *LoadJob = @fieldParentPtr("job", jb);
        const ex = j.ex;
        defer {
            j.arena.deinit();
            ex.gpa.destroy(j);
        }
        const w = ex.winBySerial(j.serial) orelse {
            if (j.result) |l| {
                var x = l;
                x.deinit();
            } else |_| {}
            return;
        };
        const i = @backingInt(j.pane);
        if (app.paths.isArchiveView(j.path)) {
            if (j.result) |_| archive_ops.listingLoaded(w, j.path) else |e| archive_ops.listingFailed(w, j.path, @errorName(e));
        }
        const fresh = if (w.pv(j.pane).key) |k| k.eql(j.key) else false;
        if (fresh) if (j.result) |l| w.names[i].set(l.entries, j.ranks) else |_| {};
        w.pv(j.pane).apply(ex.gpa, j.key, j.result);
        w.listing_gen[i] +%= 1;
        // The window may have moved on: `apply` dropped a stale result.
        w.sync();
        ex.redraw();
    }
};
