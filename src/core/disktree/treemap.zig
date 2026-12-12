//! Stratified treemap rows for the focused node (VeloFiles'
//! `build_treemap_nodes`): top-level tiles, optional groups with sub
//! tiles (depth 2 / 3) and synthetic "Other (N items)" remainders.
const std = @import("std");
const arena_mod = @import("arena.zig");
const types = @import("types.zig");

const Arena = arena_mod.Arena;
const Allocator = std.mem.Allocator;
const Item = types.TreemapItem;
const Metric = types.Metric;

const max_groups = 6;
const max_sub_groups = 3;

const Builder = struct {
    a: *const Arena,
    out: Allocator,
    metric: Metric,
    items: std.ArrayList(Item) = .empty,

    fn path(b: *Builder, id: usize) ![]const u8 {
        return b.a.nodePath(b.out, id);
    }

    /// Children with a non-zero weight, heaviest first.
    fn ordered(b: *Builder, id: usize) ![]const u32 {
        const ch = b.a.childrenOf(id);
        if (b.metric == .size) {
            var n: usize = 0;
            while (n < ch.len and b.a.nodes.items[ch[n]].size > 0) n += 1;
            return ch[0..n];
        }
        var list: std.ArrayList(u32) = .empty;
        for (ch) |c| if (!b.a.nodes.items[c].removed and b.a.fileCount(c) > 0) try list.append(b.out, c);
        std.mem.sort(u32, list.items, b.a, byFiles);
        return list.items;
    }

    fn push(b: *Builder, item: Item) !void {
        try b.items.append(b.out, item);
    }

    fn other(b: *Builder, id_base: []const u8, suffix: []const u8, parent: []const u8, path_: []const u8, drill: []const u8, count: usize, bytes: u64, files: u64, is_dir: bool, mtime: u64) !void {
        const weight = if (b.metric == .files) files else bytes;
        if (weight == 0 or count == 0) return;
        try b.push(.{
            .id = try std.fmt.allocPrint(b.out, "{s}{s}", .{ id_base, suffix }),
            .parent = parent,
            .name = try std.fmt.allocPrint(b.out, "Other ({d} items)", .{count}),
            .path = path_,
            .drill_path = drill,
            .value = weight,
            .total_bytes = bytes,
            .is_dir = is_dir,
            .category = .other,
            .file_count = files,
            .is_other = true,
            .modified_secs = mtime,
        });
    }

    fn tile(b: *Builder, id: usize, parent: []const u8, drill_if_file: []const u8) !void {
        const n = b.a.nodes.items[id];
        const p = try b.path(id);
        const dir = b.a.isDir(id);
        try b.push(.{
            .id = p,
            .parent = parent,
            .name = try b.out.dupe(u8, b.a.nodeName(id)),
            .path = p,
            .drill_path = if (dir) p else drill_if_file,
            .value = b.a.weight(id, b.metric),
            .total_bytes = n.size,
            .is_dir = dir,
            .category = b.a.category(id),
            .file_count = b.a.fileCount(id),
            .is_other = false,
            .modified_secs = n.modified_secs,
        });
    }
};

fn byFiles(a: *const Arena, x: u32, y: u32) bool {
    const fx = a.fileCount(x);
    const fy = a.fileCount(y);
    if (fx != fy) return fx > fy;
    const sx = a.nodes.items[x].size;
    const sy = a.nodes.items[y].size;
    if (sx != sy) return sx > sy;
    return std.mem.order(u8, a.nodeName(x), a.nodeName(y)) == .lt;
}

fn pctCeil(w: u64, pct: u64) u64 {
    return @intCast((@as(u128, w) * pct + 99) / 100);
}

/// Rows for `focused_id`, allocated in `out`.
pub fn build(a: *const Arena, out: Allocator, focused_id: usize, depth: u32, max_rows: usize, metric: Metric) ![]Item {
    var b: Builder = .{ .a = a, .out = out, .metric = metric };
    const focused = a.nodes.items[focused_id];
    const focused_weight = a.weight(focused_id, metric);
    const top = try b.ordered(focused_id);
    if (top.len == 0 or focused_weight == 0) return &.{};

    const focused_path = try b.path(focused_id);
    const focused_files = a.fileCount(focused_id);
    const min_group = pctCeil(focused_weight, 6);
    const min_sub = pctCeil(focused_weight, 10);
    const top_cap = @min(18, top.len);
    var expanded_groups: usize = 0;
    var emitted_count: usize = 0;
    var emitted_bytes: u64 = 0;
    var emitted_files: u64 = 0;

    for (top[0..top_cap]) |cid| {
        if (b.items.items.len >= max_rows -| 2) break;
        const c_id: usize = cid;
        const child = a.nodes.items[c_id];
        const cw = a.weight(c_id, metric);
        if (child.removed or cw == 0) continue;
        const c_dir = a.isDir(c_id);
        const c_files = a.fileCount(c_id);
        const allow = c_dir and depth >= 2 and expanded_groups < max_groups and cw >= min_group;
        const subs: []const u32 = if (allow) try b.ordered(c_id) else &.{};

        emitted_count += 1;
        emitted_bytes +|= child.size;
        emitted_files +|= c_files;
        const c_path = try b.path(c_id);

        if (subs.len == 0 or b.items.items.len + 2 > max_rows) {
            try b.tile(c_id, "", "");
            continue;
        }
        expanded_groups += 1;
        try b.push(.{
            .id = c_path,
            .parent = "",
            .name = try out.dupe(u8, a.nodeName(c_id)),
            .path = c_path,
            .drill_path = c_path,
            .value = cw,
            .total_bytes = child.size,
            .is_dir = true,
            .category = .folder,
            .file_count = c_files,
            .is_other = false,
            .modified_secs = child.modified_secs,
        });
        const remaining_budget = max_rows -| b.items.items.len -| 1;
        const sub_take = @min(@min(8, subs.len), @max(remaining_budget, 1));
        var sub_bytes: u64 = 0;
        var sub_files: u64 = 0;
        var sub_taken: usize = 0;
        var expanded_sub: usize = 0;
        for (subs[0..sub_take]) |gid| {
            if (b.items.items.len >= max_rows -| 2) break;
            const g_id: usize = gid;
            const grand = a.nodes.items[g_id];
            const gw = a.weight(g_id, metric);
            if (grand.removed or gw == 0) continue;
            const g_dir = a.isDir(g_id);
            const g_files = a.fileCount(g_id);
            const allow_sub = g_dir and depth >= 3 and expanded_sub < max_sub_groups and gw >= min_sub;
            const greats: []const u32 = if (allow_sub) try b.ordered(g_id) else &.{};
            sub_bytes +|= grand.size;
            sub_files +|= g_files;
            sub_taken += 1;
            const g_path = try b.path(g_id);
            const rem_for_grand = max_rows -| b.items.items.len -| 2;
            if (greats.len == 0 or rem_for_grand < 2) {
                try b.tile(g_id, c_path, c_path);
                continue;
            }
            expanded_sub += 1;
            try b.push(.{
                .id = g_path,
                .parent = c_path,
                .name = try out.dupe(u8, a.nodeName(g_id)),
                .path = g_path,
                .drill_path = g_path,
                .value = gw,
                .total_bytes = grand.size,
                .is_dir = true,
                .category = .folder,
                .file_count = g_files,
                .is_other = false,
                .modified_secs = grand.modified_secs,
            });
            const great_take = @min(@min(6, greats.len), @max(max_rows -| b.items.items.len -| 2, 1));
            var gb: u64 = 0;
            var gf: u64 = 0;
            var gt: usize = 0;
            for (greats[0..great_take]) |ggid| {
                const gg: usize = ggid;
                const great = a.nodes.items[gg];
                if (great.removed or a.weight(gg, metric) == 0) continue;
                gb +|= great.size;
                gf +|= a.fileCount(gg);
                gt += 1;
                try b.tile(gg, g_path, g_path);
            }
            try b.other(g_path, "::__other", g_path, g_path, g_path, greats.len -| gt, grand.size -| gb, g_files -| gf, true, grand.modified_secs);
        }
        try b.other(c_path, "::__other", c_path, c_path, c_path, subs.len -| sub_taken, child.size -| sub_bytes, c_files -| sub_files, true, child.modified_secs);
    }

    try b.other(focused_path, "::__other_root", "", focused_path, "", top.len -| emitted_count, focused.size -| emitted_bytes, focused_files -| emitted_files, false, focused.modified_secs);
    return b.items.items;
}
