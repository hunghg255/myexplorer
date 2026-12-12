//! The quick-search engine (Rust `index.rs`): app list, file volumes or
//! the service connection, MRU counts, status and ranked search. One per
//! app; every method is thread-safe. Blocking calls (`status`, `search`)
//! belong on a `jobs` worker (async.zig); `snapshot` is main-thread safe.
//! Background indexing, USN polling and heartbeats: indexer.zig.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const query = @import("query.zig");
const rank = @import("rank.zig");
const apps_mod = @import("apps.zig");
const volume = @import("volume.zig");
const protocol = @import("protocol.zig");
const pipe_client = @import("pipe_client.zig");
const service_ctl = @import("service_ctl.zig");
const sys = @import("sys.zig");
const indexer = @import("indexer.zig");
const Mru = @import("mru.zig").Mru;
const VolumeIndex = volume.VolumeIndex;

pub const Config = struct {
    /// Use the index service when it answers (off in tests).
    use_service: bool = true,
    /// When elevated, MFT-scan every fixed NTFS drive (off in tests: CI
    /// runners are elevated, and a whole-drive scan ignores the roots).
    use_mft: bool = true,
    /// Fallback roots; null: the working folder and the user's folders.
    fallback_roots: ?[]const []const u8 = null,
    /// Without elevation or service, walk whole fixed drives instead of the
    /// user folders (Rust indexes user folders only).
    fallback_fixed_drives: bool = false,
    /// Shortcut roots for the app list; null: from the environment.
    app_roots: ?apps_mod.Roots = null,
};

pub const Engine = struct {
    gpa: Allocator,
    io: Io,
    config: Config,

    /// Guards every field down to `heartbeat_epoch`.
    lock: Io.RwLock = .init,
    state: types.State = .idle,
    mode: types.Mode = .idle,
    volumes: std.ArrayList(VolumeIndex) = .empty,
    apps: ?apps_mod.AppList = null,
    scan_ms: f64 = 0,
    usn_watching: bool = false,
    error_message: ?[]u8 = null,
    mru: Mru,
    service_indexed_files: u32 = 0,
    service_volumes: std.ArrayList([]u8) = .empty,
    service_version: ?[]u8 = null,
    heartbeat_epoch: u64 = 0,
    include_drives: std.ArrayList([]u8) = .empty,

    /// Bumped by start/stop: background work of an older generation quits.
    generation: std.atomic.Value(u64) = .init(0),
    ui_idle: std.atomic.Value(bool) = .init(false),
    /// Background tasks (indexer, USN loop, heartbeat, watchers).
    group: Io.Group = .init,
    group_lock: Io.Mutex = .init,

    pub fn create(gpa: Allocator, io: Io, config: Config) Allocator.Error!*Engine {
        const e = try gpa.create(Engine);
        e.* = .{ .gpa = gpa, .io = io, .config = config, .mru = .init(gpa) };
        return e;
    }

    /// Stops background work, waits for it, frees everything.
    pub fn destroy(e: *Engine) void {
        _ = e.generation.fetchAdd(1, .acq_rel);
        e.group.cancel(e.io);
        e.clearVolumes();
        if (e.apps) |*a| a.deinit();
        e.volumes.deinit(e.gpa);
        e.mru.deinit();
        e.setError(null);
        e.clearServiceVolumes();
        e.service_volumes.deinit(e.gpa);
        if (e.service_version) |v| e.gpa.free(v);
        for (e.include_drives.items) |d| e.gpa.free(d);
        e.include_drives.deinit(e.gpa);
        const gpa = e.gpa;
        gpa.destroy(e);
    }

    /// Starts `func(args)` as a background task of the engine (inline when
    /// the Io has no threads).
    pub fn spawn(e: *Engine, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func))) void {
        e.group_lock.lockUncancelable(e.io);
        const r = e.group.concurrent(e.io, func, args);
        e.group_lock.unlock(e.io);
        r catch @call(.auto, func, args);
    }

    pub fn currentGeneration(e: *Engine) u64 {
        return e.generation.load(.acquire);
    }

    // Field helpers: callers hold `lock` for writing.

    pub fn clearVolumes(e: *Engine) void {
        for (e.volumes.items) |*v| v.deinit();
        e.volumes.clearRetainingCapacity();
    }

    pub fn setError(e: *Engine, msg: ?[]const u8) void {
        if (e.error_message) |m| e.gpa.free(m);
        e.error_message = if (msg) |m| e.gpa.dupe(u8, m) catch null else null;
    }

    fn clearServiceVolumes(e: *Engine) void {
        for (e.service_volumes.items) |v| e.gpa.free(v);
        e.service_volumes.clearRetainingCapacity();
    }

    fn localCount(e: *const Engine) u32 {
        var n: u32 = 0;
        for (e.volumes.items) |v| n +|= v.live_count;
        return n;
    }

    /// Takes the service's status into the engine (Rust `probe_and_sync_service`);
    /// returns whether a heartbeat loop should start for `epoch`.
    pub fn applyServiceStatus(e: *Engine, s: protocol.Status, epoch: u64) bool {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        if (e.mode != .service) e.clearVolumes();
        e.mode = .service;
        e.state = types.State.parse(s.state);
        e.service_indexed_files = s.indexed_files;
        e.clearServiceVolumes();
        for (s.indexed_volumes) |v| {
            const d = e.gpa.dupe(u8, v) catch break;
            e.service_volumes.append(e.gpa, d) catch {
                e.gpa.free(d);
                break;
            };
        }
        if (e.service_version) |v| e.gpa.free(v);
        e.service_version = if (s.service_version) |v| e.gpa.dupe(u8, v) catch null else null;
        e.scan_ms = s.scan_ms;
        e.usn_watching = s.usn_watching;
        e.setError(s.error_message);
        if (e.heartbeat_epoch == epoch) return false;
        e.heartbeat_epoch = epoch;
        return true;
    }

    /// Asks the service for its status and syncs; false when unreachable.
    fn probeAndSync(e: *Engine) bool {
        if (!e.config.use_service) return false;
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const resp = pipe_client.send(arena.allocator(), .status) catch return false;
        if (resp != .status) return false;
        const epoch = e.currentGeneration();
        if (e.applyServiceStatus(resp.status, epoch)) e.spawn(indexer.heartbeatLoop, .{ e, epoch });
        return true;
    }

    fn pingService(e: *Engine) bool {
        if (!e.config.use_service) return false;
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const resp = pipe_client.send(arena.allocator(), .status) catch return false;
        return resp == .status;
    }

    /// The status without touching the pipe or the disk (main-thread safe).
    pub fn snapshot(e: *Engine, gpa: Allocator) Allocator.Error!types.IndexStatus {
        var s: types.IndexStatus = .{ .arena = .init(gpa) };
        errdefer s.deinit();
        const a = s.arena.allocator();
        e.lock.lockSharedUncancelable(e.io);
        defer e.lock.unlockShared(e.io);
        s.state = e.state;
        s.mode = e.mode;
        s.service_connected = e.mode == .service;
        s.indexed_apps = if (e.apps) |l| @intCast(l.items.len) else 0;
        s.scan_ms = e.scan_ms;
        s.usn_watching = e.usn_watching;
        s.error_message = if (e.error_message) |m| try a.dupe(u8, m) else null;
        var vols: std.ArrayList([]const u8) = .empty;
        if (e.mode == .service) {
            s.indexed_files = e.service_indexed_files;
            for (e.service_volumes.items) |v| try vols.append(a, try a.dupe(u8, v));
        } else {
            s.indexed_files = e.localCount();
            for (e.volumes.items) |v| try vols.append(a, try a.dupe(u8, v.root));
        }
        s.indexed_volumes = vols.items;
        return s;
    }

    /// The full status (Rust `status`): probes the service (<= 2.5 s) when
    /// indexing is on, checks install and update state. Blocking.
    pub fn status(e: *Engine, gpa: Allocator) Allocator.Error!types.IndexStatus {
        const elevated = sys.isElevated();
        e.lock.lockSharedUncancelable(e.io);
        const should_probe = e.state != .idle;
        e.lock.unlockShared(e.io);
        var connected = false;
        if (should_probe) {
            connected = e.probeAndSync();
            if (!connected) {
                e.lock.lockUncancelable(e.io);
                if (e.mode == .service) {
                    e.mode = .idle;
                    e.state = .idle;
                    e.service_indexed_files = 0;
                    e.clearServiceVolumes();
                    if (e.service_version) |v| e.gpa.free(v);
                    e.service_version = null;
                    e.usn_watching = false;
                }
                e.lock.unlock(e.io);
            }
        }
        const installed = connected or e.pingService() or service_ctl.isInstalledOnDisk(gpa, e.io);
        var version_buf: [64]u8 = undefined;
        e.lock.lockSharedUncancelable(e.io);
        const version: ?[]const u8 = if (e.service_version) |v| version_buf[0..@min(v.len, version_buf.len)] else null;
        if (e.service_version) |v| @memcpy(version_buf[0..@min(v.len, version_buf.len)], v[0..@min(v.len, version_buf.len)]);
        e.lock.unlockShared(e.io);
        var s = try e.snapshot(gpa);
        s.is_elevated = elevated;
        s.service_connected = connected;
        s.service_installed = installed;
        s.service_update_available = installed and service_ctl.isUpdateAvailable(gpa, e.io, connected, version);
        return s;
    }

    /// Starts or restarts indexing of `include_drives` (empty: all fixed
    /// drives) in the background; the state is `indexing` at once.
    pub fn startIndex(e: *Engine, include_drives: []const []const u8) Allocator.Error!void {
        const drives = try e.gpa.alloc([]u8, include_drives.len);
        var made: usize = 0;
        errdefer {
            for (drives[0..made]) |d| e.gpa.free(d);
            e.gpa.free(drives);
        }
        for (include_drives, drives) |src, *d| {
            d.* = try e.gpa.dupe(u8, src);
            made += 1;
        }
        const epoch = e.generation.fetchAdd(1, .acq_rel) + 1;
        e.lock.lockUncancelable(e.io);
        const was_service = e.mode == .service;
        e.state = .indexing;
        e.setError(null);
        e.usn_watching = false;
        for (e.include_drives.items) |d| e.gpa.free(d);
        e.include_drives.clearRetainingCapacity();
        for (drives) |d| e.include_drives.append(e.gpa, e.gpa.dupe(u8, d) catch continue) catch {};
        e.lock.unlock(e.io);
        e.spawn(indexer.indexTask, .{ e, epoch, drives, was_service });
    }

    /// Indexes again with the drives of the last `startIndex`.
    pub fn rebuild(e: *Engine) Allocator.Error!void {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        var list: std.ArrayList([]const u8) = .empty;
        e.lock.lockSharedUncancelable(e.io);
        for (e.include_drives.items) |d| list.append(arena.allocator(), arena.allocator().dupe(u8, d) catch continue) catch {};
        e.lock.unlockShared(e.io);
        return e.startIndex(list.items);
    }

    /// Stops indexing, USN polling and heartbeats; frees the index.
    pub fn stopIndex(e: *Engine) void {
        _ = e.generation.fetchAdd(1, .acq_rel);
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        e.state = .idle;
        e.mode = .idle;
        e.clearVolumes();
        e.volumes.clearAndFree(e.gpa);
        if (e.apps) |*a| a.deinit();
        e.apps = null;
        if (e.service_version) |v| e.gpa.free(v);
        e.service_version = null;
        e.scan_ms = 0;
        e.usn_watching = false;
        e.setError(null);
    }

    /// The UI went to the tray (or came back): pauses in-process USN polling
    /// and tells the service, which then trims its memory.
    pub fn setIdle(e: *Engine, idle: bool) void {
        if (e.ui_idle.swap(idle, .acq_rel) == idle) return;
        e.lock.lockSharedUncancelable(e.io);
        const service = e.mode == .service;
        e.lock.unlockShared(e.io);
        if (service) e.spawn(indexer.sendSetIdle, .{ e, idle });
    }

    pub fn recordUsage(e: *Engine, path: []const u8) Allocator.Error!void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        try e.mru.record(path);
    }

    pub fn hydrateMru(e: *Engine, entries: []const types.MruEntry) Allocator.Error!void {
        e.lock.lockUncancelable(e.io);
        defer e.lock.unlock(e.io);
        try e.mru.hydrate(entries);
    }

    /// The MRU table as persisted JSON (see mru.zig); caller frees.
    pub fn saveMru(e: *Engine, gpa: Allocator) Allocator.Error![]u8 {
        e.lock.lockSharedUncancelable(e.io);
        defer e.lock.unlockShared(e.io);
        return e.mru.save(gpa);
    }

    /// Ranked apps and files for `raw` (Rust `search`). `scope`: "all",
    /// "apps", "files", "folder" (descendants of `current_dir`), "folders";
    /// `limit` is clamped to 1..200. Blocking.
    pub fn search(e: *Engine, gpa: Allocator, raw: []const u8, scope: []const u8, current_dir: []const u8, limit_in: u32) Allocator.Error!types.SearchResponse {
        const started = Io.Timestamp.now(e.io, .awake);
        const limit: usize = std.math.clamp(limit_in, 1, 200);
        var resp: types.SearchResponse = .empty(gpa);
        errdefer resp.deinit();
        const a = resp.arena.allocator();
        const q = try query.parse(a, raw, scope);
        var hits: std.ArrayList(types.SearchHit) = .empty;

        e.lock.lockSharedUncancelable(e.io);
        const use_service = e.mode == .service;
        var total: u32 = if (use_service) e.service_indexed_files else e.localCount();
        if (q.wantsApps()) if (e.apps) |l| {
            const r = rank.searchApps(a, l.items, &e.mru, &q, limit) catch |err| {
                e.lock.unlockShared(e.io);
                return err;
            };
            hits.appendSlice(a, r) catch |err| {
                e.lock.unlockShared(e.io);
                return err;
            };
        };
        var mru_copy: ?Mru = if (use_service and q.wantsFiles()) e.mru.clone(a) catch null else null;
        e.lock.unlockShared(e.io);

        if (q.wantsFiles()) {
            var served = false;
            if (use_service) {
                if (pipe_client.send(a, .{ .search = .{ .query = raw, .scope = scope, .current_dir = current_dir, .limit = @intCast(limit) } })) |r| {
                    if (r == .search) {
                        served = true;
                        total = r.search.total_indexed;
                        for (r.search.items) |h| {
                            var hit = h;
                            if (mru_copy) |*m| hit.score += m.boost(h.path);
                            try hits.append(a, hit);
                        }
                    }
                } else |_| {}
            }
            if (!served) {
                e.lock.lockSharedUncancelable(e.io);
                defer e.lock.unlockShared(e.io);
                if (use_service) total = e.localCount();
                try hits.appendSlice(a, try rank.searchVolumes(e.gpa, e.io, a, e.volumes.items, &e.mru, &q, current_dir, limit));
            }
        }
        std.mem.sort(types.SearchHit, hits.items, {}, types.SearchHit.better);
        resp.items = hits.items[0..@min(hits.items.len, limit)];
        resp.total_indexed = total;
        resp.calc_result = q.calc_result;
        const ns = started.untilNow(e.io, .awake).toNanoseconds();
        resp.elapsed_ms = types.roundMs(@as(f64, @floatFromInt(ns)) / 1e6, 100);
        return resp;
    }
};
