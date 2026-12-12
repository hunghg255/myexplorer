//! Read-only queries on a finished `Arena`: node views (breadcrumbs,
//! ranked children, categories, largest files, crowded folders) and the
//! subtree file search. Results are allocated in the caller's arena.
const std = @import("std");
const arena_mod = @import("arena.zig");
const types = @import("types.zig");
const treemap = @import("treemap.zig");

const Arena = arena_mod.Arena;
const Allocator = std.mem.Allocator;
const none = arena_mod.none;

fn share(part: u64, whole: u64) f64 {
    return if (whole > 0) @as(f64, @floatFromInt(part)) / @as(f64, @floatFromInt(whole)) else 0;
}

fn nameLess(a: *const Arena, x: u32, y: u32) bool {
    return std.mem.order(u8, a.nodeName(x), a.nodeName(y)) == .lt;
}

fn byFiles(a: *const Arena, x: u32, y: u32) bool {
    const fx = a.fileCount(x);
    const fy = a.fileCount(y);
    if (fx != fy) return fx > fy;
    const sx = a.nodes.items[x].size;
    const sy = a.nodes.items[y].size;
    if (sx != sy) return sx > sy;
    return nameLess(a, x, y);
}

/// Oldest first; unknown (0) times last.
fn byOldest(a: *const Arena, x: u32, y: u32) bool {
    const nx = a.nodes.items[x];
    const ny = a.nodes.items[y];
    if ((nx.modified_secs == 0) != (ny.modified_secs == 0)) return ny.modified_secs == 0;
    if (nx.modified_secs != ny.modified_secs) return nx.modified_secs < ny.modified_secs;
    if (nx.size != ny.size) return nx.size > ny.size;
    return nameLess(a, x, y);
}

fn byNewest(a: *const Arena, x: u32, y: u32) bool {
    const nx = a.nodes.items[x];
    const ny = a.nodes.items[y];
    if (nx.modified_secs != ny.modified_secs) return nx.modified_secs > ny.modified_secs;
    if (nx.size != ny.size) return nx.size > ny.size;
    return nameLess(a, x, y);
}

fn bySizeThenName(a: *const Arena, x: u32, y: u32) bool {
    const sx = a.nodes.items[x].size;
    const sy = a.nodes.items[y].size;
    if (sx != sy) return sx > sy;
    return nameLess(a, x, y);
}

fn largestFile(a: *const Arena, out: Allocator, id: usize) !types.LargestFile {
    const n = a.nodes.items[id];
    return .{
        .path = try a.nodePath(out, id),
        .name = try out.dupe(u8, a.nodeName(id)),
        .parent_path = if (n.parent != none) try a.nodePath(out, n.parent) else "",
        .size = n.size,
        .category = a.category(id),
        .modified_secs = n.modified_secs,
    };
}

pub const Params = struct {
    max_children: u32 = 100,
    treemap_depth: u32 = 2,
    treemap_limit: u32 = 100,
    metric: types.Metric = .size,
    sort: types.Sort = .metric,
};

/// The view of the directory at `node_path` ("" or a removed node = the root).
pub fn inspectNode(a: *const Arena, out: Allocator, scan_id: u32, node_path: []const u8, p: Params) !types.NodeView {
    const node_id: usize = blk: {
        if (std.mem.trim(u8, node_path, " \t").len == 0) break :blk 0;
        const id = a.findNode(node_path) orelse return error.PathNotInScan;
        break :blk if (a.nodes.items[id].removed) 0 else id;
    };
    const node = a.nodes.items[node_id];
    const root_total = a.nodes.items[0].size;
    const root_weight = a.weight(0, p.metric);
    const node_weight = a.weight(node_id, p.metric);

    var chain: std.ArrayList(u32) = .empty;
    var cur: u32 = @intCast(node_id);
    while (cur != none) : (cur = a.nodes.items[cur].parent) try chain.append(out, cur);
    std.mem.reverse(u32, chain.items);
    const crumbs = try out.alloc(types.Breadcrumb, chain.items.len);
    for (chain.items, crumbs) |id, *c| c.* = .{
        .path = try a.nodePath(out, id),
        .name = try out.dupe(u8, a.nodeName(id)),
        .total_bytes = a.nodes.items[id].size,
    };

    const slice = a.childrenOf(node_id);
    const limit = @min(@as(usize, std.math.clamp(p.max_children, 1, 500)), slice.len);
    const top: []const u32 = blk: {
        if (p.sort == .metric and p.metric == .size) break :blk slice[0..limit];
        const copy = try out.dupe(u32, slice);
        switch (p.sort) {
            .metric => std.mem.sort(u32, copy, a, byFiles),
            .oldest => std.mem.sort(u32, copy, a, byOldest),
            .newest => std.mem.sort(u32, copy, a, byNewest),
        }
        break :blk copy[0..limit];
    };
    const kids = try out.alloc(types.ChildItem, top.len);
    for (top, kids) |cid, *k| {
        const w = a.weight(cid, p.metric);
        k.* = .{
            .path = try a.nodePath(out, cid),
            .name = try out.dupe(u8, a.nodeName(cid)),
            .is_dir = a.isDir(cid),
            .size = a.nodes.items[cid].size,
            .file_count = a.fileCount(cid),
            .dir_count = a.dirCount(cid),
            .share_of_parent = share(w, node_weight),
            .share_of_root = share(w, root_weight),
            .category = a.category(cid),
            .modified_secs = a.nodes.items[cid].modified_secs,
        };
    }

    return .{
        .scan_id = scan_id,
        .path = try a.nodePath(out, node_id),
        .name = try out.dupe(u8, a.nodeName(node_id)),
        .total_bytes = node.size,
        .file_count = a.fileCount(node_id),
        .dir_count = a.dirCount(node_id),
        .share_of_root = share(node.size, root_total),
        .breadcrumbs = crumbs,
        .children = kids,
        .total_children_count = @intCast(slice.len),
        .treemap_nodes = try treemap.build(a, out, node_id, std.math.clamp(p.treemap_depth, 1, 3), std.math.clamp(p.treemap_limit, 10, 300), p.metric),
        .categories = try categories(a, out, node_id),
        .largest_files = try largestFiles(a, out, node_id, 25),
        .crowded_folders = try crowdedFolders(a, out, node_id, 25),
    };
}

pub fn categories(a: *const Arena, out: Allocator, id: usize) ![]types.CategoryBreakdown {
    const n = a.nodes.items[id];
    if (n.dir_idx == none) return &.{};
    const m = a.dirs.items[n.dir_idx];
    var list: std.ArrayList(types.CategoryBreakdown) = .empty;
    for (0..types.category_count) |i| {
        if (m.cat_bytes[i] == 0) continue;
        const c: types.Category = @enumFromInt(i);
        try list.append(out, .{ .category = c, .label = c.label(), .bytes = m.cat_bytes[i], .file_count = m.cat_counts[i], .share = share(m.cat_bytes[i], n.size) });
    }
    std.mem.sort(types.CategoryBreakdown, list.items, {}, struct {
        fn lt(_: void, x: types.CategoryBreakdown, y: types.CategoryBreakdown) bool {
            if (x.bytes != y.bytes) return x.bytes > y.bytes;
            return std.mem.order(u8, x.category.key(), y.category.key()) == .lt;
        }
    }.lt);
    return list.items;
}

const HeapItem = struct {
    key: u64,
    is_file: bool,
    id: u32,
    fn lt(_: void, x: HeapItem, y: HeapItem) std.math.Order {
        // Max-heap on (key, is_file, id).
        if (x.key != y.key) return std.math.order(y.key, x.key);
        if (x.is_file != y.is_file) return if (x.is_file) .lt else .gt;
        return std.math.order(y.id, x.id);
    }
};

/// The `limit` largest files under `root_id` (best-first search over directory maxima).
pub fn largestFiles(a: *const Arena, out: Allocator, root_id: usize, limit: usize) ![]types.LargestFile {
    const root = a.nodes.items[root_id];
    if (root.removed or a.fileCount(root_id) == 0 or limit == 0) return &.{};
    var heap: std.PriorityQueue(HeapItem, void, HeapItem.lt) = .empty;
    defer heap.deinit(a.gpa);
    var top: std.ArrayList(u32) = .empty;
    defer top.deinit(a.gpa);
    try heap.push(a.gpa, .{ .key = a.maxFileSize(root_id), .is_file = !a.isDir(root_id), .id = @intCast(root_id) });
    while (top.items.len < limit) {
        const it = heap.pop() orelse break;
        if (it.is_file) {
            try top.append(a.gpa, it.id);
            continue;
        }
        const remaining = limit - top.items.len;
        var pushed: usize = 0;
        for (a.childrenOf(it.id)) |cid| {
            const c = a.nodes.items[cid];
            if (c.removed or a.fileCount(cid) == 0) continue;
            if (c.dir_idx != none) {
                const mx = a.maxFileSize(cid);
                if (mx > 0) try heap.push(a.gpa, .{ .key = mx, .is_file = false, .id = cid });
            } else {
                try heap.push(a.gpa, .{ .key = c.size, .is_file = true, .id = cid });
                pushed += 1;
                if (pushed >= remaining) break;
            }
        }
    }
    std.mem.sort(u32, top.items, a, bySizeThenName);
    const res = try out.alloc(types.LargestFile, top.items.len);
    for (top.items, res) |id, *r| r.* = try largestFile(a, out, id);
    return res;
}

/// Folders with the most direct files under `root_id`.
pub fn crowdedFolders(a: *const Arena, out: Allocator, root_id: usize, limit: usize) ![]types.CrowdedFolder {
    const root = a.nodes.items[root_id];
    if (root.removed or root.dir_idx == none or limit == 0) return &.{};
    if (a.dirs.items[root.dir_idx].max_direct_files == 0) return &.{};
    var heap: std.PriorityQueue(HeapItem, void, HeapItem.lt) = .empty;
    defer heap.deinit(a.gpa);
    var top: std.ArrayList(u32) = .empty;
    defer top.deinit(a.gpa);
    try pushDirs(a, &heap, root_id);
    while (top.items.len < limit) {
        const it = heap.pop() orelse break;
        if (it.is_file) { // an emit marker
            try top.append(a.gpa, it.id);
            continue;
        }
        const n = a.nodes.items[it.id];
        if (n.removed or n.dir_idx == none) continue;
        const direct = a.dirs.items[n.dir_idx].direct_files;
        if (direct > 0) try heap.push(a.gpa, .{ .key = direct, .is_file = true, .id = it.id });
        try pushDirs(a, &heap, it.id);
    }
    std.mem.sort(u32, top.items, a, struct {
        fn lt(ar: *const Arena, x: u32, y: u32) bool {
            const dx = ar.dirs.items[ar.nodes.items[x].dir_idx].direct_files;
            const dy = ar.dirs.items[ar.nodes.items[y].dir_idx].direct_files;
            if (dx != dy) return dx > dy;
            return bySizeThenName(ar, x, y);
        }
    }.lt);
    const res = try out.alloc(types.CrowdedFolder, top.items.len);
    for (top.items, res) |id, *r| {
        const n = a.nodes.items[id];
        const m = a.dirs.items[n.dir_idx];
        r.* = .{
            .path = try a.nodePath(out, id),
            .name = try out.dupe(u8, a.nodeName(id)),
            .parent_path = if (n.parent != none) try a.nodePath(out, n.parent) else "",
            .direct_files = m.direct_files,
            .total_files = m.file_count,
            .size = n.size,
            .modified_secs = n.modified_secs,
        };
    }
    return res;
}

fn pushDirs(a: *const Arena, heap: *std.PriorityQueue(HeapItem, void, HeapItem.lt), id: usize) !void {
    for (a.childrenOf(id)) |cid| {
        const c = a.nodes.items[cid];
        if (c.dir_idx == none or c.removed) continue;
        const mx = a.dirs.items[c.dir_idx].max_direct_files;
        if (mx > 0) try heap.push(a.gpa, .{ .key = mx, .is_file = false, .id = cid });
    }
}

fn containsCi(hay: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0) return true;
    if (hay.len < needle_lower.len) return false;
    var i: usize = 0;
    while (i + needle_lower.len <= hay.len) : (i += 1) {
        var ok = true;
        for (needle_lower, 0..) |nc, j| {
            if (std.ascii.toLower(hay[i + j]) != nc) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

const Win = struct {
    size: u64,
    id: u32,
    /// Min-heap on (size, then larger id first out).
    fn lt(_: void, x: Win, y: Win) std.math.Order {
        if (x.size != y.size) return std.math.order(x.size, y.size);
        return std.math.order(y.id, x.id);
    }
};

/// The `limit` (1..200) largest files under `node_path` whose name or an
/// ancestor folder's name contains `query` (case-insensitive, a leading `*`
/// ignored), optionally of one `category`.
pub fn searchFiles(a: *const Arena, out: Allocator, node_path: []const u8, query: []const u8, category: []const u8, limit: usize) !types.SearchResult {
    const root_id = a.findNode(node_path) orelse return error.PathNotInScan;
    if (a.nodes.items[root_id].removed) return error.PathNotInScan;
    var q = std.mem.trim(u8, query, " \t\r\n");
    q = std.mem.trim(u8, std.mem.trimStart(u8, q, "*"), " \t");
    const needle = try a.gpa.dupe(u8, q);
    defer a.gpa.free(needle);
    for (needle) |*c| c.* = std.ascii.toLower(c.*);
    const slot: ?usize = if (types.Category.parse(category)) |c| @intFromEnum(c) else null;
    const cap = std.math.clamp(limit, 1, 200);

    var total: u64 = 0;
    var total_bytes: u64 = 0;
    var heap: std.PriorityQueue(Win, void, Win.lt) = .empty;
    defer heap.deinit(a.gpa);
    const Frame = struct { id: u32, matched: bool };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(a.gpa);
    try stack.append(a.gpa, .{ .id = @intCast(root_id), .matched = false });
    while (stack.pop()) |f| {
        const n = a.nodes.items[f.id];
        if (n.removed) continue;
        if (n.dir_idx != none) {
            if (slot) |s| if (a.dirs.items[n.dir_idx].cat_counts[s] == 0) continue;
            const matched = f.matched or (needle.len > 0 and f.id != root_id and containsCi(a.nodeName(f.id), needle));
            for (a.dirChildren(n.dir_idx)) |cid| try stack.append(a.gpa, .{ .id = cid, .matched = matched });
            continue;
        }
        if (slot) |s| if (n.cat_idx != s) continue;
        if (needle.len > 0 and !f.matched and !containsCi(a.nodeName(f.id), needle)) continue;
        total +|= 1;
        total_bytes +|= n.size;
        if (heap.count() < cap) {
            try heap.push(a.gpa, .{ .size = n.size, .id = f.id });
        } else {
            const min = heap.peek().?;
            if (n.size > min.size or (n.size == min.size and f.id < min.id)) {
                _ = heap.pop();
                try heap.push(a.gpa, .{ .size = n.size, .id = f.id });
            }
        }
    }
    var winners: std.ArrayList(u32) = .empty;
    defer winners.deinit(a.gpa);
    while (heap.pop()) |w| try winners.append(a.gpa, w.id);
    std.mem.sort(u32, winners.items, a, bySizeThenName);
    const items = try out.alloc(types.LargestFile, winners.items.len);
    for (winners.items, items) |id, *r| r.* = try largestFile(a, out, id);
    return .{ .items = items, .total_matches = total, .total_bytes = total_bytes };
}
