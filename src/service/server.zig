//! The index service's corpus and request handling (Rust
//! `velofiles_index_service.rs::SharedService`): starts in a low-memory
//! `standby`, wakes and indexes every fixed drive (MFT + USN, directory
//! walks for ReFS/exFAT with change watchers) when the app connects, goes
//! to light sleep (USN polling paused, working set trimmed) when the UI is
//! idle or no search came for 15 s, and frees the index 20 s after the last
//! request. Portable except for the drive scan, USN and trimming; tests
//! run it over temp trees through `Config.roots`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const search = @import("../core/search/search.zig");
const svc = @import("../platform/win32/service.zig");
const protocol = search.protocol;
const types = search.types;
const VolumeIndex = search.VolumeIndex;
const Scan = @import("scan.zig");

pub const idle_standby_ms = 20_000;
pub const light_sleep_idle_ms = 15_000;
pub const watchdog_ms = 3_000;
pub const usn_poll_ms = 1_500;
pub const usn_sleep_ms = 2_000;
pub const acceptor_workers = 4;

pub const Config = struct {
    /// Walk these trees instead of the fixed drives (tests, diagnostics).
    roots: ?[]const []const u8 = null,
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    config: Config,

    /// Guards the corpus: `state` down to `error_message`.
    lock: Io.RwLock = .init,
    state: types.State = .standby,
    volumes: std.ArrayList(VolumeIndex) = .empty,
    scan_ms: f64 = 0,
    usn_watching: bool = false,
    error_message: ?[]u8 = null,

    epoch: std.atomic.Value(u64) = .init(0),
    boot: Io.Timestamp,
    last_activity_ms: std.atomic.Value(u64) = .init(0),
    last_search_ms: std.atomic.Value(u64) = .init(0),
    is_standby: std.atomic.Value(bool) = .init(true),
    ui_idle: std.atomic.Value(bool) = .init(false),
    usn_needs_catchup: std.atomic.Value(bool) = .init(false),
    trimmed_since_activity: std.atomic.Value(bool) = .init(true),
    stop: std.atomic.Value(bool) = .init(false),
    /// Working-set trims so far (tests watch it; the OS call is Windows only).
    trims: std.atomic.Value(u32) = .init(0),

    group: Io.Group = .init,
    group_lock: Io.Mutex = .init,

    pub fn create(gpa: Allocator, io: Io, config: Config) Allocator.Error!*Server {
        const s = try gpa.create(Server);
        s.* = .{ .gpa = gpa, .io = io, .config = config, .boot = .now(io, .awake) };
        return s;
    }

    /// Stops every background task, waits for them and frees the corpus.
    pub fn destroy(s: *Server) void {
        s.stop.store(true, .release);
        _ = s.epoch.fetchAdd(1, .acq_rel);
        s.group.cancel(s.io);
        s.clearVolumes();
        s.volumes.deinit(s.gpa);
        s.setError(null);
        const gpa = s.gpa;
        gpa.destroy(s);
    }

    /// Runs `func(args)` as a background task; inline only when `inline_ok`
    /// and the Io has no spare threads (long loops are dropped instead).
    pub fn spawn(s: *Server, comptime func: anytype, args: std.meta.ArgsTuple(@TypeOf(func)), inline_ok: bool) void {
        s.group_lock.lockUncancelable(s.io);
        const r = s.group.concurrent(s.io, func, args);
        s.group_lock.unlock(s.io);
        r catch if (inline_ok) @call(.auto, func, args);
    }

    pub fn nowMs(s: *const Server) u64 {
        const ns = s.boot.untilNow(s.io, .awake).toNanoseconds();
        return @intCast(@divTrunc(@max(ns, 0), std.time.ns_per_ms));
    }

    fn clearVolumes(s: *Server) void {
        for (s.volumes.items) |*v| v.deinit();
        s.volumes.clearRetainingCapacity();
    }

    fn setError(s: *Server, msg: ?[]const u8) void {
        if (s.error_message) |m| s.gpa.free(m);
        s.error_message = if (msg) |m| s.gpa.dupe(u8, m) catch null else null;
    }

    fn trim(s: *Server) void {
        _ = s.trims.fetchAdd(1, .monotonic);
        if (builtin.os.tag == .windows) svc.trimWorkingSet();
    }

    fn touchActivity(s: *Server) void {
        s.last_activity_ms.store(s.nowMs(), .release);
    }

    fn touchSearchActivity(s: *Server) void {
        const now = s.nowMs();
        s.last_activity_ms.store(now, .release);
        s.last_search_ms.store(now, .release);
        s.trimmed_since_activity.store(false, .release);
    }

    fn quietAt(s: *const Server, now: u64) bool {
        return s.ui_idle.load(.acquire) or now -| s.last_search_ms.load(.acquire) >= light_sleep_idle_ms;
    }

    fn maybeTrimForLightSleep(s: *Server) void {
        if (s.is_standby.load(.acquire)) return;
        if (!s.trimmed_since_activity.swap(true, .acq_rel)) s.trim();
    }

    fn wakeIfStandby(s: *Server) void {
        s.touchActivity();
        if (!s.is_standby.load(.acquire)) return;
        s.lock.lockSharedUncancelable(s.io);
        const needs_wake = s.state == .standby;
        s.lock.unlockShared(s.io);
        if (needs_wake) s.triggerScan(&.{});
    }

    /// Frees the index (no heartbeat for 20 s: the app has exited).
    pub fn enterStandby(s: *Server) void {
        _ = s.epoch.fetchAdd(1, .acq_rel);
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (s.state == .standby and s.volumes.items.len == 0) {
                s.is_standby.store(true, .release);
                return;
            }
            s.clearVolumes();
            s.volumes.clearAndFree(s.gpa);
            s.state = .standby;
            s.scan_ms = 0;
            s.usn_watching = false;
            s.setError(null);
        }
        s.is_standby.store(true, .release);
        s.usn_needs_catchup.store(false, .release);
        s.trimmed_since_activity.store(true, .release);
        s.trim();
    }

    fn pollAllUsn(s: *Server) void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        for (s.volumes.items) |*v| if (v.journal_id != 0) {
            _ = search.ntfs.pollUsn(s.gpa, v);
        };
    }

    fn catchUpUsnIfNeeded(s: *Server) void {
        if (s.usn_needs_catchup.swap(false, .acq_rel)) s.pollAllUsn();
    }

    fn prewake(s: *Server) void {
        s.catchUpUsnIfNeeded();
    }

    /// (Re)indexes in the background; the state is `indexing` at once.
    pub fn triggerScan(s: *Server, include_drives: []const []const u8) void {
        const my_epoch = s.epoch.fetchAdd(1, .acq_rel) + 1;
        s.is_standby.store(false, .release);
        s.usn_needs_catchup.store(false, .release);
        s.trimmed_since_activity.store(false, .release);
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            s.state = .indexing;
            s.usn_watching = false;
            s.setError(null);
        }
        const drives = dupeAll(s.gpa, include_drives) catch return;
        s.spawn(scanTask, .{ s, my_epoch, drives }, false);
    }

    /// One watchdog tick (every 3 s): standby after 20 s without requests,
    /// else a light-sleep trim.
    pub fn watchdogStep(s: *Server, now: u64) void {
        if (s.is_standby.load(.acquire)) return;
        if (now -| s.last_activity_ms.load(.acquire) >= idle_standby_ms) return s.enterStandby();
        if (s.quietAt(now)) s.maybeTrimForLightSleep();
    }

    pub fn watchdogLoop(s: *Server) void {
        while (!s.stop.load(.acquire)) {
            s.io.sleep(.fromMilliseconds(watchdog_ms), .awake) catch return;
            if (s.stop.load(.acquire)) return;
            s.watchdogStep(s.nowMs());
        }
    }

    /// Answers one request; strings of the response live in `arena`.
    pub fn handleRequest(s: *Server, arena: Allocator, req: protocol.Request) Allocator.Error!protocol.Response {
        switch (req) {
            .heartbeat => |h| {
                const prev_idle = s.ui_idle.swap(h.idle, .acq_rel);
                s.wakeIfStandby();
                if (h.idle and (!prev_idle or !s.trimmed_since_activity.load(.acquire))) s.maybeTrimForLightSleep();
                return .{ .ack = "ok" };
            },
            .set_idle => |i| {
                s.ui_idle.store(i.idle, .release);
                s.touchActivity();
                if (i.idle) {
                    s.usn_needs_catchup.store(true, .release);
                    s.maybeTrimForLightSleep();
                } else if (!s.is_standby.load(.acquire) and s.usn_needs_catchup.load(.acquire)) {
                    // Drain pending USN records now so the first search sees none.
                    s.spawn(prewake, .{s}, true);
                }
                return .{ .ack = if (i.idle) "idle" else "active" };
            },
            .status => {
                s.wakeIfStandby();
                s.lock.lockSharedUncancelable(s.io);
                defer s.lock.unlockShared(s.io);
                const vols = try arena.alloc([]const u8, s.volumes.items.len);
                var files: u32 = 0;
                for (s.volumes.items, vols) |v, *out| {
                    files +|= v.live_count;
                    out.* = try arena.dupe(u8, v.root);
                }
                return .{ .status = .{
                    .state = s.state.name(),
                    .indexed_files = files,
                    .indexed_volumes = vols,
                    .scan_ms = s.scan_ms,
                    .usn_watching = s.usn_watching,
                    .error_message = if (s.error_message) |m| try arena.dupe(u8, m) else null,
                    .service_version = search.consts.bundled_version,
                } };
            },
            .rebuild => |r| {
                s.touchSearchActivity();
                s.triggerScan(r.include_drives);
                return .{ .ack = "Rebuild triggered" };
            },
            .search => |q| {
                s.touchSearchActivity();
                s.wakeIfStandby();
                s.catchUpUsnIfNeeded();
                const started = Io.Timestamp.now(s.io, .awake);
                const parsed = try search.parseQuery(arena, q.query, q.scope);
                s.lock.lockSharedUncancelable(s.io);
                defer s.lock.unlockShared(s.io);
                var total: u32 = 0;
                for (s.volumes.items) |v| total +|= v.live_count;
                const limit: usize = std.math.clamp(q.limit, 1, 200);
                const items = try search.rank.searchVolumes(s.gpa, s.io, arena, s.volumes.items, null, &parsed, q.current_dir, limit);
                const ns = started.untilNow(s.io, .awake).toNanoseconds();
                return .{ .search = .{
                    .items = items,
                    .elapsed_ms = types.roundMs(@as(f64, @floatFromInt(ns)) / 1e6, 100),
                    .total_indexed = total,
                } };
            },
        }
    }

    /// One request line in, one response line (with "\n") out, in `arena`.
    pub fn handleLine(s: *Server, arena: Allocator, line: []const u8) Allocator.Error![]u8 {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        const resp: protocol.Response = if (protocol.decodeRequest(arena, trimmed)) |req|
            try s.handleRequest(arena, req)
        else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => .{ .err = "Malformed IPC request: expected a JSON object with a known \"cmd\"" },
        };
        return protocol.encodeResponse(arena, resp);
    }
};

fn dupeAll(gpa: Allocator, items: []const []const u8) Allocator.Error![][]u8 {
    const out = try gpa.alloc([]u8, items.len);
    var made: usize = 0;
    errdefer {
        for (out[0..made]) |d| gpa.free(d);
        gpa.free(out);
    }
    for (items, out) |src, *d| {
        d.* = try gpa.dupe(u8, src);
        made += 1;
    }
    return out;
}

fn freeAll(gpa: Allocator, items: [][]u8) void {
    for (items) |d| gpa.free(d);
    gpa.free(items);
}

fn scanTask(s: *Server, my_epoch: u64, drives: [][]u8) void {
    defer freeAll(s.gpa, drives);
    const started = Io.Timestamp.now(s.io, .awake);
    var result = Scan.run(s.gpa, s.io, s.config.roots, drives, &s.stop) catch return;
    defer result.deinit(s.gpa);
    if (s.epoch.load(.acquire) != my_epoch or s.stop.load(.acquire)) return;
    const ns = started.untilNow(s.io, .awake).toNanoseconds();
    var has_usn = false;
    for (result.volumes.items) |v| has_usn = has_usn or v.journal_id != 0;
    {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        s.clearVolumes();
        s.volumes.deinit(s.gpa);
        s.volumes = result.volumes;
        result.volumes = .empty;
        s.state = .ready;
        s.scan_ms = types.roundMs(@as(f64, @floatFromInt(ns)) / 1e6, 10);
        s.usn_watching = has_usn or result.non_ntfs_len > 0;
        s.setError(result.errText());
    }
    s.last_activity_ms.store(s.nowMs(), .release);
    // Drop the scan's temporary buffers right away.
    s.trim();
    s.trimmed_since_activity.store(true, .release);
    for (result.non_ntfs[0..result.non_ntfs_len]) |root| s.spawn(watchTask, .{ s, my_epoch, root }, false);
    if (has_usn) usnLoop(s, my_epoch);
}

fn current(s: *Server, my_epoch: u64) bool {
    return !s.stop.load(.acquire) and s.epoch.load(.acquire) == my_epoch;
}

fn usnLoop(s: *Server, my_epoch: u64) void {
    while (current(s, my_epoch)) {
        if (s.quietAt(s.nowMs())) {
            // Light sleep: leave the index pages alone; catch up on demand.
            s.usn_needs_catchup.store(true, .release);
            s.io.sleep(.fromMilliseconds(usn_sleep_ms), .awake) catch return;
            continue;
        }
        s.io.sleep(.fromMilliseconds(usn_poll_ms), .awake) catch return;
        if (!current(s, my_epoch)) return;
        if (s.ui_idle.load(.acquire)) {
            s.usn_needs_catchup.store(true, .release);
            continue;
        }
        s.usn_needs_catchup.store(false, .release);
        s.pollAllUsn();
    }
}

const WatchCtx = struct { s: *Server, epoch: u64, root: []const u8 };

fn watchStop(ctx: *anyopaque) bool {
    const c: *WatchCtx = @ptrCast(@alignCast(ctx));
    return !current(c.s, c.epoch);
}

fn watchChange(ctx: *anyopaque, ch: search.watch.Change) void {
    const c: *WatchCtx = @ptrCast(@alignCast(ctx));
    c.s.lock.lockUncancelable(c.s.io);
    defer c.s.lock.unlock(c.s.io);
    if (!current(c.s, c.epoch)) return;
    for (c.s.volumes.items) |*v| {
        if (!std.ascii.eqlIgnoreCase(v.root, c.root)) continue;
        if (ch.deleted) search.volume_paths.removeRelative(v, ch.rel) else search.volume_paths.upsertRelative(v, ch.rel, ch.is_dir) catch {};
        return;
    }
}

fn watchTask(s: *Server, my_epoch: u64, root: [3]u8) void {
    var ctx: WatchCtx = .{ .s = s, .epoch = my_epoch, .root = &root };
    search.watch.watchDrive(&root, watchStop, &ctx, watchChange);
}

test {
    _ = @import("server_test.zig");
}
