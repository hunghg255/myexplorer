//! 3MF meshes: the package's root model (from `_rels/.rels`, else
//! `3D/3dmodel.model`), its objects' vertices and triangles, components
//! (also in other model parts, the production extension slicers write),
//! build items with their transforms, base material and colour group
//! colours. Z-up, in the model's unit.
const std = @import("std");
const model = @import("model.zig");
const xml = @import("../xml.zig");
const Parts = @import("../xlsx.zig").Parts;

const Allocator = std.mem.Allocator;
const Affine = [12]f32; // 3MF order: m00 m01 m02 m10 m11 m12 m20 m21 m22 m30 m31 m32
const identity: Affine = .{ 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0 };

const max_part = 256 << 20;

const Component = struct { object: u32, transform: Affine, path: ?[]const u8 };

const Object = struct {
    vertices: std.ArrayList([3]f32) = .empty,
    /// v1, v2, v3 and a colour (or null for the object's).
    triangles: std.ArrayList(struct { v: [3]u32, color: ?[3]f32 }) = .empty,
    components: std.ArrayList(Component) = .empty,
    color: ?[3]f32 = null,
};

const File = struct {
    objects: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    build: std.ArrayList(Component) = .empty,
    unit: []const u8 = "mm",
    application: []const u8 = "",
};

/// The root model's part name.
pub fn rootModel(arena: Allocator, parts: Parts) ![]const u8 {
    const fallback = "3D/3dmodel.model";
    const rels = (try parts.read(parts.ctx, arena, "_rels/.rels", 1 << 20)) orelse return fallback;
    var s = xml.Scanner.init(rels);
    while (s.next()) |tok| switch (tok) {
        .open => |o| if (std.mem.eql(u8, o.local(), "Relationship")) {
            const ty = o.attr("Type") orelse continue;
            if (!std.mem.endsWith(u8, ty, "/3dmodel")) continue;
            const target = o.attr("Target") orelse continue;
            return if (target.len > 0 and target[0] == '/') target[1..] else target;
        },
        else => {},
    };
    return fallback;
}

pub fn parse(arena: Allocator, parts: Parts) !model.Parsed {
    const root_name = try rootModel(arena, parts);
    var files: std.StringHashMapUnmanaged(File) = .empty;
    // A copy: loading other parts may move the map's values.
    const root = (try loadFile(arena, parts, &files, root_name) orelse return error.InvalidModel).*;
    var p: model.Parsed = .{ .format = "3MF", .z_up = true, .unit = unitLabel(root.unit), .generator = root.application };
    var e: Emitter = .{ .arena = arena, .parts = parts, .files = &files, .p = &p };
    if (root.build.items.len > 0) {
        for (root.build.items, 0..) |item, i| {
            e.object_index = i;
            try e.emit(root_name, item.object, item.transform, 0);
        }
        p.object_count = @intCast(root.build.items.len);
    } else {
        var it = root.objects.iterator();
        var i: usize = 0;
        while (it.next()) |kv| : (i += 1) {
            e.object_index = i;
            try e.emit(root_name, kv.key_ptr.*, identity, 0);
        }
        p.object_count = @intCast(@max(1, i));
    }
    if (p.triangles.items.len == 0) return error.InvalidModel;
    return p;
}

fn unitLabel(u: []const u8) []const u8 {
    if (std.mem.eql(u8, u, "meter")) return "m";
    if (std.mem.eql(u8, u, "millimeter") or std.mem.eql(u8, u, "mm")) return "mm";
    if (std.mem.eql(u8, u, "centimeter")) return "cm";
    if (std.mem.eql(u8, u, "inch")) return "in";
    if (std.mem.eql(u8, u, "foot")) return "ft";
    if (std.mem.eql(u8, u, "micron")) return "µm";
    return "mm";
}

fn loadFile(arena: Allocator, parts: Parts, files: *std.StringHashMapUnmanaged(File), name: []const u8) !?*File {
    if (files.getPtr(name)) |f| return f;
    const src = (try parts.read(parts.ctx, arena, name, max_part)) orelse return null;
    try files.put(arena, name, try parseFile(arena, src));
    return files.getPtr(name);
}

fn parseColor(s: []const u8) ?[3]f32 {
    const hex = std.mem.trimStart(u8, s, "#");
    if (hex.len < 6) return null;
    var out: [3]f32 = undefined;
    for (0..3) |i| out[i] = @as(f32, @floatFromInt(std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null)) / 255;
    return out;
}

fn parseTransform(s: ?[]const u8) Affine {
    const str = s orelse return identity;
    var out = identity;
    var it = std.mem.tokenizeAny(u8, str, " \t\r\n");
    for (0..12) |i| out[i] = std.fmt.parseFloat(f32, it.next() orelse return identity) catch return identity;
    return out;
}

fn num(o: xml.Tag, key: []const u8) f32 {
    return std.fmt.parseFloat(f32, o.attr(key) orelse return 0) catch 0;
}

fn int(o: xml.Tag, key: []const u8) ?u32 {
    return std.fmt.parseInt(u32, o.attr(key) orelse return null, 10) catch null;
}

pub fn parseFile(arena: Allocator, src: []const u8) !File {
    var f: File = .{};
    var groups: std.AutoHashMapUnmanaged(u32, std.ArrayList([3]f32)) = .empty;
    var group: ?u32 = null;
    var cur: ?*Object = null;
    var cur_pid: ?u32 = null;
    var s = xml.Scanner.init(src);
    while (s.next()) |tok| switch (tok) {
        .open => |o| {
            const n = o.local();
            if (std.mem.eql(u8, n, "model")) {
                if (o.attr("unit")) |u| f.unit = u;
            } else if (std.mem.eql(u8, n, "metadata")) {
                const name = o.attr("name") orelse continue;
                if (o.self_closing) continue;
                if (std.ascii.eqlIgnoreCase(name, "Application")) if (s.next()) |v| switch (v) {
                    .text => |txt| f.application = try xml.decode(arena, std.mem.trim(u8, txt, " \t\r\n")),
                    else => {},
                };
            } else if (std.mem.eql(u8, n, "basematerials") or std.mem.eql(u8, n, "colorgroup")) {
                group = int(o, "id");
                if (group) |g| try groups.put(arena, g, .empty);
            } else if (std.mem.eql(u8, n, "base") or std.mem.eql(u8, n, "color")) {
                const g = group orelse continue;
                const c = parseColor(o.attr("displaycolor") orelse o.attr("color") orelse continue) orelse continue;
                try groups.getPtr(g).?.append(arena, c);
            } else if (std.mem.eql(u8, n, "object")) {
                const id = int(o, "id") orelse continue;
                const gop = try f.objects.getOrPut(arena, id);
                gop.value_ptr.* = .{};
                cur = gop.value_ptr;
                cur_pid = int(o, "pid");
                if (cur_pid) |pid| if (groups.get(pid)) |list| {
                    const pi = int(o, "pindex") orelse 0;
                    if (pi < list.items.len) cur.?.color = list.items[pi];
                };
            } else if (std.mem.eql(u8, n, "vertex")) {
                if (cur) |ob| try ob.vertices.append(arena, .{ num(o, "x"), num(o, "y"), num(o, "z") });
            } else if (std.mem.eql(u8, n, "triangle")) {
                const ob = cur orelse continue;
                const v = [3]u32{ int(o, "v1") orelse continue, int(o, "v2") orelse continue, int(o, "v3") orelse continue };
                var color: ?[3]f32 = null;
                if (int(o, "pid") orelse cur_pid) |pid| if (groups.get(pid)) |list| if (int(o, "p1")) |p1| if (p1 < list.items.len) {
                    color = list.items[p1];
                };
                try ob.triangles.append(arena, .{ .v = v, .color = color });
            } else if (std.mem.eql(u8, n, "component")) {
                const ob = cur orelse continue;
                try ob.components.append(arena, .{ .object = int(o, "objectid") orelse continue, .transform = parseTransform(o.attr("transform")), .path = o.attr("path") });
            } else if (std.mem.eql(u8, n, "item")) {
                try f.build.append(arena, .{ .object = int(o, "objectid") orelse continue, .transform = parseTransform(o.attr("transform")), .path = o.attr("path") });
            }
        },
        .close => |c| {
            const n = xml.localName(c);
            if (std.mem.eql(u8, n, "object")) cur = null else if (std.mem.eql(u8, n, "basematerials") or std.mem.eql(u8, n, "colorgroup")) group = null;
        },
        .text => {},
    };
    return f;
}

/// `p` through `a`, then `b` (row vectors: p * A * B).
fn compose(a: Affine, b: Affine) Affine {
    var o: Affine = undefined;
    for (0..4) |r| for (0..3) |c| {
        const ar = [4]f32{ if (r < 3) a[r * 3] else a[9], if (r < 3) a[r * 3 + 1] else a[10], if (r < 3) a[r * 3 + 2] else a[11], if (r < 3) 0 else 1 };
        o[r * 3 + c] = ar[0] * b[c] + ar[1] * b[3 + c] + ar[2] * b[6 + c] + ar[3] * b[9 + c];
    };
    return o;
}

fn apply(m: Affine, p: [3]f32) [3]f32 {
    return .{
        p[0] * m[0] + p[1] * m[3] + p[2] * m[6] + m[9],
        p[0] * m[1] + p[1] * m[4] + p[2] * m[7] + m[10],
        p[0] * m[2] + p[1] * m[5] + p[2] * m[8] + m[11],
    };
}

const Emitter = struct {
    arena: Allocator,
    parts: Parts,
    files: *std.StringHashMapUnmanaged(File),
    p: *model.Parsed,
    object_index: usize = 0,

    fn emit(e: *Emitter, file_name: []const u8, id: u32, m: Affine, depth: usize) !void {
        if (depth > 16) return;
        const file = try loadFile(e.arena, e.parts, e.files, file_name) orelse return;
        const ob = file.objects.getPtr(id) orelse return;
        const base = ob.color orelse model.paletteColor(e.object_index);
        e.p.raw_vertex_count +|= @intCast(ob.vertices.items.len);
        const verts = ob.vertices.items;
        try e.p.triangles.ensureUnusedCapacity(e.arena, ob.triangles.items.len);
        for (ob.triangles.items) |tri| {
            if (tri.v[0] >= verts.len or tri.v[1] >= verts.len or tri.v[2] >= verts.len) continue;
            e.p.triangles.appendAssumeCapacity(.{ .a = apply(m, verts[tri.v[0]]), .b = apply(m, verts[tri.v[1]]), .c = apply(m, verts[tri.v[2]]), .color = tri.color orelse base });
        }
        for (ob.components.items) |comp| {
            const target = if (comp.path) |path| (if (path.len > 0 and path[0] == '/') path[1..] else path) else file_name;
            try e.emit(target, comp.object, compose(comp.transform, m), depth + 1);
        }
    }
};

const t = std.testing;

const Fake = struct {
    files: []const [2][]const u8,
    fn read(ctx: *anyopaque, _: Allocator, name: []const u8, _: usize) anyerror!?[]const u8 {
        const f: *const Fake = @ptrCast(@alignCast(ctx));
        for (f.files) |kv| if (std.mem.eql(u8, kv[0], name)) return kv[1];
        return null;
    }
};

test "objects, components in another part, build transforms, colours" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const root =
        \\<?xml version="1.0"?><model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
        \\<metadata name="Application">OrcaSlicer 2.1</metadata>
        \\<resources><basematerials id="1"><base name="r" displaycolor="#FF0000FF"/><base name="g" displaycolor="#00FF00"/></basematerials>
        \\<object id="2" type="model" pid="1" pindex="1"><mesh><vertices>
        \\<vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/></vertices>
        \\<triangles><triangle v1="0" v2="1" v3="2"/><triangle v1="0" v2="2" v3="1" pid="1" p1="0"/></triangles></mesh></object>
        \\<object id="3" type="model"><components><component objectid="7" p:path="/3D/Objects/part.model" transform="1 0 0 0 1 0 0 0 1 0 0 5"/></components></object>
        \\</resources><build><item objectid="2" transform="2 0 0 0 2 0 0 0 2 100 0 0"/><item objectid="3"/></build></model>
    ;
    const part =
        \\<model unit="millimeter"><resources><object id="7"><mesh><vertices><vertex x="1" y="1" z="1"/><vertex x="2" y="1" z="1"/><vertex x="1" y="2" z="1"/></vertices>
        \\<triangles><triangle v1="0" v2="1" v3="2"/><triangle v1="0" v2="1" v3="9"/></triangles></mesh></object></resources></model>
    ;
    var fake: Fake = .{ .files = &.{ .{ "3D/3dmodel.model", root }, .{ "3D/Objects/part.model", part } } };
    const p = try parse(arena.allocator(), .{ .ctx = &fake, .read = Fake.read });
    try t.expectEqualStrings("3MF", p.format);
    try t.expectEqualStrings("OrcaSlicer 2.1", p.generator);
    try t.expectEqualStrings("mm", p.unit);
    try t.expectEqual(@as(usize, 3), p.triangles.items.len);
    try t.expectEqual(@as(u32, 2), p.object_count);
    try t.expectEqual([3]f32{ 120, 0, 0 }, p.triangles.items[0].b);
    try t.expectEqual([3]f32{ 0, 1, 0 }, p.triangles.items[0].color);
    try t.expectEqual([3]f32{ 1, 0, 0 }, p.triangles.items[1].color);
    try t.expectEqual([3]f32{ 1, 1, 6 }, p.triangles.items[2].a);
}
