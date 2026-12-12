//! Directory-walk indexers (std.Io, every OS): the non-elevated user-folder
//! fallback (Rust `fallback.rs`) and the parallel walk of non-NTFS fixed
//! drives such as ReFS Dev Drives or exFAT (Rust `ntfs.rs::scan_non_ntfs_volume`).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const volume = @import("volume.zig");
const vpaths = @import("volume_paths.zig");
const lower = @import("lower.zig");
const sys = @import("sys.zig");
const VolumeIndex = volume.VolumeIndex;

pub const fallback_max_entries = 45_000;
pub const fallback_max_depth = 8;
const tree_max_depth = 24;

/// Runs `func(ctx)` on up to `n` workers of `io` and waits for all.
pub fn runWorkers(io: Io, n: usize, comptime func: anytype, ctx: anytype) void {
    var group: Io.Group = .init;
    for (0..n) |_| group.concurrent(io, func, .{ctx}) catch func(ctx);
    group.await(io) catch {};
}

pub fn cpuCount() usize {
    return std.Thread.getCpuCount() catch 4;
}

fn skipFallback(name: []const u8) bool {
    for ([_][]const u8{ "node_modules", ".git", ".nsh", "target", "$Recycle.Bin", "System Volume Information" }) |s| {
        if (std.ascii.eqlIgnoreCase(name, s)) return true;
    }
    return false;
}

fn skipTree(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "$Recycle.Bin") or std.ascii.eqlIgnoreCase(name, "System Volume Information") or std.ascii.eqlIgnoreCase(name, ".git");
}

fn isDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .directory;
}

/// The fallback roots: the working folder, then the user's Desktop,
/// Documents, Downloads, Pictures, Music and Videos (existing, de-duplicated).
pub fn fallbackRoots(arena: Allocator, io: Io) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var candidates: std.ArrayList([]const u8) = .empty;
    if (std.process.currentPathAlloc(io, arena)) |cwd| try candidates.append(arena, cwd) else |_| {}
    if (sys.getEnv(arena, "USERPROFILE") orelse sys.getEnv(arena, "HOME")) |home| {
        for ([_][]const u8{ "Desktop", "Documents", "Downloads", "Pictures", "Music", "Videos" }) |sub| {
            try candidates.append(arena, try std.fs.path.join(arena, &.{ home, sub }));
        }
    }
    for (candidates.items) |p| {
        if (!isDir(io, p)) continue;
        const gop = try seen.getOrPut(arena, try lower.lowerAlloc(arena, p));
        if (!gop.found_existing) try out.append(arena, p);
    }
    return out.items;
}

/// One fallback root: depth <= 8, <= 45,000 entries, sequential FRNs from 6.
pub fn scanFallbackRoot(gpa: Allocator, io: Io, root: []const u8) Allocator.Error!VolumeIndex {
    var vol = try VolumeIndex.init(gpa, root);
    errdefer vol.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const Item = struct { path: []const u8, frn: u64, depth: u32 };
    var stack: std.ArrayList(Item) = .empty;
    try stack.append(a, .{ .path = root, .frn = volume.root_frn, .depth = 0 });
    var next_frn: u64 = volume.root_frn + 1;
    while (stack.pop()) |item| {
        if (item.depth > fallback_max_depth or vol.entries.items.len >= fallback_max_entries) continue;
        var dir = Io.Dir.cwd().openDir(io, item.path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (vol.entries.items.len >= fallback_max_entries) break;
            if (e.kind == .sym_link or e.name.len == 0) continue;
            const is_dir = e.kind == .directory;
            const frn = next_frn;
            next_frn += 1;
            try vol.pushBulk(frn, item.frn, e.name, is_dir);
            if (is_dir and item.depth < fallback_max_depth and !skipFallback(e.name)) {
                try stack.append(a, .{ .path = try std.fs.path.join(a, &.{ item.path, e.name }), .frn = frn, .depth = item.depth + 1 });
            }
        }
    }
    vol.finalizeScan();
    return vol;
}

const RootsJob = struct {
    gpa: Allocator,
    io: Io,
    roots: []const []const u8,
    results: []?VolumeIndex,
    next: std.atomic.Value(usize) = .init(0),

    fn work(j: *RootsJob) void {
        while (true) {
            const i = j.next.fetchAdd(1, .monotonic);
            if (i >= j.roots.len) return;
            j.results[i] = scanFallbackRoot(j.gpa, j.io, j.roots[i]) catch null;
        }
    }
};

/// Scans `roots` in parallel; empty roots are dropped. Caller owns the volumes.
pub fn scanUserFolders(gpa: Allocator, io: Io, roots: []const []const u8) Allocator.Error!std.ArrayList(VolumeIndex) {
    const results = try gpa.alloc(?VolumeIndex, roots.len);
    defer gpa.free(results);
    @memset(results, null);
    var job: RootsJob = .{ .gpa = gpa, .io = io, .roots = roots, .results = results };
    runWorkers(io, @min(roots.len, 8), RootsJob.work, &job);
    var out: std.ArrayList(VolumeIndex) = .empty;
    errdefer {
        for (out.items) |*v| v.deinit();
        out.deinit(gpa);
    }
    for (results, 0..) |*r, i| {
        var v = r.* orelse continue;
        r.* = null;
        if (v.entries.items.len == 0) {
            v.deinit();
            continue;
        }
        out.append(gpa, v) catch |e| {
            v.deinit();
            for (results[i + 1 ..]) |*rest| if (rest.*) |*x| x.deinit();
            return e;
        };
    }
    return out;
}

const Found = struct { frn: u64, parent: u64, name: []const u8, is_dir: bool };

const TreeJob = struct {
    io: Io,
    gpa: Allocator,
    lock: Io.Mutex = .init,
    seeds: std.ArrayList(Seed),
    batches: []Batch,
    next_batch: std.atomic.Value(usize) = .init(0),
    cancel: ?*const std.atomic.Value(bool),

    const Seed = struct { path: []const u8, frn: u64 };
    const Batch = struct { arena: std.heap.ArenaAllocator, items: std.ArrayList(Found) = .empty };

    fn pop(j: *TreeJob) ?Seed {
        j.lock.lockUncancelable(j.io);
        defer j.lock.unlock(j.io);
        return j.seeds.pop();
    }

    fn work(j: *TreeJob) void {
        const b = &j.batches[j.next_batch.fetchAdd(1, .monotonic)];
        while (j.pop()) |seed| walkSubtree(j, b, seed) catch return;
    }

    fn walkSubtree(j: *TreeJob, b: *Batch, seed: Seed) Allocator.Error!void {
        const a = b.arena.allocator();
        const Item = struct { path: []const u8, frn: u64, depth: u32 };
        var stack: std.ArrayList(Item) = .empty;
        defer stack.deinit(j.gpa);
        try stack.append(j.gpa, .{ .path = seed.path, .frn = seed.frn, .depth = 0 });
        while (stack.pop()) |item| {
            if (j.cancel) |c| if (c.load(.monotonic)) return;
            var dir = Io.Dir.cwd().openDir(j.io, item.path, .{ .iterate = true }) catch continue;
            defer dir.close(j.io);
            var it = dir.iterate();
            while (it.next(j.io) catch null) |e| {
                if (e.kind == .sym_link or e.name.len == 0 or skipTree(e.name)) continue;
                const is_dir = e.kind == .directory;
                const frn = vpaths.stableFrn(item.frn, e.name);
                try b.items.append(a, .{ .frn = frn, .parent = item.frn, .name = try a.dupe(u8, e.name), .is_dir = is_dir });
                if (is_dir and item.depth < tree_max_depth) {
                    try stack.append(j.gpa, .{ .path = try std.fs.path.join(a, &.{ item.path, e.name }), .frn = frn, .depth = item.depth + 1 });
                }
            }
        }
    }
};

/// A whole drive or tree with stable path FRNs (so watcher changes apply by
/// path). The first two levels seed a work queue shared by the workers.
pub fn scanTree(gpa: Allocator, io: Io, root: []const u8, cancel: ?*const std.atomic.Value(bool)) Allocator.Error!VolumeIndex {
    var vol = try VolumeIndex.init(gpa, root);
    errdefer vol.deinit();
    var seed_arena: std.heap.ArenaAllocator = .init(gpa);
    defer seed_arena.deinit();
    const sa = seed_arena.allocator();
    var seeds: std.ArrayList(TreeJob.Seed) = .empty;
    var top = Io.Dir.cwd().openDir(io, vol.root, .{ .iterate = true }) catch {
        vol.finalizeScan();
        return vol;
    };
    defer top.close(io);
    var it = top.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .sym_link or e.name.len == 0 or skipTree(e.name)) continue;
        const is_dir = e.kind == .directory;
        const frn = vpaths.stableFrn(volume.root_frn, e.name);
        try vol.pushBulk(frn, volume.root_frn, e.name, is_dir);
        if (!is_dir) continue;
        const sub_path = try std.fs.path.join(sa, &.{ vol.root, e.name });
        var sub = Io.Dir.cwd().openDir(io, sub_path, .{ .iterate = true }) catch continue;
        defer sub.close(io);
        var sit = sub.iterate();
        while (sit.next(io) catch null) |s| {
            if (s.kind == .sym_link or s.name.len == 0 or skipTree(s.name)) continue;
            const s_dir = s.kind == .directory;
            const sfrn = vpaths.stableFrn(frn, s.name);
            try vol.pushBulk(sfrn, frn, s.name, s_dir);
            if (s_dir) try seeds.append(sa, .{ .path = try std.fs.path.join(sa, &.{ sub_path, s.name }), .frn = sfrn });
        }
    }
    if (seeds.items.len > 0) {
        const workers = std.math.clamp(cpuCount(), 2, 8);
        const batches = try gpa.alloc(TreeJob.Batch, workers);
        defer gpa.free(batches);
        for (batches) |*b| b.* = .{ .arena = .init(gpa) };
        defer for (batches) |*b| b.arena.deinit();
        var job: TreeJob = .{ .io = io, .gpa = gpa, .seeds = seeds, .batches = batches, .cancel = cancel };
        runWorkers(io, workers, TreeJob.work, &job);
        var extra: usize = 0;
        for (batches) |b| extra += b.items.items.len;
        try vol.entries.ensureUnusedCapacity(gpa, extra);
        try vol.frn_sorted.ensureUnusedCapacity(gpa, extra);
        for (batches) |b| for (b.items.items) |f| try vol.pushBulk(f.frn, f.parent, f.name, f.is_dir);
    }
    vol.finalizeScan();
    return vol;
}
