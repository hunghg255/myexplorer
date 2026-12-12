//! 3D models for previews (VeloFiles' `model3d/mod.rs`): STL, OBJ,
//! glTF/GLB and 3MF parsers fill a `Parsed`; `finalize` measures it in
//! source units, turns Z-up files Y-up, centres it, simplifies meshes over
//! 400k triangles, and colours uncoloured objects from a palette.
const std = @import("std");
const types = @import("../types.zig");
const simplify = @import("simplify.zig");

const Allocator = std.mem.Allocator;

pub const RawTriangle = struct { a: [3]f32, b: [3]f32, c: [3]f32, color: [3]f32 };

/// What a format parser gives (all in the caller's arena).
pub const Parsed = struct {
    format: []const u8,
    triangles: std.ArrayList(RawTriangle) = .empty,
    raw_vertex_count: u32 = 0,
    object_count: u32 = 1,
    z_up: bool = false,
    unit: []const u8 = "units",
    generator: []const u8 = "",
    thumbnail_png: []const u8 = "",
};

/// A distinct palette for objects without colours.
pub const palette = [_][3]f32{
    .{ 0.29, 0.56, 0.89 }, // studio blue
    .{ 0.91, 0.55, 0.24 }, // amber
    .{ 0.24, 0.72, 0.56 }, // mint teal
    .{ 0.64, 0.45, 0.88 }, // violet
    .{ 0.86, 0.36, 0.44 }, // coral rose
    .{ 0.52, 0.68, 0.30 }, // olive
};

pub fn paletteColor(i: usize) [3]f32 {
    return palette[i % palette.len];
}

fn finite(p: [3]f32) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]);
}

fn toU8(c: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(c, 0, 1) * 255));
}

/// The model to show, in `arena`; error.EmptyModel without geometry.
pub fn finalize(arena: Allocator, gpa: Allocator, p: *const Parsed) !types.Model {
    const tris = p.triangles.items;
    if (tris.len == 0) return error.EmptyModel;
    var raw_min: [3]f32 = @splat(std.math.inf(f32));
    var raw_max: [3]f32 = @splat(-std.math.inf(f32));
    for (tris) |tri| for ([_][3]f32{ tri.a, tri.b, tri.c }) |v| for (0..3) |k| {
        if (std.math.isFinite(v[k])) {
            raw_min[k] = @min(raw_min[k], v[k]);
            raw_max[k] = @max(raw_max[k], v[k]);
        }
    };
    if (!finite(raw_min) or !finite(raw_max)) return error.EmptyModel;
    const yup = struct {
        fn f(v: [3]f32, z_up: bool) [3]f32 {
            return if (z_up) .{ v[0], v[2], -v[1] } else v;
        }
    }.f;
    var mn: [3]f32 = @splat(std.math.inf(f32));
    var mx: [3]f32 = @splat(-std.math.inf(f32));
    for (tris) |tri| for ([_][3]f32{ tri.a, tri.b, tri.c }) |raw| {
        const v = yup(raw, p.z_up);
        for (0..3) |k| if (std.math.isFinite(v[k])) {
            mn[k] = @min(mn[k], v[k]);
            mx[k] = @max(mx[k], v[k]);
        };
    };
    const center = [3]f32{ (mn[0] + mx[0]) / 2, (mn[1] + mx[1]) / 2, (mn[2] + mx[2]) / 2 };
    const d = [3]f32{ @max(mx[0] - mn[0], 0), @max(mx[1] - mn[1], 0), @max(mx[2] - mn[2], 0) };
    const radius = @max(@sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]) / 2, 1e-3);
    const decimated = tris.len > simplify.threshold;
    const owned: ?[]RawTriangle = if (decimated) try simplify.simplify(gpa, tris, raw_min, raw_max, simplify.target) else null;
    defer if (owned) |o| gpa.free(o);
    const render = owned orelse tris;
    var out: std.ArrayList(types.Triangle) = .empty;
    try out.ensureTotalCapacity(arena, render.len);
    for (render) |tri| {
        const a = yup(tri.a, p.z_up);
        const b = yup(tri.b, p.z_up);
        const c = yup(tri.c, p.z_up);
        if (!finite(a) or !finite(b) or !finite(c)) continue;
        const sub = struct {
            fn f(v: [3]f32, o: [3]f32) [3]f32 {
                return .{ v[0] - o[0], v[1] - o[1], v[2] - o[2] };
            }
        }.f;
        out.appendAssumeCapacity(.{ .a = sub(a, center), .b = sub(b, center), .c = sub(c, center), .rgb = .{ toU8(tri.color[0]), toU8(tri.color[1]), toU8(tri.color[2]) } });
    }
    return .{
        .format = p.format,
        .triangle_count = @intCast(tris.len),
        .vertex_count = if (p.raw_vertex_count > 0) p.raw_vertex_count else @intCast(tris.len * 3),
        .object_count = @max(1, p.object_count),
        .size = .{ @max(raw_max[0] - raw_min[0], 0), @max(raw_max[1] - raw_min[1], 0), @max(raw_max[2] - raw_min[2], 0) },
        .height_yup = d[1],
        .unit = p.unit,
        .generator = p.generator,
        .thumbnail_png = p.thumbnail_png,
        .decimated = decimated,
        .triangles = out.items,
        .radius = radius,
    };
}

const t = std.testing;

test "finalize centres, turns Z-up and measures" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Parsed = .{ .format = "STL", .z_up = true, .unit = "mm" };
    try p.triangles.append(a, .{ .a = .{ 0, 0, 0 }, .b = .{ 10, 0, 0 }, .c = .{ 0, 20, 30 }, .color = paletteColor(0) });
    const m = try finalize(a, t.allocator, &p);
    try t.expectEqual(@as(f64, 10), m.size[0]);
    try t.expectEqual(@as(f64, 20), m.size[1]);
    try t.expectEqual(@as(f64, 30), m.size[2]);
    try t.expectEqual(@as(f64, 30), m.height_yup); // Z became Y
    try t.expectEqual(@as(u32, 3), m.vertex_count);
    try t.expectEqual(@as(f32, -5), m.triangles[0].a[0]);
    try t.expectEqual(@as(f32, -15), m.triangles[0].a[1]);
    try t.expectEqual(@as(u8, 74), m.triangles[0].rgb[0]);
    const empty: Parsed = .{ .format = "OBJ" };
    try t.expectError(error.EmptyModel, finalize(a, t.allocator, &empty));
}

test {
    _ = simplify;
}
