//! A baseline JPEG decoder (Huffman, 8-bit, any sampling, restart
//! intervals; grey, YCbCr, Adobe CMYK). Progressive and arithmetic files
//! return error.UnsupportedImage: Windows decodes those with WIC. Out:
//! straight RGBA, as stored (orientation applied by the caller).
const std = @import("std");
const Bitmap = @import("bitmap.zig").Bitmap;

const Allocator = std.mem.Allocator;

pub fn isJpeg(b: []const u8) bool {
    return b.len > 3 and b[0] == 0xFF and b[1] == 0xD8 and b[2] == 0xFF;
}

const Huff = struct {
    maxcode: [18]i32 = @splat(-1),
    valptr: [17]i32 = @splat(0),
    mincode: [17]i32 = @splat(0),
    vals: [256]u8 = @splat(0),
    set: bool = false,

    fn build(h: *Huff, counts: []const u8, symbols: []const u8) void {
        var code: i32 = 0;
        var k: i32 = 0;
        for (1..17) |l| {
            const n: i32 = counts[l - 1];
            h.valptr[l] = k;
            h.mincode[l] = code;
            code += n;
            k += n;
            h.maxcode[l] = if (n > 0) code - 1 else -1;
            code <<= 1;
        }
        h.maxcode[17] = std.math.maxInt(i32);
        @memcpy(h.vals[0..symbols.len], symbols);
        h.set = true;
    }
};

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    tq: u8,
    td: u8 = 0,
    ta: u8 = 0,
    pred: i32 = 0,
    plane: []u8 = &.{},
    stride: usize = 0,
};

const Bits = struct {
    data: []const u8,
    pos: usize,
    acc: u32 = 0,
    n: u6 = 0,
    marker_hit: bool = false,

    fn fill(b: *Bits) void {
        while (b.n <= 24) {
            var byte: u8 = 0;
            if (!b.marker_hit and b.pos < b.data.len) {
                byte = b.data[b.pos];
                if (byte == 0xFF) {
                    const nx = if (b.pos + 1 < b.data.len) b.data[b.pos + 1] else 0;
                    if (nx == 0) {
                        b.pos += 2;
                    } else {
                        b.marker_hit = true;
                        byte = 0;
                    }
                } else b.pos += 1;
            }
            b.acc |= @as(u32, byte) << @intCast(24 - b.n);
            b.n += 8;
        }
    }

    fn bit(b: *Bits) u32 {
        if (b.n == 0) b.fill();
        const v = b.acc >> 31;
        b.acc <<= 1;
        b.n -= 1;
        return v;
    }

    fn get(b: *Bits, count: u5) u32 {
        if (count == 0) return 0;
        if (b.n < count) b.fill();
        const v = b.acc >> @intCast(@as(u6, 32) - count);
        b.acc <<= count;
        b.n -= count;
        return v;
    }

    fn decode(b: *Bits, h: *const Huff) !u8 {
        var code: i32 = 0;
        for (1..17) |l| {
            code = (code << 1) | @as(i32, @intCast(b.bit()));
            if (code <= h.maxcode[l]) return h.vals[@intCast(h.valptr[l] + code - h.mincode[l])];
        }
        return error.InvalidImage;
    }

    /// Skips to after the next RSTn marker.
    fn restart(b: *Bits) void {
        b.acc = 0;
        b.n = 0;
        b.marker_hit = false;
        while (b.pos + 1 < b.data.len) : (b.pos += 1) {
            if (b.data[b.pos] == 0xFF and b.data[b.pos + 1] >= 0xD0 and b.data[b.pos + 1] <= 0xD7) {
                b.pos += 2;
                return;
            }
        }
    }
};

fn extend(v: u32, s: u5) i32 {
    if (s == 0) return 0;
    const vi: i32 = @intCast(v);
    return if (vi < (@as(i32, 1) << (s - 1))) vi - (@as(i32, 1) << s) + 1 else vi;
}

const zigzag = [64]u8{ 0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63 };

const Decoder = struct {
    q: [4][64]u16 = @splat(@splat(1)),
    dc: [4]Huff = @splat(.{}),
    ac: [4]Huff = @splat(.{}),
    comps: [4]Component = undefined,
    ncomp: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    hmax: u8 = 1,
    vmax: u8 = 1,
    restart: u16 = 0,
    adobe: bool = false,
    transform: u8 = 1,
};

pub fn decode(gpa: Allocator, b: []const u8) !Bitmap {
    if (!isJpeg(b)) return error.InvalidImage;
    const d = try gpa.create(Decoder);
    defer gpa.destroy(d);
    d.* = .{};
    defer for (d.comps[0..d.ncomp]) |c| if (c.plane.len > 0) gpa.free(c.plane);
    var pos: usize = 2;
    while (pos + 4 <= b.len) {
        if (b[pos] != 0xFF) return error.InvalidImage;
        const m = b[pos + 1];
        if (m == 0xFF) {
            pos += 1;
            continue;
        }
        if (m == 0xD9) break;
        const len = std.mem.readInt(u16, b[pos + 2 ..][0..2], .big);
        const seg = b[pos + 4 .. @min(b.len, pos + 2 + len)];
        pos += 2 + len;
        switch (m) {
            0xDB => try dqt(d, seg),
            0xC4 => try dht(d, seg),
            0xDD => if (seg.len >= 2) {
                d.restart = std.mem.readInt(u16, seg[0..2], .big);
            },
            0xEE => if (seg.len >= 12 and std.mem.startsWith(u8, seg, "Adobe")) {
                d.adobe = true;
                d.transform = seg[11];
            },
            0xC0, 0xC1 => try sof(gpa, d, seg),
            0xC2, 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.UnsupportedImage,
            0xDA => {
                pos = try scan(d, seg, b, pos);
                return toRgba(gpa, d);
            },
            else => {},
        }
    }
    return error.InvalidImage;
}

fn dqt(d: *Decoder, seg: []const u8) !void {
    var i: usize = 0;
    while (i < seg.len) {
        const pq = seg[i] >> 4;
        const tq = seg[i] & 3;
        i += 1;
        for (0..64) |k| {
            if (pq == 0) {
                if (i >= seg.len) return error.InvalidImage;
                d.q[tq][zigzag[k]] = seg[i];
                i += 1;
            } else {
                if (i + 1 >= seg.len) return error.InvalidImage;
                d.q[tq][zigzag[k]] = std.mem.readInt(u16, seg[i..][0..2], .big);
                i += 2;
            }
        }
    }
}

fn dht(d: *Decoder, seg: []const u8) !void {
    var i: usize = 0;
    while (i + 17 <= seg.len) {
        const class = seg[i] >> 4;
        const id = seg[i] & 3;
        const counts = seg[i + 1 .. i + 17];
        var total: usize = 0;
        for (counts) |c| total += c;
        if (i + 17 + total > seg.len or total > 256) return error.InvalidImage;
        const h = if (class == 0) &d.dc[id] else &d.ac[id];
        h.build(counts, seg[i + 17 .. i + 17 + total]);
        i += 17 + total;
    }
}

fn sof(gpa: Allocator, d: *Decoder, seg: []const u8) !void {
    if (seg.len < 6 or seg[0] != 8) return error.UnsupportedImage;
    d.height = std.mem.readInt(u16, seg[1..3], .big);
    d.width = std.mem.readInt(u16, seg[3..5], .big);
    d.ncomp = seg[5];
    if (d.width == 0 or d.height == 0) return error.InvalidImage;
    if (@as(u64, d.width) * d.height > @import("bitmap.zig").max_pixels) return error.ImageTooLarge;
    if (d.ncomp != 1 and d.ncomp != 3 and d.ncomp != 4) return error.UnsupportedImage;
    if (seg.len < 6 + d.ncomp * 3) return error.InvalidImage;
    for (0..d.ncomp) |i| {
        const c = seg[6 + i * 3 ..];
        d.comps[i] = .{ .id = c[0], .h = @max(1, c[1] >> 4), .v = @max(1, c[1] & 15), .tq = c[2] & 3 };
        d.hmax = @max(d.hmax, d.comps[i].h);
        d.vmax = @max(d.vmax, d.comps[i].v);
    }
    const mcux = (d.width + 8 * @as(u32, d.hmax) - 1) / (8 * @as(u32, d.hmax));
    const mcuy = (d.height + 8 * @as(u32, d.vmax) - 1) / (8 * @as(u32, d.vmax));
    for (d.comps[0..d.ncomp]) |*c| {
        c.stride = @as(usize, mcux) * c.h * 8;
        c.plane = try gpa.alloc(u8, c.stride * @as(usize, mcuy) * c.v * 8);
        @memset(c.plane, 0);
    }
}

fn scan(d: *Decoder, seg: []const u8, b: []const u8, data_at: usize) !usize {
    if (d.ncomp == 0 or seg.len < 1) return error.InvalidImage;
    const ns = seg[0];
    var order: [4]*Component = undefined;
    for (0..ns) |i| {
        const id = seg[1 + i * 2];
        const sel = seg[2 + i * 2];
        const c = for (d.comps[0..d.ncomp]) |*c| {
            if (c.id == id) break c;
        } else return error.InvalidImage;
        c.td = sel >> 4;
        c.ta = sel & 15;
        order[i] = c;
    }
    var bits: Bits = .{ .data = b, .pos = data_at };
    const mcux = (d.width + 8 * @as(u32, d.hmax) - 1) / (8 * @as(u32, d.hmax));
    const mcuy = (d.height + 8 * @as(u32, d.vmax) - 1) / (8 * @as(u32, d.vmax));
    var block: [64]i32 = undefined;
    var count: u32 = 0;
    // A single-component scan of a subsampled image is not interleaved.
    if (ns == 1 and d.ncomp > 1) {
        const c = order[0];
        const bw = (d.width * c.h + 8 * @as(u32, d.hmax) - 1) / (8 * @as(u32, d.hmax));
        const bh = (d.height * c.v + 8 * @as(u32, d.vmax) - 1) / (8 * @as(u32, d.vmax));
        for (0..bh) |by| for (0..bw) |bx| {
            try restartCheck(d, &bits, &count);
            try decodeBlock(d, &bits, c, &block);
            store(c, &block, bx * 8, by * 8);
        };
        return bits.pos;
    }
    for (0..mcuy) |my| for (0..mcux) |mx| {
        try restartCheck(d, &bits, &count);
        for (order[0..ns]) |c| {
            for (0..c.v) |v| for (0..c.h) |h| {
                try decodeBlock(d, &bits, c, &block);
                store(c, &block, (mx * c.h + h) * 8, (my * c.v + v) * 8);
            };
        }
    };
    return bits.pos;
}

fn restartCheck(d: *Decoder, bits: *Bits, count: *u32) !void {
    if (d.restart != 0 and count.* > 0 and count.* % d.restart == 0) {
        bits.restart();
        for (d.comps[0..d.ncomp]) |*c| c.pred = 0;
    }
    count.* += 1;
}

fn decodeBlock(d: *Decoder, bits: *Bits, c: *Component, out: *[64]i32) !void {
    const dc = &d.dc[c.td];
    const ac = &d.ac[c.ta];
    if (!dc.set or !ac.set) return error.InvalidImage;
    var coef: [64]i32 = @splat(0);
    const s: u5 = @intCast(@min(16, try bits.decode(dc)));
    c.pred += extend(bits.get(s), s);
    const q = &d.q[c.tq];
    coef[0] = c.pred * q[0];
    var k: usize = 1;
    while (k < 64) {
        const rs = try bits.decode(ac);
        const r = rs >> 4;
        const sz: u5 = @intCast(rs & 15);
        if (sz == 0) {
            if (r == 15) {
                k += 16;
                continue;
            }
            break;
        }
        k += r;
        if (k > 63) break;
        coef[zigzag[k]] = extend(bits.get(sz), sz) * q[zigzag[k]];
        k += 1;
    }
    idct(&coef, out);
}

/// A separable float IDCT with level shift and clamping.
fn idct(in: *const [64]i32, out: *[64]i32) void {
    const tbl = comptime blk: {
        @setEvalBranchQuota(20000);
        var m: [8][8]f32 = undefined;
        for (0..8) |x| for (0..8) |u| {
            const cu: f32 = if (u == 0) 1.0 / @sqrt(2.0) else 1.0;
            m[x][u] = cu * @cos(@as(f32, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0) / 2.0;
        };
        break :blk m;
    };
    var tmp: [64]f32 = undefined;
    for (0..8) |y| for (0..8) |x| {
        var s: f32 = 0;
        for (0..8) |u| s += tbl[x][u] * @as(f32, @floatFromInt(in[y * 8 + u]));
        tmp[y * 8 + x] = s;
    };
    for (0..8) |x| for (0..8) |y| {
        var s: f32 = 0;
        for (0..8) |v| s += tbl[y][v] * tmp[v * 8 + x];
        out[y * 8 + x] = @intFromFloat(std.math.clamp(@round(s + 128), 0, 255));
    };
}

fn store(c: *Component, block: *const [64]i32, x0: usize, y0: usize) void {
    const rows = c.plane.len / c.stride;
    for (0..8) |y| {
        if (y0 + y >= rows) break;
        for (0..8) |x| {
            if (x0 + x >= c.stride) break;
            c.plane[(y0 + y) * c.stride + x0 + x] = @intCast(block[y * 8 + x]);
        }
    }
}

/// A component's value at a pixel; subsampled ones interpolated between
/// their samples' centres (as libjpeg's fancy upsampling).
fn sample(d: *const Decoder, c: *const Component, x: usize, y: usize) i32 {
    if (c.h == d.hmax and c.v == d.vmax) return c.plane[y * c.stride + x];
    const rows = c.plane.len / c.stride;
    const fx = @max(0, (@as(f32, @floatFromInt(x)) + 0.5) * @as(f32, @floatFromInt(c.h)) / @as(f32, @floatFromInt(d.hmax)) - 0.5);
    const fy = @max(0, (@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(c.v)) / @as(f32, @floatFromInt(d.vmax)) - 0.5);
    const x0: usize = @intFromFloat(fx);
    const y0: usize = @intFromFloat(fy);
    const x1 = @min(x0 + 1, c.stride - 1);
    const y1 = @min(y0 + 1, rows - 1);
    const ax = fx - @as(f32, @floatFromInt(x0));
    const ay = fy - @as(f32, @floatFromInt(y0));
    const p = c.plane;
    const top = @as(f32, @floatFromInt(p[y0 * c.stride + x0])) * (1 - ax) + @as(f32, @floatFromInt(p[y0 * c.stride + x1])) * ax;
    const bot = @as(f32, @floatFromInt(p[y1 * c.stride + x0])) * (1 - ax) + @as(f32, @floatFromInt(p[y1 * c.stride + x1])) * ax;
    return @intFromFloat(@round(top * (1 - ay) + bot * ay));
}

fn clamp8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

fn toRgba(gpa: Allocator, d: *const Decoder) !Bitmap {
    var out = try Bitmap.init(gpa, d.width, d.height);
    for (0..d.height) |y| for (0..d.width) |x| {
        const px: [4]u8 = switch (d.ncomp) {
            1 => blk: {
                const g: u8 = @intCast(sample(d, &d.comps[0], x, y));
                break :blk .{ g, g, g, 255 };
            },
            3 => blk: {
                const yy: f32 = @floatFromInt(sample(d, &d.comps[0], x, y));
                const cb: f32 = @as(f32, @floatFromInt(sample(d, &d.comps[1], x, y))) - 128;
                const cr: f32 = @as(f32, @floatFromInt(sample(d, &d.comps[2], x, y))) - 128;
                if (d.adobe and d.transform == 0) break :blk .{ clamp8(yy), clamp8(cb + 128), clamp8(cr + 128), 255 };
                break :blk .{ clamp8(yy + 1.402 * cr), clamp8(yy - 0.344136 * cb - 0.714136 * cr), clamp8(yy + 1.772 * cb), 255 };
            },
            else => blk: {
                var v: [4]f32 = undefined;
                for (0..4) |i| v[i] = @floatFromInt(sample(d, &d.comps[i], x, y));
                if (d.transform == 2) { // YCCK
                    const cb = v[1] - 128;
                    const cr = v[2] - 128;
                    const r = v[0] + 1.402 * cr;
                    const g = v[0] - 0.344136 * cb - 0.714136 * cr;
                    const bb = v[0] + 1.772 * cb;
                    v[0] = 255 - r;
                    v[1] = 255 - g;
                    v[2] = 255 - bb;
                }
                // Adobe stores CMYK inverted.
                const k = v[3] / 255;
                break :blk .{ clamp8(v[0] * k), clamp8(v[1] * k), clamp8(v[2] * k), 255 };
            },
        };
        out.set(x, y, px);
    };
    return out;
}

const t = std.testing;

/// 16x8, 4:2:0, quality 90, made with Pillow: left half red, right half blue.
const fixture = @embedFile("testdata/rb.jpg");

test "a baseline 4:2:0 JPEG" {
    const b = try decode(t.allocator, fixture);
    defer b.deinit(t.allocator);
    try t.expectEqual(@as(u32, 16), b.width);
    try t.expectEqual(@as(u32, 8), b.height);
    const l = b.get(2, 4);
    const r = b.get(13, 4);
    try t.expect(l[0] > 200 and l[2] < 60);
    try t.expect(r[2] > 200 and r[0] < 60);
}

test "progressive JPEGs are left to the system" {
    try t.expectError(error.UnsupportedImage, decode(t.allocator, "\xFF\xD8\xFF\xC2\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00\xFF\xD9"));
}
