//! Quick search for the app (VeloFiles' launcher.ts runtime part): the
//! core/search Engine's lifecycle (create, MRU hydrate/save, start/stop
//! indexing as `quick_search_enabled` changes, status polling while it
//! indexes), the launcher's queries (instant app hits, a debounced
//! `SearchJob` for files), the ranked results (app/launcher.zig) and
//! running them (search_run.zig). Timers: `tick` / `nextDelay`.
const std = @import("std");
const app = @import("../app/app.zig");
const search = @import("../core/search/search.zig");
const jobs = @import("../core/jobs.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
const LauncherView = @import("../ui/launcher/state.zig").State;
const run_mod = @import("search_run.zig");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.search);

/// Status polls while the index builds.
pub const status_poll_ms = 300;
/// Status polls after a service install / uninstall, and how many.
pub const service_poll_ms = 400;
pub const service_install_polls = 40;
pub const service_uninstall_polls = 25;
pub const file_limit = 48;

pub const Options = struct {
    config: search.Config = .{},
    /// The app's arguments, for "relaunch as administrator".
    args: []const []const u8 = &.{},
};

pub const ServiceAction = enum { none, installing, updating, uninstalling };

/// A window to bring forward after a launcher action (floating launcher).
pub const FocusHook = struct {
    ctx: ?*anyopaque = null,
    func: ?*const fn (ctx: ?*anyopaque, w: *Win) void = null,
};

pub const Search = struct {
    gpa: Allocator,
    ex: *Explorer,
    config: search.Config,
    args: []const []const u8,
    engine: ?*search.Engine = null,
    /// The launcher's query, scope, selection and notice.
    launcher: app.launcher.Launcher = .{},
    view: LauncherView = .{},
    /// The last status (owned); null before the first.
    status: ?search.IndexStatus = null,
    running: bool = false,
    /// File search: the newest request, the response shown and its query.
    seq: u32 = 0,
    shown_seq: u32 = 0,
    files: ?search.SearchResponse = null,
    files_query: std.ArrayList(u8) = .empty,
    due_ms: ?i64 = null,
    /// Instant app hits of the current query.
    apps: ?search.SearchResponse = null,
    results: ?app.launcher.Results = null,
    results_sig: u64 = 0,
    next_status_ms: ?i64 = null,
    status_job: bool = false,
    service_action: ServiceAction = .none,
    service_polls: u32 = 0,
    service_update_dismissed: bool = false,
    mru_dirty: bool = false,
    focus: FocusHook = .{},
    version: u32 = 0,

    pub fn init(s: *Search, ex: *Explorer, o: Options) void {
        s.* = .{ .gpa = ex.gpa, .ex = ex, .config = o.config, .args = o.args };
    }

    pub fn deinit(s: *Search) void {
        s.saveMru();
        s.clearResults();
        if (s.files) |*r| r.deinit();
        if (s.apps) |*r| r.deinit();
        if (s.status) |*st| st.deinit();
        s.files_query.deinit(s.gpa);
        s.launcher.deinit(s.gpa);
        if (s.engine) |e| e.destroy();
        s.* = undefined;
    }

    pub fn changed(s: *Search) void {
        s.version +%= 1;
        s.ex.redraw();
    }

    // Lifecycle -----------------------------------------------------------

    /// Follows `quick_search_enabled` (call each frame and tick: cheap).
    pub fn sync(s: *Search) void {
        const want = s.ex.prefs.quick_search_enabled;
        if (want == s.running) return;
        if (want) s.start() else s.stop();
    }

    fn start(s: *Search) void {
        s.running = true;
        const e = s.engine orelse blk: {
            const e = search.Engine.create(s.gpa, s.ex.io, s.config) catch return;
            s.engine = e;
            s.hydrateMru();
            break :blk e;
        };
        var st = e.snapshot(s.gpa) catch return;
        defer st.deinit();
        if (st.state == .idle) e.startIndex(&.{}) catch |err| log.warn("startIndex: {s}", .{@errorName(err)});
        s.refreshStatus(true);
        s.changed();
    }

    fn stop(s: *Search) void {
        s.running = false;
        if (s.engine) |e| e.stopIndex();
        s.launcher.close();
        s.clearResults();
        s.next_status_ms = null;
        s.due_ms = null;
        s.refreshStatus(false);
        s.changed();
    }

    /// The app went to the tray (or came back): the index sleeps lightly.
    pub fn setIdle(s: *Search, idle: bool) void {
        if (s.engine) |e| e.setIdle(idle);
    }

    pub fn rebuildIndex(s: *Search) void {
        const e = s.engine orelse return;
        e.rebuild() catch return;
        s.refreshStatus(false);
        s.changed();
    }

    /// The state of the index, `.idle` without an engine.
    pub fn state(s: *const Search) search.State {
        return if (s.status) |st| st.state else .idle;
    }

    // Status ---------------------------------------------------------------

    /// Takes the engine's status now (`full`: on a worker, with the service
    /// probe) and polls again while it indexes.
    pub fn refreshStatus(s: *Search, full: bool) void {
        const e = s.engine orelse return;
        if (full) {
            if (s.status_job) return;
            s.status_job = true;
            search.StatusJob.start(s.gpa, e, s, onStatus) catch {
                s.status_job = false;
            };
        } else if (e.snapshot(s.gpa)) |st| s.setStatus(st) else |_| {}
    }

    fn onStatus(ctx: ?*anyopaque, r: ?search.IndexStatus) void {
        const s: *Search = @ptrCast(@alignCast(ctx.?));
        s.status_job = false;
        if (r) |st| s.setStatus(st);
    }

    fn setStatus(s: *Search, st: search.IndexStatus) void {
        var next = st;
        // A snapshot does not probe the service: keep what the last full status said.
        if (s.status) |*old| {
            if (!next.service_installed and old.service_installed and next.mode != .service) {
                next.service_installed = old.service_installed;
                next.service_update_available = old.service_update_available;
                next.is_elevated = old.is_elevated;
            }
            old.deinit();
        }
        s.status = next;
        s.next_status_ms = if (next.state == .indexing or s.service_polls > 0) s.ex.now() + status_poll_ms else null;
        s.changed();
    }

    // Queries ---------------------------------------------------------------

    pub fn open(s: *Search, scope: ?app.launcher.Scope) void {
        if (!s.ex.prefs.quick_search_enabled) return;
        const was = s.launcher.open;
        s.launcher.openWith(scope);
        if (!was) {
            s.view.input.clear();
            s.queryChanged(false);
        }
        s.refreshStatus(false);
        s.changed();
    }

    pub fn close(s: *Search) void {
        if (!s.launcher.open) return;
        s.launcher.close();
        s.saveMru();
        s.changed();
    }

    pub fn toggle(s: *Search) void {
        if (s.launcher.open) s.close() else s.open(null);
    }

    pub fn setQuery(s: *Search, q: []const u8) void {
        if (std.mem.eql(u8, q, s.launcher.query.items)) return;
        s.launcher.setQuery(s.gpa, q) catch return;
        s.queryChanged(false);
    }

    pub fn cycleScope(s: *Search) void {
        s.setScope(s.launcher.scope.next());
    }

    pub fn setScope(s: *Search, scope: app.launcher.Scope) void {
        s.launcher.setScope(scope);
        s.queryChanged(true);
    }

    pub fn moveSelection(s: *Search, delta: i64) void {
        s.launcher.moveSelection(delta, s.items().len);
        s.changed();
    }

    /// The instant tier now, the file search after the debounce.
    fn queryChanged(s: *Search, scope_change: bool) void {
        const q = s.launcher.query.items;
        const scope = s.launcher.scope;
        if (s.apps) |*r| r.deinit();
        s.apps = null;
        if (s.engine) |e| if (scope != .files and std.mem.trim(u8, q, " \t").len > 0) {
            // Apps only: in memory, no disk or pipe.
            s.apps = e.search(s.gpa, q, "apps", "", file_limit) catch null;
        };
        if (app.launcher.needsFileSearch(q, scope, s.ex.prefs.file_tags_enabled) and s.engine != null) {
            s.seq +%= 1;
            const delay: i64 = if (scope_change) 0 else app.launcher.query_debounce_ms;
            s.due_ms = s.ex.now() + delay;
            if (delay == 0) s.startFileSearch();
        } else {
            s.due_ms = null;
            s.seq +%= 1;
            s.shown_seq = s.seq;
            if (s.files) |*r| r.deinit();
            s.files = null;
            s.files_query.clearRetainingCapacity();
        }
        s.ex.ensureTick();
        s.changed();
    }

    fn startFileSearch(s: *Search) void {
        s.due_ms = null;
        const e = s.engine orelse return;
        const dir = if (primaryWin(s.ex)) |w| w.tabs.currentPath() else "";
        const req: search.SearchRequest = .{ .query = s.launcher.query.items, .scope = @tagName(s.launcher.scope), .current_dir = if (app.paths.isNonDirectoryPath(dir)) "" else dir, .limit = file_limit };
        const ctx = s.gpa.create(Pending) catch return;
        ctx.* = .{ .s = s, .seq = s.seq, .query = s.gpa.dupe(u8, req.query) catch {
            s.gpa.destroy(ctx);
            return;
        } };
        search.SearchJob.start(s.gpa, e, req, ctx, onFiles) catch {
            s.gpa.free(ctx.query);
            s.gpa.destroy(ctx);
        };
    }

    const Pending = struct { s: *Search, seq: u32, query: []u8 };

    fn onFiles(ctx: ?*anyopaque, r: ?search.SearchResponse) void {
        const p: *Pending = @ptrCast(@alignCast(ctx.?));
        const s = p.s;
        defer {
            s.gpa.free(p.query);
            s.gpa.destroy(p);
        }
        var resp = r orelse return;
        // Newer than what is shown, or dropped.
        const newer = @as(i32, @bitCast(p.seq -% s.shown_seq)) > 0;
        if (!newer) {
            resp.deinit();
            return;
        }
        if (s.files) |*old| old.deinit();
        s.files = resp;
        s.shown_seq = p.seq;
        s.files_query.clearRetainingCapacity();
        s.files_query.appendSlice(s.gpa, p.query) catch {};
        s.changed();
    }

    /// Whether a newer file search than the hits shown is on its way.
    pub fn searching(s: *const Search) bool {
        return s.due_ms != null or s.shown_seq != s.seq;
    }

    // Results ------------------------------------------------------------

    fn clearResults(s: *Search) void {
        if (s.results) |*r| r.deinit();
        s.results = null;
        s.results_sig = 0;
    }

    fn resultsSig(s: *const Search) u64 {
        var h = std.hash.Wyhash.init(7);
        h.update(std.mem.asBytes(&s.launcher.version));
        h.update(std.mem.asBytes(&s.version));
        h.update(std.mem.asBytes(&s.ex.prefs.version));
        h.update(std.mem.asBytes(&s.ex.tags.version));
        h.update(s.launcher.query.items);
        return h.final() | 1;
    }

    /// The ranked items of the current query (cached until it changes).
    pub fn items(s: *Search) []const app.launcher.Item {
        const sig = s.resultsSig();
        if (s.results != null and sig == s.results_sig) return s.results.?.items;
        s.clearResults();
        s.results = s.buildResults() catch return &.{};
        s.results_sig = sig;
        return s.results.?.items;
    }

    fn buildResults(s: *Search) !app.launcher.Results {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const prefs = &s.ex.prefs;
        const q = s.launcher.query.items;
        var apps: []app.launcher.Hit = &.{};
        if (s.apps) |r| apps = try toHits(a, r.items);
        var files: []app.launcher.Hit = &.{};
        if (s.files) |r| {
            files = try toHits(a, r.items);
            if (s.searching() and !std.mem.eql(u8, s.files_query.items, q)) files = try app.launcher.narrowHits(a, files, q);
        }
        var favs: std.ArrayList(app.prefs.Favorite) = .empty;
        try favs.appendSlice(a, prefs.favorites.items);
        try favs.appendSlice(a, prefs.quick_grid.items);
        return app.launcher.results(s.gpa, .{
            .query = q,
            .scope = s.launcher.scope,
            .tags_enabled = prefs.file_tags_enabled,
            .tags = &s.ex.tags,
            .apps = apps,
            .files = files,
            .favorites = favs.items,
        });
    }

    /// The hit counts and time of the shown file search.
    pub fn meta(s: *const Search) ?struct { count: usize, ms: f64 } {
        const r = s.files orelse return null;
        return .{ .count = r.items.len, .ms = r.elapsed_ms };
    }

    /// Runs the selected item (Enter; Shift/Ctrl+Enter reveals). `w`: the
    /// window it acts in, null for the primary one.
    pub fn activate(s: *Search, w: ?*Win, reveal: bool) void {
        const list = s.items();
        const item = s.launcher.current(list) orelse return;
        run_mod.run(s, item, w, reveal);
    }

    pub fn activateIndex(s: *Search, index: usize, w: ?*Win, reveal: bool) void {
        s.launcher.select(@intCast(index), s.items().len);
        s.activate(w, reveal);
    }

    pub fn recordUsage(s: *Search, path: []const u8) void {
        const e = s.engine orelse return;
        e.recordUsage(path) catch return;
        s.mru_dirty = true;
    }

    pub fn notice(s: *Search, msg: []const u8) void {
        s.launcher.showNotice(s.gpa, msg, s.ex.now()) catch {};
        s.ex.ensureTick();
        s.changed();
    }

    // The index service ---------------------------------------------------

    pub const installService = run_mod.installService;
    pub const uninstallService = run_mod.uninstallService;
    pub const relaunchAsAdmin = run_mod.relaunchAsAdmin;

    pub fn dismissServiceUpdate(s: *Search) void {
        s.service_update_dismissed = true;
        s.changed();
    }

    /// Whether the "service update" banner shows.
    pub fn serviceUpdateBanner(s: *const Search) bool {
        const st = s.status orelse return false;
        return s.running and st.service_installed and st.service_update_available and !s.service_update_dismissed;
    }

    // MRU -------------------------------------------------------------------

    fn hydrateMru(s: *Search) void {
        const e = s.engine orelse return;
        const d = s.ex.config_dir orelse return;
        const store: app.persist.Store = .{ .io = s.ex.io, .dir = d };
        const text = (store.read(s.gpa, app.persist.keys.mru) catch null) orelse return;
        defer s.gpa.free(text);
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const entries = parseMru(arena.allocator(), text) catch return;
        e.hydrateMru(entries) catch {};
    }

    pub fn saveMru(s: *Search) void {
        if (!s.mru_dirty) return;
        const e = s.engine orelse return;
        const d = s.ex.config_dir orelse {
            s.mru_dirty = false;
            return;
        };
        const text = e.saveMru(s.gpa) catch return;
        defer s.gpa.free(text);
        const store: app.persist.Store = .{ .io = s.ex.io, .dir = d };
        store.write(app.persist.keys.mru, text) catch |err| log.warn("saving MRU: {s}", .{@errorName(err)});
        s.mru_dirty = false;
    }

    // Timers ----------------------------------------------------------------

    /// Ms until the next timer is due (null: none).
    pub fn nextDelay(s: *const Search, now: i64) ?u64 {
        var best: ?i64 = null;
        for ([_]?i64{ s.due_ms, s.next_status_ms, if (s.launcher.notice != null) s.launcher.notice_until_ms else null }) |d| {
            const v = d orelse continue;
            if (best == null or v < best.?) best = v;
        }
        const b = best orelse return null;
        return @intCast(@max(0, b - now));
    }

    /// The timer fired: starts due searches and status polls. True when
    /// something shown changed.
    pub fn tick(s: *Search, now: i64) bool {
        s.sync();
        const v = s.version;
        if (s.due_ms) |d| if (now >= d) s.startFileSearch();
        if (s.next_status_ms) |d| if (now >= d) {
            s.next_status_ms = null;
            if (s.service_polls > 0) {
                s.service_polls -= 1;
                if (s.service_polls == 0) s.service_action = .none;
                s.refreshStatus(true);
            } else s.refreshStatus(false);
        };
        const lv = s.launcher.version;
        s.launcher.tick(s.gpa, now);
        if (s.mru_dirty and !s.launcher.open) s.saveMru();
        return s.version != v or s.launcher.version != lv;
    }
};

fn toHits(a: Allocator, hits: []const search.SearchHit) ![]app.launcher.Hit {
    const out = try a.alloc(app.launcher.Hit, hits.len);
    for (hits, out) |h, *o| o.* = .{
        .kind = switch (h.kind) {
            .app => .app,
            .folder => .folder,
            .file => .file,
        },
        .name = h.name,
        .path = h.path,
        .parent_dir = h.parent_dir,
        .extension = h.extension,
        .score = h.score,
    };
    return out;
}

/// `[{"path","count"}]` as engine entries (strings in `a`).
pub fn parseMru(a: Allocator, text: []const u8) ![]search.MruEntry {
    const p = app.persist;
    const root = p.parse(a, text) orelse return &.{};
    const list = p.asArray(root) orelse return &.{};
    var out: std.ArrayList(search.MruEntry) = .empty;
    for (list) |v| {
        const path = p.asStr(p.field(v, "path")) orelse continue;
        const n = p.asNum(p.field(v, "count")) orelse continue;
        if (path.len == 0 or !(n > 0)) continue;
        try out.append(a, .{ .path = path, .count = @intFromFloat(@min(@floor(n), 1e9)) });
    }
    return out.items;
}

/// The window launcher actions go to: the primary one, else the first.
pub fn primaryWin(ex: *Explorer) ?*Win {
    for (ex.wins.items) |w| if (w.tabs.is_primary) return w;
    return if (ex.wins.items.len > 0) ex.wins.items[0] else null;
}

test {
    _ = @import("search_glue_test.zig");
}
