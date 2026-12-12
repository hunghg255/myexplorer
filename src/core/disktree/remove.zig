//! Incremental removal: a deleted file or folder leaves the in-memory tree
//! without rescanning (VeloFiles' `remove_path`).
const std = @import("std");
const arena_mod = @import("arena.zig");

const Arena = arena_mod.Arena;
const none = arena_mod.none;

/// Marks `target` and its subtree removed and refreshes every ancestor's
/// totals. False for the root, an unknown path or one already removed.
pub fn removePath(a: *Arena, target: []const u8) !bool {
    const idx = a.findNode(target) orelse return false;
    if (idx == 0 or a.nodes.items[idx].removed) return false;

    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(a.gpa);
    try stack.append(a.gpa, @intCast(idx));
    while (stack.pop()) |cur| {
        if (a.nodes.items[cur].removed) continue;
        a.nodes.items[cur].removed = true;
        for (a.childrenOf(cur)) |cid| try stack.append(a.gpa, cid);
    }

    // Drop it from its parent's CSR slice (order of the rest is kept).
    const parent = a.nodes.items[idx].parent;
    const p_dir = a.nodes.items[parent].dir_idx;
    const meta = &a.dirs.items[p_dir];
    const slice = a.children.items[meta.children_start..][0..meta.children_len];
    if (std.mem.findScalar(u32, slice, @intCast(idx))) |pos| {
        std.mem.copyForwards(u32, slice[pos..], slice[pos + 1 ..]);
        meta.children_len -= 1;
    }

    // Walk up: recompute each ancestor, then re-rank it among its siblings.
    var cur: u32 = parent;
    while (cur != none) {
        a.aggregate(cur);
        const up = a.nodes.items[cur].parent;
        if (up != none) {
            const um = a.dirs.items[a.nodes.items[up].dir_idx];
            std.mem.sort(u32, a.children.items[um.children_start..][0..um.children_len], a, Arena.lessBySize);
        }
        cur = up;
    }
    return true;
}
