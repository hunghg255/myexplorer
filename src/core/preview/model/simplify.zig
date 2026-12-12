//! Watertight vertex-clustering simplification (VeloFiles'
//! `simplify.rs`): vertices snap to the area-weighted mean of their voxel
//! cell, triangles whose corners share a cell drop out. Neighbours share
//! cells along shared edges, so no holes open. O(triangles) per pass, at
//! most three passes adapting the grid toward the target.
const std = @import("std");
const Raw = @import("model.zig").RawTriangle;

const Allocator = std.mem.Allocator;

/// Models with more triangles than this are simplified.
pub const threshold: usize = 400_000;
/// The triangle budget simplified models aim for.
pub const target: usize = 280_000;

const Key = [3]i32;
const Cell = struct { sum: [3]f64 = .{ 0, 0, 0 }, weight: f64 = 0, rep: [3]f32 };

/// `tris` with about `target_tris` triangles (a copy, owned by `gpa`).
pub fn simplify(gpa: Allocator, tris: []const Raw, min: [3]f32, max: [3]f32, target_tris: usize) ![]Raw {
    if (tris.len <= target_tris or target_tris < 100) return gpa.dupe(Raw, tris);
    const dx = @max(max[0] - min[0], 1e-6);
    const dy = @max(max[1] - min[1], 1e-6);
    const dz = @max(max[2] - min[2], 1e-6);
    const max_dim = @max(dx, @max(dy, dz));
    var grid = std.math.clamp(@sqrt(@as(f64, @floatFromInt(target_tris)) * 0.35), 48, 512);
    var best = try pass(gpa, tris, min, max_dim, grid);
    errdefer gpa.free(best);
    for (0..2) |_| {
        const n = best.len;
        if (n == 0) {
            gpa.free(best);
            return gpa.dupe(Raw, tris);
        }
        const ratio = @as(f64, @floatFromInt(target_tris)) / @as(f64, @floatFromInt(n));
        if (ratio >= 0.55 and ratio <= 1.45) break;
        const next = std.math.clamp(grid * @sqrt(ratio), 24, 1024);
        if (@abs(next - grid) < 1.5) break;
        grid = next;
        const cand = try pass(gpa, tris, min, max_dim, grid);
        if (cand.len > 0) {
            gpa.free(best);
            best = cand;
        } else gpa.free(cand);
    }
    return best;
}

fn keyOf(p: [3]f32, min: [3]f32, inv: f32) Key {
    return .{
        @intFromFloat(std.math.clamp(@floor((p[0] - min[0]) * inv), -1e9, 1e9)),
        @intFromFloat(std.math.clamp(@floor((p[1] - min[1]) * inv), -1e9, 1e9)),
        @intFromFloat(std.math.clamp(@floor((p[2] - min[2]) * inv), -1e9, 1e9)),
    };
}

fn finite(p: [3]f32) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]);
}

fn areaWeight(a: [3]f32, b: [3]f32, c: [3]f32) f64 {
    const ab = [3]f64{ b[0] - a[0], b[1] - a[1], b[2] - a[2] };
    const ac = [3]f64{ c[0] - a[0], c[1] - a[1], c[2] - a[2] };
    const x = ab[1] * ac[2] - ab[2] * ac[1];
    const y = ab[2] * ac[0] - ab[0] * ac[2];
    const z = ab[0] * ac[1] - ab[1] * ac[0];
    return @max(@sqrt(x * x + y * y + z * z), 1e-9);
}

fn pass(gpa: Allocator, tris: []const Raw, min: [3]f32, max_dim: f32, grid: f64) ![]Raw {
    const inv: f32 = @as(f32, @floatCast(grid)) / max_dim;
    var cells: std.AutoHashMapUnmanaged(Key, Cell) = .empty;
    defer cells.deinit(gpa);
    try cells.ensureTotalCapacity(gpa, @intCast(@min(tris.len / 3, 250_000)));
    for (tris) |tri| {
        const w = areaWeight(tri.a, tri.b, tri.c);
        for ([_][3]f32{ tri.a, tri.b, tri.c }) |p| {
            if (!finite(p)) continue;
            const gop = try cells.getOrPut(gpa, keyOf(p, min, inv));
            if (!gop.found_existing) gop.value_ptr.* = .{ .rep = p };
            const cell = gop.value_ptr;
            for (0..3) |k| cell.sum[k] += @as(f64, p[k]) * w;
            cell.weight += w;
        }
    }
    var it = cells.valueIterator();
    while (it.next()) |cell| if (cell.weight > 0) {
        for (0..3) |k| cell.rep[k] = @floatCast(cell.sum[k] / cell.weight);
    };
    var out: std.ArrayList(Raw) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, tris.len / 2);
    for (tris) |tri| {
        if (!finite(tri.a) or !finite(tri.b) or !finite(tri.c)) continue;
        const ka = keyOf(tri.a, min, inv);
        const kb = keyOf(tri.b, min, inv);
        const kc = keyOf(tri.c, min, inv);
        if (std.meta.eql(ka, kb) or std.meta.eql(kb, kc) or std.meta.eql(kc, ka)) continue;
        const ca = cells.get(ka) orelse continue;
        const cb = cells.get(kb) orelse continue;
        const cc = cells.get(kc) orelse continue;
        try out.append(gpa, .{ .a = ca.rep, .b = cb.rep, .c = cc.rep, .color = tri.color });
    }
    return out.toOwnedSlice(gpa);
}

/// Distinct corners of `tris` (for tests and stats).
pub fn uniqueVertices(gpa: Allocator, tris: []const Raw) !usize {
    var seen: std.AutoHashMapUnmanaged([3]u32, void) = .empty;
    defer seen.deinit(gpa);
    for (tris) |tri| for ([_][3]f32{ tri.a, tri.b, tri.c }) |p| {
        try seen.put(gpa, .{ @bitCast(p[0]), @bitCast(p[1]), @bitCast(p[2]) }, {});
    };
    return seen.count();
}

/// A dense `n` x `n` grid of quads (2 n² triangles), bent into a bowl, for tests.
pub fn testGrid(gpa: Allocator, n: usize) ![]Raw {
    const out = try gpa.alloc(Raw, 2 * n * n);
    const f = struct {
        fn p(i: usize, j: usize, nn: usize) [3]f32 {
            const x = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(nn));
            const y = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(nn));
            return .{ x * 100, y * 100, 10 * ((x - 0.5) * (x - 0.5) + (y - 0.5) * (y - 0.5)) };
        }
    }.p;
    var k: usize = 0;
    for (0..n) |i| for (0..n) |j| {
        out[k] = .{ .a = f(i, j, n), .b = f(i + 1, j, n), .c = f(i + 1, j + 1, n), .color = .{ 1, 0, 0 } };
        out[k + 1] = .{ .a = f(i, j, n), .b = f(i + 1, j + 1, n), .c = f(i, j + 1, n), .color = .{ 1, 0, 0 } };
        k += 2;
    };
    return out;
}

const t = std.testing;

test "a dense grid simplifies toward the target, keeping its bounds" {
    const tris = try testGrid(t.allocator, 150); // 45 000 triangles
    defer t.allocator.free(tris);
    const out = try simplify(t.allocator, tris, .{ 0, 0, 0 }, .{ 100, 100, 5 }, 8_000);
    defer t.allocator.free(out);
    try t.expect(out.len < tris.len / 2);
    try t.expect(out.len >= 8_000 * 55 / 100 and out.len <= 8_000 * 145 / 100);
    const before = try uniqueVertices(t.allocator, tris);
    const after = try uniqueVertices(t.allocator, out);
    try t.expectEqual(@as(usize, 151 * 151), before);
    try t.expect(after < before / 3);
    // Bounds stay within a cell of the original extent.
    var lo: f32 = 1e9;
    var hi: f32 = -1e9;
    for (out) |tri| for ([_][3]f32{ tri.a, tri.b, tri.c }) |p| {
        lo = @min(lo, p[0]);
        hi = @max(hi, p[0]);
    };
    try t.expect(lo < 3 and hi > 97);
}

test "small inputs come back whole" {
    const tris = try testGrid(t.allocator, 4);
    defer t.allocator.free(tris);
    const out = try simplify(t.allocator, tris, .{ 0, 0, 0 }, .{ 100, 100, 5 }, 1000);
    defer t.allocator.free(out);
    try t.expectEqual(tris.len, out.len);
}
