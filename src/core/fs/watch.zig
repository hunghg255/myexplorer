//! Directory change watching (VeloFiles' watch.rs): `setWatchedDirs`
//! keeps one non-recursive watcher per folder; `takeDirChanges` drains the
//! keys (see `paths.normalizePathKey`) of folders that changed since the
//! last take. On Windows each watcher is a change notification waited on
//! by a core/jobs worker; elsewhere the set is kept but nothing reports
//! changes (as in VeloFiles).
const std = @import("std");
const builtin = @import("builtin");
const paths = @import("paths.zig");
const jobs = @import("../jobs.zig");
const w32 = @import("../../platform/win32/fs.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
/// WaitForMultipleObjects: the time ran out.
const wait_timeout: u32 = 0x102;

/// The dirty set, shared by the watcher and its workers (refcounted so a
/// worker that is still stopping never outlives it).
const Sink = struct {
    gpa: Allocator,
    io: Io,
    refs: std.atomic.Value(u32) = .init(1),
    mutex: Io.Mutex = .init,
    dirty: std.StringArrayHashMapUnmanaged(void) = .empty,
    seq: std.atomic.Value(u64) = .init(0),

    fn ref(s: *Sink) void {
        _ = s.refs.fetchAdd(1, .monotonic);
    }

    fn unref(s: *Sink) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        s.clear();
        s.dirty.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    fn mark(s: *Sink, key: []const u8) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        if (!s.dirty.contains(key)) {
            const owned = s.gpa.dupe(u8, key) catch return;
            s.dirty.put(s.gpa, owned, {}) catch {
                s.gpa.free(owned);
                return;
            };
        }
        _ = s.seq.fetchAdd(1, .release);
    }

    fn clear(s: *Sink) void {
        for (s.dirty.keys()) |k| s.gpa.free(k);
        s.dirty.clearRetainingCapacity();
    }
};

/// One watched folder. Owned by the map and (on Windows) by its worker.
const DirWatch = struct {
    gpa: Allocator,
    io: Io,
    job: jobs.Job = .{ .run = run, .done = done },
    refs: std.atomic.Value(u32) = .init(1),
    sink: *Sink,
    key: []u8,
    path: []u8,
    stop_flag: std.atomic.Value(bool) = .init(false),
    stop_event: ?w32.HANDLE = null,
    exited: Io.Event = .unset,

    fn unref(d: *DirWatch) void {
        if (d.refs.fetchSub(1, .acq_rel) != 1) return;
        if (is_windows) if (d.stop_event) |h| {
            _ = w32.CloseHandle(h);
        };
        d.sink.unref();
        d.gpa.free(d.key);
        d.gpa.free(d.path);
        d.gpa.destroy(d);
    }

    /// Asks the worker to stop; with `wait`, returns once its folder handle is closed.
    fn stop(d: *DirWatch, wait: bool) void {
        d.stop_flag.store(true, .release);
        if (is_windows) {
            if (d.stop_event) |h| _ = w32.SetEvent(h);
            if (wait and d.stop_event != null) d.exited.waitUncancelable(d.io);
        }
        d.unref();
    }

    fn run(j: *jobs.Job) void {
        const d: *DirWatch = @fieldParentPtr("job", j);
        defer d.exited.set(d.io);
        if (!is_windows) return;
        const wide = w32.widePath(d.gpa, d.path) catch return;
        defer d.gpa.free(wide);
        const filter = w32.FILE_NOTIFY_CHANGE_FILE_NAME | w32.FILE_NOTIFY_CHANGE_DIR_NAME |
            w32.FILE_NOTIFY_CHANGE_ATTRIBUTES | w32.FILE_NOTIFY_CHANGE_SIZE | w32.FILE_NOTIFY_CHANGE_LAST_WRITE;
        const raw = w32.FindFirstChangeNotificationW(wide, 0, filter);
        if (raw == w32.INVALID_HANDLE or raw == 0) return;
        const change: w32.HANDLE = @ptrFromInt(raw);
        defer _ = w32.FindCloseChangeNotification(change);
        // The stop event first, so a flood of changes never delays a stop.
        const handles = [_]w32.HANDLE{ d.stop_event.?, change };
        // Bounded waits: a watcher nobody stopped still quits once the
        // jobs shut down (`jobs.shouldStop`), so the app never hangs at exit.
        while (!d.stop_flag.load(.acquire) and !jobs.shouldStop(j)) {
            const r = w32.WaitForMultipleObjects(2, &handles, 0, jobs.poll_ms);
            if (r == wait_timeout) continue;
            if (r != 1 or d.stop_flag.load(.acquire)) break;
            d.sink.mark(d.key);
            if (w32.FindNextChangeNotification(change) == 0) break; // folder gone
        }
    }

    fn done(j: *jobs.Job) void {
        const d: *DirWatch = @fieldParentPtr("job", j);
        d.unref();
    }
};

pub const Watcher = struct {
    gpa: Allocator,
    io: Io,
    sink: *Sink,
    taken_seq: u64 = 0,
    /// Guards `watches`: deletes on workers call `unwatchUnder`.
    mutex: Io.Mutex = .init,
    /// Normalized key -> watch.
    watches: std.StringArrayHashMapUnmanaged(*DirWatch) = .empty,

    pub fn init(gpa: Allocator, io: Io) !Watcher {
        const sink = try gpa.create(Sink);
        sink.* = .{ .gpa = gpa, .io = io };
        return .{ .gpa = gpa, .io = io, .sink = sink };
    }

    pub fn deinit(w: *Watcher) void {
        w.stopAll();
        w.watches.deinit(w.gpa);
        w.sink.unref();
    }

    /// Watches exactly `dirs` (deduplicated by key): new folders start,
    /// folders no longer listed stop. Never waits for a stop.
    pub fn setWatchedDirs(w: *Watcher, dirs: []const []const u8) !void {
        var desired: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        defer {
            for (desired.keys()) |k| w.gpa.free(k);
            desired.deinit(w.gpa);
        }
        for (dirs) |p| {
            const key = try paths.normalizePathKey(w.gpa, p);
            if (key.len == 0 or desired.contains(key)) {
                w.gpa.free(key);
                continue;
            }
            try desired.put(w.gpa, key, p);
        }
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        var i: usize = 0;
        while (i < w.watches.count()) {
            const key = w.watches.keys()[i];
            if (desired.contains(key)) {
                i += 1;
                continue;
            }
            const d = w.watches.values()[i];
            w.watches.swapRemoveAt(i);
            d.stop(false);
        }
        for (desired.keys(), desired.values()) |key, raw| {
            if (w.watches.contains(key)) continue;
            if (is_windows and !paths.isDir(w.io, raw)) continue;
            const d = try w.start(key, raw);
            w.watches.put(w.gpa, d.key, d) catch |err| {
                d.stop(false);
                return err;
            };
        }
    }

    fn start(w: *Watcher, key: []const u8, raw: []const u8) !*DirWatch {
        const d = try w.gpa.create(DirWatch);
        errdefer w.gpa.destroy(d);
        const k = try w.gpa.dupe(u8, key);
        errdefer w.gpa.free(k);
        const p = try w.gpa.dupe(u8, raw);
        errdefer w.gpa.free(p);
        d.* = .{ .gpa = w.gpa, .io = w.io, .sink = w.sink, .key = k, .path = p };
        w.sink.ref();
        // Without workers the job would run inline and loop forever.
        if (is_windows and jobs.hasWorkers()) {
            d.stop_event = w32.CreateEventW(null, 1, 0, null);
            if (d.stop_event != null) {
                d.refs.store(2, .monotonic); // the worker's
                jobs.submit(&d.job);
            }
        }
        return d;
    }

    /// The keys of watched folders that changed since the last call, in `arena`.
    pub fn takeDirChanges(w: *Watcher, arena: Allocator) ![]const []const u8 {
        const seq = w.sink.seq.load(.acquire);
        if (seq == w.taken_seq) return &.{};
        w.taken_seq = seq;
        const s = w.sink;
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        const out = try arena.alloc([]const u8, s.dirty.count());
        for (s.dirty.keys(), out) |k, *o| o.* = try arena.dupe(u8, k);
        s.clear();
        return out;
    }

    /// Stops the watchers on `dir_paths` or under them, waiting until their
    /// folder handles are closed (before those folders are deleted).
    pub fn unwatchUnder(w: *Watcher, dir_paths: []const []const u8) void {
        if (dir_paths.len == 0) return;
        var stopping: std.ArrayList(*DirWatch) = .empty;
        defer stopping.deinit(w.gpa);
        w.mutex.lockUncancelable(w.io);
        for (dir_paths) |p| {
            const prefix = paths.normalizePathKey(w.gpa, p) catch continue;
            defer w.gpa.free(prefix);
            if (prefix.len == 0) continue;
            var i: usize = 0;
            while (i < w.watches.count()) {
                if (!paths.keyIsUnder(paths.native, w.watches.keys()[i], prefix)) {
                    i += 1;
                    continue;
                }
                const d = w.watches.values()[i];
                stopping.append(w.gpa, d) catch {
                    i += 1;
                    continue;
                };
                w.watches.swapRemoveAt(i);
            }
        }
        w.mutex.unlock(w.io);
        for (stopping.items) |d| d.stop(true);
    }

    /// Stops every watcher and forgets pending changes.
    pub fn stopAll(w: *Watcher) void {
        w.mutex.lockUncancelable(w.io);
        for (w.watches.values()) |d| d.stop(false);
        w.watches.clearRetainingCapacity();
        w.mutex.unlock(w.io);
        const s = w.sink;
        s.mutex.lockUncancelable(s.io);
        s.clear();
        s.mutex.unlock(s.io);
    }

    pub fn isWatching(w: *Watcher, key: []const u8) bool {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        return w.watches.contains(key);
    }

    pub fn watchedCount(w: *Watcher) usize {
        w.mutex.lockUncancelable(w.io);
        defer w.mutex.unlock(w.io);
        return w.watches.count();
    }

    /// Records a change of the folder `key` (the workers call this; tests too).
    pub fn markDirty(w: *Watcher, key: []const u8) void {
        w.sink.mark(key);
    }
};
