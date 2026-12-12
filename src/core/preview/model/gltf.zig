//! glTF 2.0 and GLB (VeloFiles used the `gltf` crate): the default (or
//! first) scene's node tree with matrices or TRS, triangle primitives'
//! positions and indices (u8/u16/u32) from embedded, `data:` or sibling
//! buffers, base colour factors; white unmaterialed primitives get a
//! palette tint. Textures, animations and skins are ignored. Y-up, metres.
const std = @import("std");
const model = @import("model.zig");

const Allocator = std.mem.Allocator;
const Mat = [16]f32; // column-major

/// Reads a buffer file named by a .gltf (null when missing).
pub const BufferReader = struct {
    ctx: ?*anyopaque = null,
    read: ?*const fn (ctx: ?*anyopaque, arena: Allocator, uri: []const u8) ?[]const u8 = null,
};

const Doc = struct {
    asset: struct { generator: ?[]const u8 = null } = .{},
    scene: ?usize = null,
    scenes: []const struct { nodes: []const usize = &.{} } = &.{},
    nodes: []const Node = &.{},
    meshes: []const struct { primitives: []const Primitive = &.{} } = &.{},
    accessors: []const Accessor = &.{},
    bufferViews: []const struct { buffer: usize = 0, byteOffset: usize = 0, byteLength: usize = 0, byteStride: ?usize = null } = &.{},
    buffers: []const struct { uri: ?[]const u8 = null, byteLength: usize = 0 } = &.{},
    materials: []const struct { pbrMetallicRoughness: struct { baseColorFactor: [4]f32 = .{ 1, 1, 1, 1 } } = .{} } = &.{},
};

const Node = struct {
    mesh: ?usize = null,
    children: []const usize = &.{},
    matrix: ?[16]f32 = null,
    translation: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
};

const Primitive = struct {
    attributes: struct { POSITION: ?usize = null } = .{},
    indices: ?usize = null,
    mode: u32 = 4,
    material: ?usize = null,
};

const Accessor = struct {
    bufferView: ?usize = null,
    byteOffset: usize = 0,
    componentType: u32 = 5126,
    count: usize = 0,
    type: []const u8 = "SCALAR",
};

pub fn isGlb(data: []const u8) bool {
    return data.len >= 12 and std.mem.eql(u8, data[0..4], "glTF");
}

pub fn parse(arena: Allocator, data: []const u8, reader: BufferReader) !model.Parsed {
    var json: []const u8 = data;
    var bin: ?[]const u8 = null;
    const glb = isGlb(data);
    if (glb) {
        var pos: usize = 12;
        json = "";
        while (pos + 8 <= data.len) {
            const len = std.mem.readInt(u32, data[pos..][0..4], .little);
            const kind = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
            const body = data[pos + 8 .. @min(data.len, pos + 8 + len)];
            if (kind == 0x4E4F534A) json = body else if (kind == 0x004E4942) bin = body;
            pos += 8 + std.mem.alignForward(usize, len, 4);
        }
        if (json.len == 0) return error.InvalidModel;
    }
    const doc = std.json.parseFromSliceLeaky(Doc, arena, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.InvalidModel;
    const buffers = try arena.alloc(?[]const u8, doc.buffers.len);
    for (doc.buffers, buffers, 0..) |b, *out, i| {
        out.* = if (b.uri) |uri| try loadUri(arena, uri, reader) else if (i == 0) bin else null;
    }
    var w: Walker = .{ .arena = arena, .doc = &doc, .buffers = buffers, .p = .{ .format = if (glb) "GLB" else "glTF", .unit = "m", .generator = doc.asset.generator orelse "" } };
    const scene_nodes: []const usize = if (doc.scenes.len > 0) doc.scenes[@min(doc.scene orelse 0, doc.scenes.len - 1)].nodes else &.{};
    if (scene_nodes.len > 0) {
        for (scene_nodes) |n| try w.visit(n, identity, 0);
    } else {
        // No scene: every node that is nobody's child.
        const child = try arena.alloc(bool, doc.nodes.len);
        @memset(child, false);
        for (doc.nodes) |n| for (n.children) |c| if (c < child.len) {
            child[c] = true;
        };
        for (child, 0..) |is_child, i| if (!is_child) try w.visit(i, identity, 0);
    }
    w.p.object_count = @max(1, w.instances);
    if (w.p.triangles.items.len == 0) return error.InvalidModel;
    return w.p;
}

fn loadUri(arena: Allocator, uri: []const u8, reader: BufferReader) !?[]const u8 {
    if (std.mem.startsWith(u8, uri, "data:")) {
        const comma = std.mem.find(u8, uri, ";base64,") orelse return null;
        const b64 = uri[comma + 8 ..];
        const dec = std.base64.standard.Decoder;
        const n = dec.calcSizeForSlice(b64) catch return null;
        const out = try arena.alloc(u8, n);
        dec.decode(out, b64) catch return null;
        return out;
    }
    const read = reader.read orelse return null;
    return read(reader.ctx, arena, uri);
}

const identity: Mat = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };

fn mul(a: Mat, b: Mat) Mat {
    var o: Mat = undefined;
    for (0..4) |c| for (0..4) |r| {
        o[c * 4 + r] = a[r] * b[c * 4] + a[4 + r] * b[c * 4 + 1] + a[8 + r] * b[c * 4 + 2] + a[12 + r] * b[c * 4 + 3];
    };
    return o;
}

fn trs(n: Node) Mat {
    if (n.matrix) |m| return m;
    const x = n.rotation[0];
    const y = n.rotation[1];
    const z = n.rotation[2];
    const wq = n.rotation[3];
    const s = n.scale;
    const tr = n.translation;
    return .{
        (1 - 2 * (y * y + z * z)) * s[0], (2 * (x * y + z * wq)) * s[0],    (2 * (x * z - y * wq)) * s[0],    0,
        (2 * (x * y - z * wq)) * s[1],    (1 - 2 * (x * x + z * z)) * s[1], (2 * (y * z + x * wq)) * s[1],    0,
        (2 * (x * z + y * wq)) * s[2],    (2 * (y * z - x * wq)) * s[2],    (1 - 2 * (x * x + y * y)) * s[2], 0,
        tr[0],                            tr[1],                            tr[2],                            1,
    };
}

fn apply(m: Mat, p: [3]f32) [3]f32 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14],
    };
}

const Walker = struct {
    arena: Allocator,
    doc: *const Doc,
    buffers: []const ?[]const u8,
    p: model.Parsed,
    instances: u32 = 0,

    fn visit(w: *Walker, index: usize, parent: Mat, depth: usize) !void {
        if (index >= w.doc.nodes.len or depth > 64) return;
        const node = w.doc.nodes[index];
        const world = mul(parent, trs(node));
        if (node.mesh) |mi| if (mi < w.doc.meshes.len) {
            w.instances += 1;
            for (w.doc.meshes[mi].primitives, 0..) |prim, pi| try w.primitive(prim, pi, world);
        };
        for (node.children) |c| try w.visit(c, world, depth + 1);
    }

    fn primitive(w: *Walker, prim: Primitive, index: usize, world: Mat) !void {
        if (prim.mode != 4) return;
        const pos = w.accessor(prim.attributes.POSITION orelse return) orelse return;
        if (pos.acc.componentType != 5126 or !std.mem.eql(u8, pos.acc.type, "VEC3")) return;
        w.p.raw_vertex_count +|= @intCast(pos.acc.count);
        const factor = if (prim.material) |m| (if (m < w.doc.materials.len) w.doc.materials[m].pbrMetallicRoughness.baseColorFactor else null) else null;
        const color: [3]f32 = if (factor) |f| .{ f[0], f[1], f[2] } else model.paletteColor(w.instances + index);
        if (prim.indices) |ii| {
            const idx = w.accessor(ii) orelse return;
            var k: usize = 0;
            while (k + 2 < idx.acc.count) : (k += 3) {
                const a = idx.index(k) orelse break;
                const b = idx.index(k + 1) orelse break;
                const c = idx.index(k + 2) orelse break;
                try w.triangle(pos, a, b, c, world, color);
            }
        } else {
            var k: usize = 0;
            while (k + 2 < pos.acc.count) : (k += 3) try w.triangle(pos, k, k + 1, k + 2, world, color);
        }
    }

    fn triangle(w: *Walker, pos: View, a: usize, b: usize, c: usize, world: Mat, color: [3]f32) !void {
        const pa = pos.vec3(a) orelse return;
        const pb = pos.vec3(b) orelse return;
        const pc = pos.vec3(c) orelse return;
        try w.p.triangles.append(w.arena, .{ .a = apply(world, pa), .b = apply(world, pb), .c = apply(world, pc), .color = color });
    }

    fn accessor(w: *Walker, i: usize) ?View {
        if (i >= w.doc.accessors.len) return null;
        const acc = w.doc.accessors[i];
        const bv_i = acc.bufferView orelse return null;
        if (bv_i >= w.doc.bufferViews.len) return null;
        const bv = w.doc.bufferViews[bv_i];
        if (bv.buffer >= w.buffers.len) return null;
        const buf = w.buffers[bv.buffer] orelse return null;
        if (bv.byteOffset > buf.len) return null;
        const view = buf[bv.byteOffset..@min(buf.len, bv.byteOffset + bv.byteLength)];
        const comp: usize = switch (acc.componentType) {
            5120, 5121 => 1,
            5122, 5123 => 2,
            else => 4,
        };
        const n: usize = if (std.mem.eql(u8, acc.type, "VEC3")) 3 else if (std.mem.eql(u8, acc.type, "VEC2")) 2 else if (std.mem.eql(u8, acc.type, "VEC4")) 4 else 1;
        return .{ .acc = acc, .data = if (acc.byteOffset <= view.len) view[acc.byteOffset..] else &.{}, .stride = bv.byteStride orelse comp * n };
    }
};

const View = struct {
    acc: Accessor,
    data: []const u8,
    stride: usize,

    fn vec3(v: View, i: usize) ?[3]f32 {
        if (i >= v.acc.count) return null;
        const at = i * v.stride;
        if (at + 12 > v.data.len) return null;
        var out: [3]f32 = undefined;
        for (0..3) |k| out[k] = @bitCast(std.mem.readInt(u32, v.data[at + k * 4 ..][0..4], .little));
        return out;
    }

    fn index(v: View, i: usize) ?usize {
        const size: usize = switch (v.acc.componentType) {
            5121 => 1,
            5123 => 2,
            5125 => 4,
            else => return null,
        };
        const stride = if (v.stride < size) size else v.stride;
        const at = i * stride;
        if (at + size > v.data.len) return null;
        return switch (size) {
            1 => v.data[at],
            2 => std.mem.readInt(u16, v.data[at..][0..2], .little),
            else => std.mem.readInt(u32, v.data[at..][0..4], .little),
        };
    }
};

/// A GLB of one triangle-indexed mesh (for tests and fixtures), owned by `gpa`.
pub fn writeGlb(gpa: Allocator, positions: []const [3]f32, indices: []const u16, json_extra_node: []const u8) ![]u8 {
    var bin: std.ArrayList(u8) = .empty;
    defer bin.deinit(gpa);
    for (positions) |p| for (p) |c| try bin.appendSlice(gpa, &std.mem.toBytes(c));
    const pos_len = bin.items.len;
    for (indices) |i| try bin.appendSlice(gpa, &std.mem.toBytes(i));
    while (bin.items.len % 4 != 0) try bin.append(gpa, 0);
    const json = try gpa.print(
        \\{{"asset":{{"version":"2.0","generator":"myexplorer test"}},"scene":0,"scenes":[{{"nodes":[0]}}],
        \\"nodes":[{{"mesh":0,"children":[1]}},{{"mesh":0{s}}}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0,"NORMAL":0}},"indices":1,"material":0}}]}}],
        \\"materials":[{{"pbrMetallicRoughness":{{"baseColorFactor":[1,0,0,1]}}}}],
        \\"accessors":[{{"bufferView":0,"componentType":5126,"count":{d},"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":{d},"type":"SCALAR"}}],
        \\"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{d}}},{{"buffer":0,"byteOffset":{d},"byteLength":{d}}}],
        \\"buffers":[{{"byteLength":{d}}}]}}
    , .{ json_extra_node, positions.len, indices.len, pos_len, pos_len, indices.len * 2, bin.items.len });
    defer gpa.free(json);
    const json_len = std.mem.alignForward(usize, json.len, 4);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const total = 12 + 8 + json_len + 8 + bin.items.len;
    try out.appendSlice(gpa, "glTF");
    try out.appendSlice(gpa, &std.mem.toBytes(@as(u32, 2)));
    try out.appendSlice(gpa, &std.mem.toBytes(@as(u32, @intCast(total))));
    try out.appendSlice(gpa, &std.mem.toBytes(@as(u32, @intCast(json_len))));
    try out.appendSlice(gpa, &std.mem.toBytes(@as(u32, 0x4E4F534A)));
    try out.appendSlice(gpa, json);
    for (json.len..json_len) |_| try out.append(gpa, ' ');
    try out.appendSlice(gpa, &std.mem.toBytes(@as(u32, @intCast(bin.items.len))));
    try out.appendSlice(gpa, &std.mem.toBytes(@as(u32, 0x004E4942)));
    try out.appendSlice(gpa, bin.items);
    return out.toOwnedSlice(gpa);
}

const t = std.testing;

test "GLB with a node tree, indices and a base colour" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const glb = try writeGlb(t.allocator, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 } }, &.{ 0, 1, 2, 2, 1, 3 }, ",\"translation\":[0,0,5],\"scale\":[2,2,2]");
    defer t.allocator.free(glb);
    const p = try parse(arena.allocator(), glb, .{});
    try t.expectEqualStrings("GLB", p.format);
    try t.expectEqualStrings("myexplorer test", p.generator);
    try t.expectEqual(@as(usize, 4), p.triangles.items.len); // the mesh twice
    try t.expectEqual(@as(u32, 2), p.object_count);
    try t.expectEqual([3]f32{ 1, 0, 0 }, p.triangles.items[0].color);
    // The child: scaled by 2, moved 5 along Z.
    try t.expectEqual([3]f32{ 2, 0, 5 }, p.triangles.items[2].b);
}

test "glTF with a data: buffer and no indices" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var raw: [36]u8 = undefined;
    const pts = [9]f32{ 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    for (pts, 0..) |c, i| std.mem.writeInt(u32, raw[i * 4 ..][0..4], @bitCast(c), .little);
    var b64: [48]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64, &raw);
    const json = try std.mem.concat(arena.allocator(), u8, &.{
        "{\"nodes\":[{\"mesh\":0,\"rotation\":[0.7071068,0,0,0.7071068]}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":0}}]}],",
        "\"accessors\":[{\"bufferView\":0,\"componentType\":5126,\"count\":3,\"type\":\"VEC3\"}],\"bufferViews\":[{\"buffer\":0,\"byteLength\":36}],",
        "\"buffers\":[{\"byteLength\":36,\"uri\":\"data:application/octet-stream;base64,",
        enc,
        "\"}]}",
    });
    const p = try parse(arena.allocator(), json, .{});
    try t.expectEqualStrings("glTF", p.format);
    try t.expectEqual(@as(usize, 1), p.triangles.items.len);
    // 90° about X: (0,0,1) -> (0,-1,0).
    try t.expect(@abs(p.triangles.items[0].c[1] + 1) < 1e-5);
    try t.expectError(error.InvalidModel, parse(arena.allocator(), "{}", .{}));
}
