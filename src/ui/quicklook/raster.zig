//! The 3D viewer's picture, drawn on the CPU: flat-shaded triangles with a
//! depth buffer (or their edges, as a wireframe) and the build plate's
//! grid, through a perspective camera orbiting the model's center. The
//! pixels are premultiplied BGRA, as the image atlas takes them.
const std = @import("std");
const preview = @import("../../core/preview/preview.zig");

const Allocator = std.mem.Allocator;
const V3 = [3]f32;

pub const Camera = struct {
    /// About the vertical axis, and above the horizon, in radians.
    yaw: f32 = 0.785,
    pitch: f32 = 0.55,
    /// Zoom: 1 frames the model's bounding sphere.
    zoom: f32 = 1,
    /// Panning, in fractions of the model's radius (screen right, up).
    pan: [2]f32 = .{ 0, 0 },

    pub const Preset = enum { iso, front, top, right };

    pub fn preset(p: Preset) Camera {
        return switch (p) {
            .iso => .{},
            .front => .{ .yaw = 0, .pitch = 0.05 },
            .top => .{ .yaw = 0, .pitch = std.math.pi / 2.0 - 0.001 },
            .right => .{ .yaw = std.math.pi / 2.0, .pitch = 0.05 },
        };
    }

    pub fn orbit(cam: *Camera, dx: f32, dy: f32) void {
        cam.yaw -= dx * 0.01;
        cam.pitch = std.math.clamp(cam.pitch + dy * 0.01, -std.math.pi / 2.0 + 0.001, std.math.pi / 2.0 - 0.001);
    }

    /// Moves the view by `dx`, `dy` pixels of a `side`-pixel-wide view.
    pub fn panBy(cam: *Camera, dx: f32, dy: f32, side: f32) void {
        const k = 2.4 / @max(side, 1) / cam.zoom;
        cam.pan[0] -= dx * k;
        cam.pan[1] += dy * k;
    }

    pub fn zoomBy(cam: *Camera, factor: f32) void {
        cam.zoom = std.math.clamp(cam.zoom * factor, 0.2, 20);
    }
};

pub const Look = struct {
    /// Colours as RGBA 0..255: the background (opaque), the grid's lines.
    background: [4]u8,
    grid_color: [4]u8,
    wireframe: bool = false,
    grid: bool = true,
};

/// Draws `model` into `out` (`w`×`h`×4, premultiplied BGRA).
pub fn render(gpa: Allocator, model: *const preview.Model, cam: Camera, look: Look, w: u32, h: u32, out: []u8) !void {
    std.debug.assert(out.len == @as(usize, w) * h * 4);
    const depth = try gpa.alloc(f32, @as(usize, w) * h);
    defer gpa.free(depth);
    @memset(depth, std.math.inf(f32));
    var i: usize = 0;
    while (i < out.len) : (i += 4) {
        out[i] = look.background[2];
        out[i + 1] = look.background[1];
        out[i + 2] = look.background[0];
        out[i + 3] = 255;
    }
    var r: Raster = .{ .out = out, .depth = depth, .w = w, .h = h, .view = .init(cam, @floatCast(model.radius), w, h) };
    if (look.grid) r.grid(@floatCast(model.radius), @floatCast(-model.height_yup / 2), look.grid_color);
    for (model.triangles) |t| r.triangle(t, look.wireframe);
}

const View = struct {
    /// Rows of the rotation (world to camera).
    right: V3,
    up: V3,
    fwd: V3,
    target: V3,
    distance: f32,
    focal: f32,
    cx: f32,
    cy: f32,
    near: f32,

    fn init(cam: Camera, radius: f32, w: u32, h: u32) View {
        const cy_ = @cos(cam.yaw);
        const sy = @sin(cam.yaw);
        const cp = @cos(cam.pitch);
        const sp = @sin(cam.pitch);
        // The camera sits along `back` from the target, looking at it.
        const back: V3 = .{ sy * cp, sp, cy_ * cp };
        const right: V3 = .{ cy_, 0, -sy };
        const up = cross(back, right);
        const fov: f32 = 35.0 * std.math.pi / 180.0;
        const distance = radius / @sin(fov / 2) / cam.zoom;
        const side: f32 = @floatFromInt(@min(w, h));
        const target = add(scale(right, cam.pan[0] * radius), scale(up, cam.pan[1] * radius));
        return .{
            .right = right,
            .up = up,
            .fwd = back,
            .target = target,
            .distance = distance,
            .focal = side / 2 / @tan(fov / 2) * 0.92,
            .cx = @as(f32, @floatFromInt(w)) / 2,
            .cy = @as(f32, @floatFromInt(h)) / 2,
            .near = @max(distance * 0.01, 1e-4),
        };
    }

    /// Camera space: x right, y up, z the distance in front of the eye.
    fn toCamera(v: View, p: V3) V3 {
        const d = sub(p, v.target);
        return .{ dot(d, v.right), dot(d, v.up), v.distance - dot(d, v.fwd) };
    }

    fn project(v: View, q: V3) [3]f32 {
        return .{ v.cx + v.focal * q[0] / q[2], v.cy - v.focal * q[1] / q[2], q[2] };
    }
};

const Raster = struct {
    out: []u8,
    depth: []f32,
    w: u32,
    h: u32,
    view: View,

    fn triangle(r: *Raster, t: preview.Triangle, wire: bool) void {
        const a = r.view.toCamera(t.a);
        const b = r.view.toCamera(t.b);
        const c = r.view.toCamera(t.c);
        if (a[2] < r.view.near or b[2] < r.view.near or c[2] < r.view.near) return;
        // Flat shading, lit from over the viewer's left shoulder, both sides.
        const n = normalize(cross(sub(b, a), sub(c, a)));
        const light = comptime normalize(.{ -0.35, 0.55, 0.76 });
        const lit = 0.32 + 0.68 * @abs(dot(n, light));
        const rgb: [3]u8 = .{ shade(t.rgb[0], lit), shade(t.rgb[1], lit), shade(t.rgb[2], lit) };
        const pa = r.view.project(a);
        const pb = r.view.project(b);
        const pc = r.view.project(c);
        if (wire) {
            r.line(pa, pb, rgb, 255);
            r.line(pb, pc, rgb, 255);
            r.line(pc, pa, rgb, 255);
            return;
        }
        r.fill(pa, pb, pc, rgb);
    }

    fn fill(r: *Raster, a: [3]f32, b: [3]f32, c: [3]f32, rgb: [3]u8) void {
        const area = edge(a, b, c);
        if (@abs(area) < 1e-9) return;
        const fw: f32 = @floatFromInt(r.w);
        const fh: f32 = @floatFromInt(r.h);
        const x0 = @max(0, @floor(@min(a[0], b[0], c[0])));
        const x1 = @min(fw - 1, @ceil(@max(a[0], b[0], c[0])));
        const y0 = @max(0, @floor(@min(a[1], b[1], c[1])));
        const y1 = @min(fh - 1, @ceil(@max(a[1], b[1], c[1])));
        if (x0 > x1 or y0 > y1) return;
        const inv = 1 / area;
        var y = y0;
        while (y <= y1) : (y += 1) {
            var x = x0;
            const row: usize = @as(usize, @intFromFloat(y)) * r.w;
            while (x <= x1) : (x += 1) {
                const p: [3]f32 = .{ x + 0.5, y + 0.5, 0 };
                const w0 = edge(b, c, p) * inv;
                const w1 = edge(c, a, p) * inv;
                const w2 = 1 - w0 - w1;
                if (w0 < 0 or w1 < 0 or w2 < 0) continue;
                const z = w0 * a[2] + w1 * b[2] + w2 * c[2];
                const i = row + @as(usize, @intFromFloat(x));
                if (z >= r.depth[i]) continue;
                r.depth[i] = z;
                r.put(i, rgb, 255);
            }
        }
    }

    /// A line between projected points, depth tested with a small bias.
    fn line(r: *Raster, a: [3]f32, b: [3]f32, rgb: [3]u8, alpha: u8) void {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const steps = @min(@max(@abs(dx), @abs(dy)), 8192);
        const n: usize = @intFromFloat(@ceil(steps) + 1);
        const fw: f32 = @floatFromInt(r.w);
        const fh: f32 = @floatFromInt(r.h);
        for (0..n) |k| {
            const t = if (n == 1) 0 else @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(n - 1));
            const x = a[0] + dx * t;
            const y = a[1] + dy * t;
            if (x < 0 or y < 0 or x >= fw or y >= fh) continue;
            const z = (a[2] + (b[2] - a[2]) * t) * 0.999;
            const i = @as(usize, @intFromFloat(y)) * r.w + @as(usize, @intFromFloat(x));
            if (z > r.depth[i]) continue;
            if (alpha == 255) r.depth[i] = z;
            r.put(i, rgb, alpha);
        }
    }

    fn put(r: *Raster, i: usize, rgb: [3]u8, alpha: u8) void {
        const o = r.out[i * 4 ..][0..4];
        const al: u32 = alpha;
        o[0] = @intCast((@as(u32, rgb[2]) * al + @as(u32, o[0]) * (255 - al)) / 255);
        o[1] = @intCast((@as(u32, rgb[1]) * al + @as(u32, o[1]) * (255 - al)) / 255);
        o[2] = @intCast((@as(u32, rgb[0]) * al + @as(u32, o[2]) * (255 - al)) / 255);
        o[3] = 255;
    }

    /// The build plate: lines on the plane under the model, out to 1.6
    /// radii, at a round spacing; the centre lines stronger.
    fn grid(r: *Raster, radius: f32, y: f32, color: [4]u8) void {
        const reach = radius * 1.6;
        const step = niceStep(reach / 6);
        const count: i32 = @intFromFloat(@ceil(reach / step));
        const ext = @as(f32, @floatFromInt(count)) * step;
        const rgb: [3]u8 = .{ color[0], color[1], color[2] };
        var k: i32 = -count;
        while (k <= count) : (k += 1) {
            const at = @as(f32, @floatFromInt(k)) * step;
            const alpha: u8 = if (k == 0) @min(255, @as(u16, color[3]) * 2) else color[3];
            r.segment(.{ at, y, -ext }, .{ at, y, ext }, rgb, alpha);
            r.segment(.{ -ext, y, at }, .{ ext, y, at }, rgb, alpha);
        }
    }

    /// A world-space segment, clipped at the near plane.
    fn segment(r: *Raster, p: V3, q: V3, rgb: [3]u8, alpha: u8) void {
        var a = r.view.toCamera(p);
        var b = r.view.toCamera(q);
        const near = r.view.near;
        if (a[2] < near and b[2] < near) return;
        if (a[2] < near) a = lerp(a, b, (near - a[2]) / (b[2] - a[2]));
        if (b[2] < near) b = lerp(b, a, (near - b[2]) / (a[2] - b[2]));
        r.line(r.view.project(a), r.view.project(b), rgb, alpha);
    }
};

fn niceStep(raw: f32) f32 {
    const e = std.math.pow(f32, 10, @floor(std.math.log10(@max(raw, 1e-6))));
    const m = raw / e;
    return e * (if (m < 1.5) @as(f32, 1) else if (m < 3.5) @as(f32, 2) else if (m < 7.5) @as(f32, 5) else @as(f32, 10));
}

fn shade(v: u8, k: f32) u8 {
    return @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(v)) * k, 0, 255));
}

fn edge(a: [3]f32, b: [3]f32, p: [3]f32) f32 {
    return (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]);
}

fn add(a: V3, b: V3) V3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
fn sub(a: V3, b: V3) V3 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
fn scale(a: V3, k: f32) V3 {
    return .{ a[0] * k, a[1] * k, a[2] * k };
}
fn dot(a: V3, b: V3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
fn cross(a: V3, b: V3) V3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn normalize(a: V3) V3 {
    const l = @sqrt(dot(a, a));
    return if (l > 0) scale(a, 1 / l) else a;
}
fn lerp(a: V3, b: V3, t: f32) V3 {
    return add(a, scale(sub(b, a), t));
}

fn testModel(tris: []const preview.Triangle) preview.Model {
    return .{ .format = "stl", .triangle_count = @intCast(tris.len), .vertex_count = 0, .object_count = 1, .size = .{ 2, 2, 2 }, .height_yup = 2, .unit = "", .generator = "", .decimated = false, .triangles = tris, .radius = 1.732 };
}

test "a square facing the camera covers the middle, the background stays" {
    const t = std.testing;
    const red: [3]u8 = .{ 200, 0, 0 };
    const tris = [_]preview.Triangle{
        .{ .a = .{ -1, -1, 0 }, .b = .{ 1, -1, 0 }, .c = .{ 1, 1, 0 }, .rgb = red },
        .{ .a = .{ -1, -1, 0 }, .b = .{ 1, 1, 0 }, .c = .{ -1, 1, 0 }, .rgb = red },
    };
    const m = testModel(&tris);
    const out = try t.allocator.alloc(u8, 64 * 64 * 4);
    defer t.allocator.free(out);
    const look: Look = .{ .background = .{ 10, 20, 30, 255 }, .grid_color = .{ 0, 0, 0, 0 }, .grid = false };
    try render(t.allocator, &m, Camera.preset(.front), look, 64, 64, out);
    const mid = (32 * 64 + 32) * 4;
    try t.expect(out[mid + 2] > 100 and out[mid + 1] < 10); // red, as BGRA
    try t.expectEqualSlices(u8, &.{ 30, 20, 10, 255 }, out[0..4]);
    // Edges only: the middle shows the background.
    try render(t.allocator, &m, Camera.preset(.front), .{ .background = look.background, .grid_color = look.grid_color, .grid = false, .wireframe = true }, 64, 64, out);
    try t.expectEqualSlices(u8, &.{ 30, 20, 10, 255 }, out[(20 * 64 + 40) * 4 ..][0..4]);
    // From behind the plane is still drawn (both sides lit).
    var back = Camera.preset(.front);
    back.yaw = std.math.pi;
    try render(t.allocator, &m, back, look, 64, 64, out);
    try t.expect(out[mid + 2] > 50);
}

test "the nearer triangle wins; the grid shows from above" {
    const t = std.testing;
    const tris = [_]preview.Triangle{
        .{ .a = .{ -1, -1, -0.5 }, .b = .{ 1, -1, -0.5 }, .c = .{ 0, 1, -0.5 }, .rgb = .{ 0, 0, 255 } },
        .{ .a = .{ -1, -1, 0.5 }, .b = .{ 1, -1, 0.5 }, .c = .{ 0, 1, 0.5 }, .rgb = .{ 0, 255, 0 } },
    };
    const m = testModel(&tris);
    const out = try t.allocator.alloc(u8, 48 * 48 * 4);
    defer t.allocator.free(out);
    try render(t.allocator, &m, Camera.preset(.front), .{ .background = .{ 0, 0, 0, 255 }, .grid_color = .{ 255, 255, 255, 80 }, .grid = false }, 48, 48, out);
    const mid = (26 * 48 + 24) * 4;
    try t.expect(out[mid + 1] > 100 and out[mid] < 10);
    var top = Camera.preset(.top);
    top.zoom = 0.5;
    try render(t.allocator, &m, top, .{ .background = .{ 0, 0, 0, 255 }, .grid_color = .{ 255, 255, 255, 80 } }, 48, 48, out);
    var lit: usize = 0;
    var i: usize = 0;
    while (i < out.len) : (i += 4) {
        if (out[i] > 0 and out[i] == out[i + 1] and out[i + 1] == out[i + 2]) lit += 1;
    }
    try t.expect(lit > 48);
}

test "camera moves stay in range" {
    var cam: Camera = .{};
    cam.orbit(0, 10_000);
    try std.testing.expect(cam.pitch < std.math.pi / 2.0);
    cam.zoomBy(1000);
    try std.testing.expectEqual(@as(f32, 20), cam.zoom);
    cam.panBy(
        100,
        0,
        100,
    );
    try std.testing.expect(cam.pan[0] < 0);
    try std.testing.expectEqual(@as(f32, 1), niceStep(1.2));
    try std.testing.expectEqual(@as(f32, 0.5), niceStep(0.6));
}
