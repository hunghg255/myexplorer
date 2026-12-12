//! STL, binary and ASCII (VeloFiles' `stl.rs`): binary when the size
//! matches the triangle count, ASCII when it starts with "solid" and
//! parses, else binary as far as the data goes. Z-up, millimetres.
const std = @import("std");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;

pub fn parse(arena: Allocator, data: []const u8) !model.Parsed {
    if (data.len < 15) return error.InvalidModel;
    if (data.len >= 84) {
        const n = std.mem.readInt(u32, data[80..84], .little);
        if (n > 0 and 84 + @as(u64, n) * 50 == data.len) return binary(arena, data, n);
    }
    const head = std.mem.trimStart(u8, data[0..@min(data.len, 256)], " \t\r\n");
    if (std.mem.startsWith(u8, head, "solid")) {
        if (ascii(arena, data)) |m| return m else |_| {}
    }
    if (data.len >= 84) {
        const n = std.mem.readInt(u32, data[80..84], .little);
        const count = @min(n, (data.len - 84) / 50);
        if (count > 0) return binary(arena, data, @intCast(count));
    }
    return error.InvalidModel;
}

fn f32At(d: []const u8, at: usize) f32 {
    return @bitCast(std.mem.readInt(u32, d[at..][0..4], .little));
}

fn binary(arena: Allocator, data: []const u8, n: u32) !model.Parsed {
    var p: model.Parsed = .{ .format = "STL", .z_up = true, .unit = "mm" };
    try p.triangles.ensureTotalCapacity(arena, n);
    const col = model.paletteColor(0);
    for (0..n) |i| {
        const b = 84 + i * 50;
        if (b + 50 > data.len) break;
        p.triangles.appendAssumeCapacity(.{
            .a = .{ f32At(data, b + 12), f32At(data, b + 16), f32At(data, b + 20) },
            .b = .{ f32At(data, b + 24), f32At(data, b + 28), f32At(data, b + 32) },
            .c = .{ f32At(data, b + 36), f32At(data, b + 40), f32At(data, b + 44) },
            .color = col,
        });
    }
    p.raw_vertex_count = @intCast(p.triangles.items.len * 3);
    return p;
}

fn ascii(arena: Allocator, data: []const u8) !model.Parsed {
    var p: model.Parsed = .{ .format = "STL", .z_up = true, .unit = "mm" };
    const col = model.paletteColor(0);
    var verts: [3][3]f32 = undefined;
    var vi: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        const s = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, s, "vertex")) continue;
        var it = std.mem.tokenizeAny(u8, s[6..], " \t");
        var v: [3]f32 = undefined;
        var ok = true;
        for (0..3) |k| {
            const tok = it.next() orelse {
                ok = false;
                break;
            };
            v[k] = std.fmt.parseFloat(f32, tok) catch {
                ok = false;
                break;
            };
        }
        if (!ok) continue;
        verts[vi] = v;
        vi += 1;
        if (vi == 3) {
            try p.triangles.append(arena, .{ .a = verts[0], .b = verts[1], .c = verts[2], .color = col });
            vi = 0;
        }
    }
    if (p.triangles.items.len == 0) return error.InvalidModel;
    p.raw_vertex_count = @intCast(p.triangles.items.len * 3);
    return p;
}

/// A binary STL of `tris` (for tests and fixtures), owned by `gpa`.
pub fn writeBinary(gpa: Allocator, tris: []const [3][3]f32) ![]u8 {
    const out = try gpa.alloc(u8, 84 + tris.len * 50);
    @memset(out, 0);
    @memcpy(out[0..12], "fixture stl ");
    std.mem.writeInt(u32, out[80..84], @intCast(tris.len), .little);
    for (tris, 0..) |tri, i| {
        const b = 84 + i * 50;
        for (tri, 0..) |v, vi| for (v, 0..) |c, k| {
            std.mem.writeInt(u32, out[b + 12 + vi * 12 + k * 4 ..][0..4], @bitCast(c), .little);
        };
    }
    return out;
}

/// A unit cube's 12 triangles, scaled by `s`.
pub fn cube(s: f32) [12][3][3]f32 {
    const v = [8][3]f32{ .{ 0, 0, 0 }, .{ s, 0, 0 }, .{ s, s, 0 }, .{ 0, s, 0 }, .{ 0, 0, s }, .{ s, 0, s }, .{ s, s, s }, .{ 0, s, s } };
    const f = [12][3]u8{ .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 4, 5, 6 }, .{ 4, 6, 7 }, .{ 0, 1, 5 }, .{ 0, 5, 4 }, .{ 2, 3, 7 }, .{ 2, 7, 6 }, .{ 1, 2, 6 }, .{ 1, 6, 5 }, .{ 0, 4, 7 }, .{ 0, 7, 3 } };
    var out: [12][3][3]f32 = undefined;
    for (f, 0..) |tri, i| out[i] = .{ v[tri[0]], v[tri[1]], v[tri[2]] };
    return out;
}

const t = std.testing;

test "binary STL" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = cube(20);
    const bin = try writeBinary(arena.allocator(), &c);
    const p = try parse(arena.allocator(), bin);
    try t.expectEqual(@as(usize, 12), p.triangles.items.len);
    try t.expect(p.z_up);
    try t.expectEqual(@as(f32, 20), p.triangles.items[0].b[0]);
}

test "ASCII STL, and a binary file whose header says solid" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const src =
        \\solid part
        \\  facet normal 0 0 1
        \\    outer loop
        \\      vertex 0 0 0
        \\      vertex 1.5 0 0
        \\      vertex 0 2e1 0
        \\    endloop
        \\  endfacet
        \\endsolid part
    ;
    const p = try parse(arena.allocator(), src);
    try t.expectEqual(@as(usize, 1), p.triangles.items.len);
    try t.expectEqual(@as(f32, 20), p.triangles.items[0].c[1]);
    const c = cube(1);
    const bin = try writeBinary(arena.allocator(), &c);
    @memcpy(bin[0..5], "solid");
    try t.expectEqual(@as(usize, 12), (try parse(arena.allocator(), bin)).triangles.items.len);
    try t.expectError(error.InvalidModel, parse(arena.allocator(), "solid nothing here at all"));
}
