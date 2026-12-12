//! Cached recursive folder sizes (VeloFiles `folderSizes.ts`): an LRU of 2000
//! results keyed by lowercase path, and folder-size jobs on named channels
//! (one per pane, "manual", ...). Call `poll` every ~50 ms while `busy()`.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const Backend = @import("backend.zig").Backend;
const JobId = @import("backend.zig").JobId;
const Allocator = std.mem.Allocator;

pub const max_cache_entries = 2000;
pub const poll_interval_ms = 50;

pub const Cached = struct { bytes: u64, file_count: u64, modified_ms: i64 };

const Channel = struct {
    name: []const u8,
    job: JobId,
    /// Keys not finished yet, with the folder's modified time when queued.
    pending: std.StringArrayHashMapUnmanaged(i64),
};

/// Lowercase, trailing separators dropped. Caller frees.
pub fn normalizeKey(gpa: Allocator, path: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, path, "\\/");
    return std.ascii.allocLowerString(gpa, trimmed);
}

pub const FolderSizes = struct {
    gpa: Allocator,
    cache: std.StringArrayHashMapUnmanaged(Cached) = .empty,
    calculating: std.StringHashMapUnmanaged(u32) = .empty,
    channels: std.ArrayList(Channel) = .empty,
    version: u32 = 0,

    pub fn init(gpa: Allocator) FolderSizes {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *FolderSizes, backend: ?Backend) void {
        while (f.channels.items.len > 0) f.stopAt(backend, 0);
        f.channels.deinit(f.gpa);
        for (f.cache.keys()) |k| f.gpa.free(k);
        f.cache.deinit(f.gpa);
        var it = f.calculating.keyIterator();
        while (it.next()) |k| f.gpa.free(k.*);
        f.calculating.deinit(f.gpa);
    }

    /// Cached size of `path`; null when uncached or `modified_ms` differs.
    pub fn sizeFor(f: *const FolderSizes, path: []const u8, modified_ms: ?i64) ?Cached {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = normalizeKey(fba.allocator(), path) catch return null;
        const c = f.cache.get(key) orelse return null;
        if (modified_ms) |m| if (m != c.modified_ms) return null;
        return c;
    }

    pub fn isCalculating(f: *const FolderSizes, path: []const u8) bool {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = normalizeKey(fba.allocator(), path) catch return false;
        return f.calculating.contains(key);
    }

    pub fn busy(f: *const FolderSizes) bool {
        return f.channels.items.len > 0;
    }

    fn put(f: *FolderSizes, key: []const u8, c: Cached) !void {
        if (f.cache.fetchOrderedRemove(key)) |kv| f.gpa.free(kv.key);
        const owned = try f.gpa.dupe(u8, key);
        errdefer f.gpa.free(owned);
        try f.cache.put(f.gpa, owned, c);
        while (f.cache.count() > max_cache_entries) {
            f.gpa.free(f.cache.keys()[0]);
            f.cache.orderedRemoveAt(0);
        }
    }

    fn mark(f: *FolderSizes, key: []const u8, active: bool) !void {
        if (active) {
            const gop = try f.calculating.getOrPut(f.gpa, key);
            if (gop.found_existing) {
                gop.value_ptr.* += 1;
            } else {
                gop.key_ptr.* = f.gpa.dupe(u8, key) catch |e| {
                    f.calculating.removeByPtr(gop.key_ptr);
                    return e;
                };
                gop.value_ptr.* = 1;
            }
            return;
        }
        const e = f.calculating.getEntry(key) orelse return;
        if (e.value_ptr.* > 1) {
            e.value_ptr.* -= 1;
            return;
        }
        const owned = e.key_ptr.*;
        f.calculating.removeByPtr(e.key_ptr);
        f.gpa.free(owned);
    }

    fn channelIndex(f: *const FolderSizes, name: []const u8) ?usize {
        for (f.channels.items, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
        return null;
    }

    fn stopAt(f: *FolderSizes, backend: ?Backend, i: usize) void {
        var c = f.channels.orderedRemove(i);
        if (backend) |b| {
            b.cancelFolderSize(c.job);
            b.releaseFolderSize(c.job);
        }
        for (c.pending.keys()) |k| {
            f.mark(k, false) catch {};
            f.gpa.free(k);
        }
        c.pending.deinit(f.gpa);
        f.gpa.free(c.name);
        f.version +%= 1;
    }

    pub fn cancelChannel(f: *FolderSizes, backend: Backend, name: []const u8) void {
        if (f.channelIndex(name)) |i| f.stopAt(backend, i);
    }

    pub fn cancelAll(f: *FolderSizes, backend: Backend) void {
        while (f.channels.items.len > 0) f.stopAt(backend, 0);
    }

    /// Drops cached sizes of `dir` and every folder below it.
    pub fn invalidateDir(f: *FolderSizes, dir: []const u8) void {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = normalizeKey(fba.allocator(), dir) catch return;
        if (key.len == 0) return;
        var removed = false;
        var i: usize = 0;
        while (i < f.cache.count()) {
            const k = f.cache.keys()[i];
            const below = k.len > key.len and std.mem.startsWith(u8, k, key) and (k[key.len] == '\\' or k[key.len] == '/');
            if (std.mem.eql(u8, k, key) or below) {
                f.gpa.free(k);
                f.cache.orderedRemoveAt(i);
                removed = true;
            } else i += 1;
        }
        if (removed) f.version +%= 1;
    }

    pub fn clearCache(f: *FolderSizes) void {
        if (f.cache.count() == 0) return;
        for (f.cache.keys()) |k| f.gpa.free(k);
        f.cache.clearRetainingCapacity();
        f.version +%= 1;
    }

    pub const Options = struct { force: bool = false, channel: []const u8 = "manual" };

    /// Starts (or restarts) sizing the folders among `entries` on a channel;
    /// folders cached with the same modified time, or already being sized
    /// elsewhere, are skipped unless `force`.
    pub fn calculate(f: *FolderSizes, backend: Backend, entries: []const types.FileEntry, o: Options) !void {
        const gpa = f.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var wanted: std.ArrayList(types.FileEntry) = .empty;
        var unscheduled = false;
        var any_dir = false;
        for (entries) |e| {
            if (!e.is_dir) continue;
            any_dir = true;
            const key = try normalizeKey(a, e.path);
            if (key.len == 0 or (try seen.getOrPut(a, key)).found_existing) continue;
            if (!o.force) {
                if (f.cache.get(key)) |c| if (c.modified_ms == e.modified_ms) continue;
                if (!f.calculating.contains(key)) unscheduled = true;
            } else unscheduled = true;
            try wanted.append(a, e);
        }
        if (!any_dir and o.force) return f.cancelChannel(backend, o.channel);
        if (!unscheduled or wanted.items.len == 0) return;

        f.cancelChannel(backend, o.channel);
        var pending: std.StringArrayHashMapUnmanaged(i64) = .empty;
        var job_paths: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (pending.keys()) |k| gpa.free(k);
            pending.deinit(gpa);
        }
        for (wanted.items) |e| {
            const key = try normalizeKey(a, e.path);
            if (!o.force and f.calculating.contains(key)) continue;
            if (pending.contains(key)) continue;
            const owned = try gpa.dupe(u8, key);
            pending.put(gpa, owned, e.modified_ms) catch |err| {
                gpa.free(owned);
                return err;
            };
            try job_paths.append(a, e.path);
        }
        if (pending.count() == 0) return;
        const job = try backend.startFolderSize(job_paths.items);
        errdefer backend.releaseFolderSize(job);
        const name = try gpa.dupe(u8, o.channel);
        errdefer gpa.free(name);
        try f.channels.append(gpa, .{ .name = name, .job = job, .pending = pending });
        for (pending.keys()) |k| f.mark(k, true) catch {};
        f.version +%= 1;
    }

    /// Collects finished sizes from every channel. True when anything changed.
    pub fn poll(f: *FolderSizes, backend: Backend) !bool {
        var changed = false;
        var i: usize = 0;
        while (i < f.channels.items.len) {
            const c = &f.channels.items[i];
            var arena: std.heap.ArenaAllocator = .init(f.gpa);
            defer arena.deinit();
            const snap = (try backend.pollFolderSize(arena.allocator(), c.job)) orelse {
                f.stopAt(backend, i);
                changed = true;
                continue;
            };
            for (snap.newly_completed) |s| {
                const key = try normalizeKey(f.gpa, s.path);
                defer f.gpa.free(key);
                const modified = c.pending.get(key) orelse 0;
                try f.put(key, .{ .bytes = s.bytes, .file_count = s.file_count, .modified_ms = modified });
                if (c.pending.fetchOrderedRemove(key)) |kv| {
                    f.mark(kv.key, false) catch {};
                    f.gpa.free(kv.key);
                }
                changed = true;
            }
            if (snap.newly_completed.len > 0) f.version +%= 1;
            if (snap.done) {
                f.stopAt(backend, i);
                changed = true;
                continue;
            }
            i += 1;
        }
        return changed;
    }
};

test {
    _ = @import("folder_sizes_test.zig");
}
