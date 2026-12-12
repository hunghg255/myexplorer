//! core/disktree: the disk space analyzer (VeloFiles' disk-tree). A scan
//! is a job with an id: `startScan` returns at once, `pollStatus` reports
//! progress, and once it is done `inspectNode`, `searchFiles` and
//! `removePath` query or edit the in-memory tree. Others import only this
//! file.
//!
//! Strings in results are allocated in the caller's `arena`.
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("../jobs.zig");
const registry = @import("../fs/registry.zig");
const scanner = @import("scanner.zig");
const inspect = @import("inspect.zig");
const remove = @import("remove.zig");

pub const types = @import("types.zig");
pub const Category = types.Category;
pub const Metric = types.Metric;
pub const Sort = types.Sort;
pub const ScanState = types.ScanState;
pub const ScanProgress = types.ScanProgress;
pub const ScanOptions = types.ScanOptions;
pub const NodeView = types.NodeView;
pub const ChildItem = types.ChildItem;
pub const Breadcrumb = types.Breadcrumb;
pub const TreemapItem = types.TreemapItem;
pub const CategoryBreakdown = types.CategoryBreakdown;
pub const LargestFile = types.LargestFile;
pub const CrowdedFolder = types.CrowdedFolder;
pub const SearchResult = types.SearchResult;
pub const Error = types.Error;
pub const message = types.message;
pub const InspectParams = inspect.Params;
pub const JobId = registry.JobId;
pub const cpuCount = scanner.cpuCount;
pub const classifyCategory = Category.ofName;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Scan = scanner.Scan;

pub const DiskTree = struct {
    gpa: Allocator,
    io: Io,
    reg: registry.Registry(Scan),
    /// Scans with workers still running (heap, so the struct may move).
    live: *std.atomic.Value(u32),
    /// Finished scans kept (older idle ones are evicted when one starts).
    max_retained: usize = 6,
    default_idle_ttl_ms: i64 = 30 * 60 * 1000,

    pub fn init(gpa: Allocator, io: Io) !DiskTree {
        const live = try gpa.create(std.atomic.Value(u32));
        live.* = .init(0);
        return .{ .gpa = gpa, .io = io, .reg = .init(gpa, io), .live = live };
    }

    /// Cancels every scan and waits for its workers.
    pub fn deinit(d: *DiskTree) void {
        d.cancelAll();
        while (d.live.load(.acquire) != 0) d.io.sleep(.fromMilliseconds(1), .awake) catch {};
        d.reg.deinit();
        d.gpa.destroy(d.live);
    }

    /// Starts scanning `root_path` on workers; returns the scan id. A root
    /// that cannot be read or is not a folder gives a scan that is already
    /// `failed` (see `pollStatus`).
    pub fn startScan(d: *DiskTree, root_path: []const u8, opts: ScanOptions) !JobId {
        const trimmed = std.mem.trim(u8, root_path, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyRoot;
        const gpa = d.gpa;
        const root = try @import("arena.zig").cleanRoot(gpa, trimmed);
        errdefer gpa.free(root);
        const s = try gpa.create(Scan);
        errdefer gpa.destroy(s);
        const now = Scan.nowMs(d.io);
        s.* = .{ .gpa = gpa, .io = d.io, .id = 0, .live = d.live, .root_path = root, .opts = opts, .started_ms = now, .last_access_ms = .init(now) };
        d.pruneFinished();
        const id = try d.reg.add(s);
        s.id = id;

        const st = Io.Dir.cwd().statFile(d.io, root, .{ .follow_symlinks = false }) catch |err| {
            var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
            s.failEarly(std.fmt.bufPrint(&buf, "Could not access \u{201c}{s}\u{201d}: {s}", .{ root, @errorName(err) }) catch "Could not access the folder.");
            return id;
        };
        if (st.kind != .directory) {
            var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
            s.failEarly(std.fmt.bufPrint(&buf, "\u{201c}{s}\u{201d} is not a directory.", .{root}) catch "Not a directory.");
            return id;
        }
        s.begin() catch {
            s.cancel();
            s.failEarly("Out of memory while starting the scan.");
        };
        return id;
    }

    pub fn cancelScan(d: *DiskTree, id: JobId) void {
        const s = d.reg.acquire(id) orelse return;
        defer s.unref();
        s.cancel();
    }

    /// Cancels and forgets scan `id`, freeing its tree.
    pub fn releaseScan(d: *DiskTree, id: JobId) void {
        const s = d.reg.remove(id) orelse return;
        s.cancel();
        s.unref();
        scanner.compactHeap();
    }

    pub fn cancelAll(d: *DiskTree) void {
        const all = d.reg.drain() catch return;
        defer d.gpa.free(all);
        for (all) |s| {
            s.cancel();
            s.unref();
        }
        scanner.compactHeap();
    }

    pub fn scanCount(d: *DiskTree) usize {
        return d.reg.count();
    }

    /// Evicts finished scans idle for at least `max_idle_secs`; returns how many.
    pub fn pruneIdleScans(d: *DiskTree, max_idle_secs: u64) u32 {
        const ttl: i64 = @intCast(@min(max_idle_secs, std.math.maxInt(i64) / 1000) * 1000);
        return d.evict(ttl, std.math.maxInt(usize));
    }

    fn pruneFinished(d: *DiskTree) void {
        _ = d.evict(d.default_idle_ttl_ms, d.max_retained);
    }

    /// Removes finished scans idle >= `ttl_ms`, then the least recently
    /// used finished ones until fewer than `keep` scans remain.
    fn evict(d: *DiskTree, ttl_ms: i64, keep: usize) u32 {
        const now = Scan.nowMs(d.io);
        var gone: std.ArrayList(*Scan) = .empty;
        defer gone.deinit(d.gpa);
        {
            d.reg.mutex.lockUncancelable(d.io);
            defer d.reg.mutex.unlock(d.io);
            var i: usize = 0;
            while (i < d.reg.map.count()) {
                const s = d.reg.map.values()[i];
                if (s.isFinished() and now - s.last_access_ms.load(.monotonic) >= ttl_ms) {
                    gone.append(d.gpa, s) catch break;
                    d.reg.map.swapRemoveAt(i);
                } else i += 1;
            }
            while (d.reg.map.count() >= keep and keep != std.math.maxInt(usize)) {
                var oldest: ?usize = null;
                var oldest_ms: i64 = std.math.maxInt(i64);
                for (d.reg.map.values(), 0..) |s, k| {
                    const t = s.last_access_ms.load(.monotonic);
                    if (s.isFinished() and t < oldest_ms) {
                        oldest = k;
                        oldest_ms = t;
                    }
                }
                const k = oldest orelse break;
                gone.append(d.gpa, d.reg.map.values()[k]) catch break;
                d.reg.map.swapRemoveAt(k);
            }
        }
        for (gone.items) |s| {
            s.cancel();
            s.unref();
        }
        if (gone.items.len > 0) scanner.compactHeap();
        return @intCast(gone.items.len);
    }

    /// Progress of scan `id`; an unknown id reports `failed` with a message.
    pub fn pollStatus(d: *DiskTree, arena: Allocator, id: JobId) !ScanProgress {
        const s = d.reg.acquire(id) orelse return .{
            .scan_id = id,
            .state = .failed,
            .error_message = "Scan session was not found.",
        };
        defer s.unref();
        s.touch();
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const elapsed: i64 = s.finished_ms orelse (Scan.nowMs(s.io) - s.started_ms);
        return .{
            .scan_id = s.id,
            .state = s.state,
            .root_path = try arena.dupe(u8, s.root_path),
            .scanned_files = s.files.load(.monotonic),
            .scanned_dirs = s.dirs.load(.monotonic),
            .scanned_bytes = s.bytes.load(.monotonic),
            .skipped_errors = s.skipped.load(.monotonic),
            .elapsed_ms = @intCast(@max(0, elapsed)),
            .error_message = if (s.error_message) |m| try arena.dupe(u8, m) else null,
        };
    }

    /// Runs `f` on the finished tree of scan `id` with the scan's lock held.
    fn Payload(comptime f: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload;
    }

    fn withTree(d: *DiskTree, id: JobId, ctx: anytype, comptime f: anytype) anyerror!Payload(f) {
        const s = d.reg.acquire(id) orelse return error.ScanNotFound;
        defer s.unref();
        s.touch();
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const tree = if (s.tree) |*t| t else return error.NotReady;
        return f(tree, ctx);
    }

    /// The view of folder `node_path` ("" = the root) of a finished scan.
    pub fn inspectNode(d: *DiskTree, arena: Allocator, id: JobId, node_path: []const u8, p: InspectParams) !NodeView {
        const Ctx = struct { arena: Allocator, id: JobId, path: []const u8, p: InspectParams };
        return d.withTree(id, Ctx{ .arena = arena, .id = id, .path = node_path, .p = p }, struct {
            fn f(t: *@import("arena.zig").Arena, c: Ctx) anyerror!NodeView {
                return inspect.inspectNode(t, c.arena, c.id, c.path, c.p);
            }
        }.f);
    }

    /// The largest files under `node_path` matching `query` / `category`.
    pub fn searchFiles(d: *DiskTree, arena: Allocator, id: JobId, node_path: []const u8, query: []const u8, category: []const u8, limit: u32) !SearchResult {
        const Ctx = struct { arena: Allocator, path: []const u8, query: []const u8, category: []const u8, limit: u32 };
        return d.withTree(id, Ctx{ .arena = arena, .path = node_path, .query = query, .category = category, .limit = limit }, struct {
            fn f(t: *@import("arena.zig").Arena, c: Ctx) anyerror!SearchResult {
                return inspect.searchFiles(t, c.arena, c.path, c.query, c.category, c.limit);
            }
        }.f);
    }

    /// Takes a deleted file or folder out of the tree; false for the root,
    /// an unknown path or scan, or a scan that is not ready.
    pub fn removePath(d: *DiskTree, id: JobId, target_path: []const u8) bool {
        return d.withTree(id, target_path, struct {
            fn f(t: *@import("arena.zig").Arena, p: []const u8) anyerror!bool {
                return remove.removePath(t, p);
            }
        }.f) catch false;
    }

    /// Heap bytes held by the tree of scan `id` (0 when none).
    pub fn memoryBytes(d: *DiskTree, id: JobId) usize {
        return d.withTree(id, {}, struct {
            fn f(t: *@import("arena.zig").Arena, _: void) anyerror!usize {
                return t.memoryBytes();
            }
        }.f) catch 0;
    }

    /// Test hook: pretends scan `id` was last used `age_ms` earlier.
    pub fn backdateForTest(d: *DiskTree, id: JobId, age_ms: i64) void {
        const s = d.reg.acquire(id) orelse return;
        defer s.unref();
        s.last_access_ms.store(s.last_access_ms.load(.monotonic) - age_ms, .monotonic);
    }
};

test {
    _ = types;
    _ = @import("tests.zig");
}
