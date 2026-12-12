//! Wavefront OBJ (VeloFiles used `tobj`): `v`, `f` with any of `v`,
//! `v/vt`, `v//vn`, `v/vt/vn` and negative indices, n-gons fanned into
//! triangles, `o`/`g` objects, `usemtl` with the diffuse `Kd` of the
//! `mtllib` beside it. Y-up, unitless.
const std = @import("std");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;

/// Reads a material library named by the OBJ (null when missing).
pub const MtlReader = struct {
    ctx: ?*anyopaque = null,
    read: ?*const fn (ctx: ?*anyopaque, arena: Allocator, name: []const u8) ?[]const u8 = null,
};

pub fn parse(arena: Allocator, src: []const u8, mtl: MtlReader) !model.Parsed {
    var p: model.Parsed = .{ .format = "OBJ", .unit = "units" };
    var verts: std.ArrayList([3]f32) = .empty;
    var materials: std.StringHashMapUnmanaged([3]f32) = .empty;
    var object: usize = 0;
    var object_has_faces = false;
    var objects: u32 = 0;
    var color: ?[3]f32 = null;
    var poly: std.ArrayList(usize) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len < 2 or line[0] == '#') continue;
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const kw = it.next() orelse continue;
        if (std.mem.eql(u8, kw, "v")) {
            var v: [3]f32 = .{ 0, 0, 0 };
            for (0..3) |k| v[k] = std.fmt.parseFloat(f32, it.next() orelse "0") catch 0;
            try verts.append(arena, v);
        } else if (std.mem.eql(u8, kw, "f")) {
            poly.clearRetainingCapacity();
            while (it.next()) |tok| {
                const end = std.mem.findScalar(u8, tok, '/') orelse tok.len;
                const idx = std.fmt.parseInt(i64, tok[0..end], 10) catch continue;
                const n: i64 = @intCast(verts.items.len);
                const abs = if (idx < 0) n + idx else idx - 1;
                if (abs < 0 or abs >= n) continue;
                try poly.append(arena, @intCast(abs));
            }
            if (poly.items.len < 3) continue;
            if (!object_has_faces) {
                object_has_faces = true;
                objects += 1;
            }
            const col = color orelse model.paletteColor(object);
            for (1..poly.items.len - 1) |k| {
                try p.triangles.append(arena, .{ .a = verts.items[poly.items[0]], .b = verts.items[poly.items[k]], .c = verts.items[poly.items[k + 1]], .color = col });
            }
        } else if (std.mem.eql(u8, kw, "o") or std.mem.eql(u8, kw, "g")) {
            if (object_has_faces) {
                object += 1;
                object_has_faces = false;
            }
        } else if (std.mem.eql(u8, kw, "mtllib")) {
            const name = std.mem.trim(u8, line[6..], " \t");
            if (mtl.read) |read| if (read(mtl.ctx, arena, name)) |text| try parseMtl(arena, text, &materials);
        } else if (std.mem.eql(u8, kw, "usemtl")) {
            const name = std.mem.trim(u8, line[6..], " \t");
            color = materials.get(name);
        }
    }
    p.raw_vertex_count = @intCast(verts.items.len);
    p.object_count = @max(1, objects);
    if (p.triangles.items.len == 0) return error.InvalidModel;
    return p;
}

fn parseMtl(arena: Allocator, src: []const u8, out: *std.StringHashMapUnmanaged([3]f32)) !void {
    var name: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const kw = it.next() orelse continue;
        if (std.mem.eql(u8, kw, "newmtl")) {
            name = try arena.dupe(u8, std.mem.trim(u8, line[6..], " \t"));
        } else if (std.mem.eql(u8, kw, "Kd")) {
            var c: [3]f32 = undefined;
            for (0..3) |k| c[k] = std.fmt.parseFloat(f32, it.next() orelse "1") catch 1;
            if (name) |n| try out.put(arena, n, c);
        }
    }
}

const t = std.testing;

test "faces in every form, n-gons, negative indices, objects" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const src =
        \\# quad and triangle
        \\o first
        \\v 0 0 0
        \\v 1 0 0
        \\v 1 1 0
        \\v 0 1 0
        \\vt 0 0
        \\vn 0 0 1
        \\f 1/1/1 2/1/1 3//1 4
        \\o second
        \\v 0 0 1
        \\f -1 -4 -3
    ;
    const p = try parse(arena.allocator(), src, .{});
    try t.expectEqual(@as(usize, 3), p.triangles.items.len);
    try t.expectEqual(@as(u32, 2), p.object_count);
    try t.expectEqual(@as(u32, 5), p.raw_vertex_count);
    try t.expectEqual(@as(f32, 1), p.triangles.items[2].a[2]);
    try t.expect(!std.meta.eql(p.triangles.items[0].color, p.triangles.items[2].color));
}

test "materials from the mtllib" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const R = struct {
        fn read(_: ?*anyopaque, _: Allocator, name: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, "m.mtl")) "newmtl red\nKd 1 0 0\n" else null;
        }
    };
    const p = try parse(arena.allocator(), "mtllib m.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n", .{ .read = R.read });
    try t.expectEqual([3]f32{ 1, 0, 0 }, p.triangles.items[0].color);
    try t.expectError(error.InvalidModel, parse(arena.allocator(), "v 0 0 0\n", .{}));
}
