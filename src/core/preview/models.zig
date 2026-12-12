//! Loading 3D models from files or bytes: STL, OBJ (+ its .mtl), glTF
//! (+ its .bin) and GLB, and 3MF packages (with their thumbnail).
const std = @import("std");
const types = @import("types.zig");
const kinds = @import("kinds.zig");
const model = @import("model/model.zig");
const stl = @import("model/stl.zig");
const obj = @import("model/obj.zig");
const gltf = @import("model/gltf.zig");
const threemf = @import("model/threemf.zig");
const package = @import("package.zig");
const archive = @import("../archive/archive.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const max_model_file = 512 << 20;

/// Files beside the model (materials, buffers), by relative name.
const Siblings = struct {
    io: Io,
    dir: []const u8,

    fn read(ctx: ?*anyopaque, arena: Allocator, name: []const u8) ?[]const u8 {
        const s: *Siblings = @ptrCast(@alignCast(ctx.?));
        if (name.len == 0 or std.mem.find(u8, name, "..") != null or std.fs.path.isAbsolute(name)) return null;
        const full = std.fs.path.join(arena, &.{ s.dir, name }) catch return null;
        return Io.Dir.cwd().readFileAlloc(s.io, full, arena, .limited(max_model_file)) catch null;
    }
};

/// The model in the file at `path` (extension `ext`), in `arena`.
pub fn load(arena: Allocator, gpa: Allocator, io: Io, path: []const u8, ext: []const u8) !types.Model {
    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const pa = parse_arena.allocator();
    var parsed: model.Parsed = undefined;
    if (std.mem.eql(u8, ext, "3mf")) {
        var arch = archive.Archives.init(gpa, io);
        defer arch.deinit();
        var pkg: package.Package = .{ .archives = &arch, .path = path };
        parsed = try threemf.parse(pa, pkg.parts());
        const entries = package.listAll(pa, &arch, path, null) catch &.{};
        parsed.thumbnail_png = package.thumbnail(arena, &arch, path, entries) catch "";
    } else {
        const data = try Io.Dir.cwd().readFileAlloc(io, path, pa, .limited(max_model_file));
        var sib: Siblings = .{ .io = io, .dir = kinds.dirname(path) };
        parsed = try parseBytes(pa, data, ext, &sib);
    }
    return finish(arena, gpa, &parsed);
}

/// A model from bytes (an archive entry): no sibling files.
pub fn fromBytes(arena: Allocator, gpa: Allocator, data: []const u8, ext: []const u8) !types.Model {
    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    var parsed = try parseBytes(parse_arena.allocator(), data, ext, null);
    return finish(arena, gpa, &parsed);
}

fn parseBytes(pa: Allocator, data: []const u8, ext: []const u8, sib: ?*Siblings) !model.Parsed {
    if (std.mem.eql(u8, ext, "stl")) return stl.parse(pa, data);
    if (std.mem.eql(u8, ext, "obj")) return obj.parse(pa, data, if (sib) |s| .{ .ctx = s, .read = Siblings.read } else .{});
    if (std.mem.eql(u8, ext, "glb") or std.mem.eql(u8, ext, "gltf")) return gltf.parse(pa, data, if (sib) |s| .{ .ctx = s, .read = Siblings.read } else .{});
    return error.UnsupportedModel;
}

/// Finalizes into `arena` (strings copied out of the parse arena).
fn finish(arena: Allocator, gpa: Allocator, parsed: *model.Parsed) !types.Model {
    var m = try model.finalize(arena, gpa, parsed);
    m.format = try arena.dupe(u8, m.format);
    m.unit = try arena.dupe(u8, m.unit);
    m.generator = try arena.dupe(u8, m.generator);
    return m;
}
