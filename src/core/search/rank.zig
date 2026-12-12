//! Ranked search over the index (Rust `index.rs::search_volumes_raw`,
//! `scan_volume_slice`, `search_apps`). Volumes are cut into 131,072-entry
//! chunks shared by the CPU's workers; each chunk keeps a bounded top-K of
//! name scores (no allocation), then builds paths only for those, applies
//! the folder filter, path mode, path ranking and MRU boost.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const query = @import("query.zig");
const matcher = @import("matcher.zig");
const volume = @import("volume.zig");
const vpaths = @import("volume_paths.zig");
const lower = @import("lower.zig");
const walk = @import("walk.zig");
const Mru = @import("mru.zig").Mru;
const AppRecord = @import("apps.zig").AppRecord;
const VolumeIndex = volume.VolumeIndex;
const SearchHit = types.SearchHit;

pub const chunk_size = 131_072;

/// Lowercase with `/` as `\`, so Windows and POSIX paths compare alike.
fn canonical(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    const out = try lower.lowerAlloc(a, s);
    for (out) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    return out;
}

/// The folder filter of scope `folder` (Rust `normalize_dir_prefix`): null
/// for "" and `home://`; else canonical with a trailing separator.
pub fn dirPrefix(a: Allocator, dir: []const u8) Allocator.Error!?[]u8 {
    const t = std.mem.trim(u8, dir, &std.ascii.whitespace);
    if (t.len == 0 or std.mem.startsWith(u8, t, "home://")) return null;
    var c = try canonical(a, t);
    if (c[c.len - 1] != '\\') {
        c = try a.realloc(c, c.len + 1);
        c[c.len - 1] = '\\';
    }
    return c;
}

const Task = struct { vol: *const VolumeIndex, start: usize, end: usize };

const Shared = struct {
    io: Io,
    gpa: Allocator,
    mru: ?*const Mru,
    q: *const query.Parsed,
    dir: ?[]const u8,
    cap: usize,
    tasks: []const Task,
    next_task: std.atomic.Value(usize) = .init(0),
    next_out: std.atomic.Value(usize) = .init(0),
    outs: []Out,

    const Out = struct { arena: std.heap.ArenaAllocator, hits: std.ArrayList(SearchHit) = .empty, failed: bool = false };

    fn work(s: *Shared) void {
        const out = &s.outs[s.next_out.fetchAdd(1, .monotonic)];
        while (true) {
            const i = s.next_task.fetchAdd(1, .monotonic);
            if (i >= s.tasks.len) return;
            scanSlice(s, s.tasks[i], out) catch {
                out.failed = true;
                return;
            };
        }
    }
};

const Cand = struct { score: i32, idx: usize };

/// Rust `BinaryHeap<Reverse<(score, idx)>>`: the root is the smallest pair.
fn candLess(a: Cand, b: Cand) bool {
    return if (a.score != b.score) a.score < b.score else a.idx < b.idx;
}

fn siftDown(h: []Cand, start: usize) void {
    var i = start;
    while (true) {
        const l = 2 * i + 1;
        if (l >= h.len) return;
        var m = l;
        if (l + 1 < h.len and candLess(h[l + 1], h[l])) m = l + 1;
        if (!candLess(h[m], h[i])) return;
        std.mem.swap(Cand, &h[m], &h[i]);
        i = m;
    }
}

fn siftUp(h: []Cand, start: usize) void {
    var i = start;
    while (i > 0) {
        const p = (i - 1) / 2;
        if (!candLess(h[i], h[p])) return;
        std.mem.swap(Cand, &h[i], &h[p]);
        i = p;
    }
}

fn scoreDesc(_: void, a: Cand, b: Cand) bool {
    return a.score > b.score;
}

fn scanSlice(s: *Shared, t: Task, out: *Shared.Out) Allocator.Error!void {
    const vol = t.vol;
    const q = s.q;
    const a = out.arena.allocator();
    const cand_cap = s.cap * 3;
    var heap = try a.alloc(Cand, cand_cap);
    var len: usize = 0;
    var min_score: i32 = std.math.minInt(i32);
    const last_seg: []const u8 = if (q.path_mode and q.tokens.len > 0) blk: {
        const last = q.tokens[q.tokens.len - 1];
        const cut = std.mem.lastIndexOfAny(u8, last, "\\/");
        break :blk if (cut) |c| last[c + 1 ..] else last;
    } else "";

    for (vol.entries.items[t.start..t.end], t.start..) |rec, idx| {
        if (rec.isDeleted()) continue;
        const is_dir = rec.isDir();
        if (q.scope == .files and is_dir) continue;
        if (q.scope == .folders and !is_dir) continue;
        const name = vol.recordName(rec);
        if (!query.matchesExtFilter(query.extFromName(name, is_dir), q.ext_filters)) continue;
        const score: i32 = if (q.path_mode) blk: {
            if (last_seg.len > 0 and query.findCi(name, last_seg) == null) continue;
            break :blk 500;
        } else blk: {
            const s0 = matcher.scoreCandidate(name, "", vol.recordPinyin(idx, rec), null, q.tokens) orelse continue;
            break :blk s0 + @as(i32, if (is_dir) 25 else 0);
        };
        const c: Cand = .{ .score = score, .idx = idx };
        if (len < cand_cap) {
            heap[len] = c;
            len += 1;
            siftUp(heap[0..len], len - 1);
            if (len == cand_cap) min_score = heap[0].score;
        } else if (score > min_score) {
            heap[0] = c;
            siftDown(heap[0..len], 0);
            min_score = heap[0].score;
        }
    }
    const top = heap[0..len];
    std.mem.sort(Cand, top, {}, scoreDesc);

    var added: usize = 0;
    for (top) |c| {
        const rec = vol.entries.items[c.idx];
        const p = (try vpaths.resolve(vol, a, rec)) orelse continue;
        const full_canon = try canonical(a, p.full);
        if (s.dir) |d| if (!std.mem.startsWith(u8, full_canon, d)) continue;
        if (q.path_mode) {
            const all = for (q.tokens) |tok| {
                const tc = try canonical(a, tok);
                if (std.mem.indexOf(u8, full_canon, tc) == null) break false;
            } else true;
            if (!all) continue;
        }
        const is_dir = rec.isDir();
        const name = vol.recordName(rec);
        const usage: i32 = if (s.mru) |m| m.boost(p.full) else 0;
        try out.hits.append(a, .{
            .id = p.full,
            .kind = if (is_dir) .folder else .file,
            .name = name,
            .path = p.full,
            .parent_dir = p.parent(),
            .extension = try lower.lowerAlloc(a, query.extFromName(name, is_dir)),
            .score = c.score + vpaths.rankAdjustment(p.full) + usage,
        });
        added += 1;
        if (added >= s.cap) break;
    }
}

/// File and folder hits of `q` over `volumes`, best first, at most `limit`;
/// strings in `out_arena` (Rust `search_volumes_raw`). The caller holds the
/// volumes' read lock.
pub fn searchVolumes(gpa: Allocator, io: Io, out_arena: Allocator, volumes: []const VolumeIndex, mru: ?*const Mru, q: *const query.Parsed, current_dir: []const u8, limit: usize) Allocator.Error![]SearchHit {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const dir = if (q.scope == .folder) try dirPrefix(sa, current_dir) else null;
    var tasks: std.ArrayList(Task) = .empty;
    for (volumes) |*vol| {
        if (dir) |d| {
            const rp = try canonical(sa, vol.root_lower_prefix);
            if (!std.mem.startsWith(u8, d, rp) and !std.mem.startsWith(u8, rp, d)) continue;
        }
        var start: usize = 0;
        while (start < vol.entries.items.len) : (start += chunk_size) {
            try tasks.append(sa, .{ .vol = vol, .start = start, .end = @min(start + chunk_size, vol.entries.items.len) });
        }
    }
    if (tasks.items.len == 0) return &.{};
    // Rust walks its task queue from the back.
    std.mem.reverse(Task, tasks.items);
    const workers = @min(std.math.clamp(walk.cpuCount(), 2, 16), tasks.items.len);
    const outs = try sa.alloc(Shared.Out, workers);
    for (outs) |*o| o.* = .{ .arena = .init(gpa) };
    defer for (outs) |*o| o.arena.deinit();
    var shared: Shared = .{ .io = io, .gpa = gpa, .mru = mru, .q = q, .dir = dir, .cap = @max(limit * 2, 48), .tasks = tasks.items, .outs = outs };
    walk.runWorkers(io, workers, Shared.work, &shared);

    var all: std.ArrayList(SearchHit) = .empty;
    for (outs) |o| {
        if (o.failed) return error.OutOfMemory;
        try all.appendSlice(sa, o.hits.items);
    }
    std.mem.sort(SearchHit, all.items, {}, SearchHit.better);
    const n = @min(all.items.len, limit);
    const result = try out_arena.alloc(SearchHit, n);
    for (all.items[0..n], result) |h, *r| r.* = try h.dupe(out_arena);
    return result;
}

fn appLess(_: void, a: SearchHit, b: SearchHit) bool {
    if (a.score != b.score) return a.score > b.score;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// App hits of `q`, best first, at most `limit` (Rust `search_apps`).
pub fn searchApps(a: Allocator, apps: []const AppRecord, mru: ?*const Mru, q: *const query.Parsed, limit: usize) Allocator.Error![]SearchHit {
    var matched: std.ArrayList(SearchHit) = .empty;
    for (apps) |app| {
        const base: i32 = if (q.tokens.len == 0) 200 + app.priority else blk: {
            const s = matcher.scoreCandidate(app.name, app.keywords_lower, app.pinyin_init, app.pinyin_all, q.tokens) orelse continue;
            const tier: i32 = if (app.priority >= 30) 650 else if (app.priority > 0) 420 else 40;
            break :blk s + app.priority + tier;
        };
        try matched.append(a, .{
            .id = try std.mem.concat(a, u8, &.{ "app:", app.path }),
            .kind = .app,
            .name = app.name,
            .path = app.path,
            .parent_dir = app.subtitle,
            .extension = app.extension,
            .score = base + if (mru) |m| m.boost(app.path) else 0,
        });
    }
    std.mem.sort(SearchHit, matched.items, {}, appLess);
    return matched.items[0..@min(matched.items.len, limit)];
}
