//! GIF: the first frame (LZW, global or local colour table, interlaced
//! rows, the graphic control block's transparent index) on its logical
//! screen. Out: straight RGBA.
const std = @import("std");
const Bitmap = @import("bitmap.zig").Bitmap;

const Allocator = std.mem.Allocator;

pub fn isGif(b: []const u8) bool {
    return std.mem.startsWith(u8, b, "GIF87a") or std.mem.startsWith(u8, b, "GIF89a");
}

pub fn decode(gpa: Allocator, b: []const u8) !Bitmap {
    if (!isGif(b) or b.len < 13) return error.InvalidImage;
    const sw = std.mem.readInt(u16, b[6..8], .little);
    const sh = std.mem.readInt(u16, b[8..10], .little);
    const flags = b[10];
    var pos: usize = 13;
    var global: []const u8 = &.{};
    if (flags & 0x80 != 0) {
        const n = @as(usize, 3) << @intCast((flags & 7) + 1);
        if (pos + n > b.len) return error.InvalidImage;
        global = b[pos..][0..n];
        pos += n;
    }
    var transparent: ?u8 = null;
    while (pos < b.len) {
        switch (b[pos]) {
            0x21 => { // extension
                if (pos + 2 > b.len) return error.InvalidImage;
                const label = b[pos + 1];
                pos += 2;
                if (label == 0xF9 and pos + 5 < b.len and b[pos] >= 4) {
                    if (b[pos + 1] & 1 != 0) transparent = b[pos + 4];
                }
                pos = try skipBlocks(b, pos);
            },
            0x2C => return frame(gpa, b, pos, sw, sh, global, transparent),
            0x3B => break,
            else => return error.InvalidImage,
        }
    }
    return error.InvalidImage;
}

fn skipBlocks(b: []const u8, start: usize) !usize {
    var pos = start;
    while (pos < b.len) {
        const n = b[pos];
        pos += 1;
        if (n == 0) return pos;
        pos += n;
    }
    return error.InvalidImage;
}

fn frame(gpa: Allocator, b: []const u8, start: usize, sw: u16, sh: u16, global: []const u8, transparent: ?u8) !Bitmap {
    var pos = start;
    if (pos + 10 > b.len) return error.InvalidImage;
    const fx = std.mem.readInt(u16, b[pos + 1 ..][0..2], .little);
    const fy = std.mem.readInt(u16, b[pos + 3 ..][0..2], .little);
    const fw = std.mem.readInt(u16, b[pos + 5 ..][0..2], .little);
    const fh = std.mem.readInt(u16, b[pos + 7 ..][0..2], .little);
    const flags = b[pos + 9];
    pos += 10;
    var table = global;
    if (flags & 0x80 != 0) {
        const n = @as(usize, 3) << @intCast((flags & 7) + 1);
        if (pos + n > b.len) return error.InvalidImage;
        table = b[pos..][0..n];
        pos += n;
    }
    if (pos >= b.len) return error.InvalidImage;
    const min_code = b[pos];
    pos += 1;
    // Gather the data sub-blocks.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    while (pos < b.len) {
        const n = b[pos];
        pos += 1;
        if (n == 0) break;
        if (pos + n > b.len) break;
        try data.appendSlice(gpa, b[pos..][0..n]);
        pos += n;
    }
    const count = @as(usize, fw) * fh;
    const indexes = try gpa.alloc(u8, count);
    defer gpa.free(indexes);
    @memset(indexes, transparent orelse 0);
    try lzw(data.items, min_code, indexes);
    var out = try Bitmap.init(gpa, @max(sw, fx + fw), @max(sh, fy + fh));
    errdefer out.deinit(gpa);
    const interlaced = flags & 0x40 != 0;
    var rows: std.ArrayList(usize) = .empty;
    defer rows.deinit(gpa);
    if (interlaced) {
        for ([_][2]usize{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } }) |p| {
            var y = p[0];
            while (y < fh) : (y += p[1]) try rows.append(gpa, y);
        }
    } else for (0..fh) |y| try rows.append(gpa, y);
    for (rows.items, 0..) |y, src_row| {
        for (0..fw) |x| {
            const idx = indexes[src_row * fw + x];
            if (transparent != null and idx == transparent.?) continue;
            const e = @as(usize, idx) * 3;
            if (e + 3 > table.len) continue;
            out.set(fx + x, fy + y, .{ table[e], table[e + 1], table[e + 2], 255 });
        }
    }
    return out;
}

/// GIF's variable-width LZW, into `out` (stops when it is full).
fn lzw(data: []const u8, min_code: u8, out: []u8) !void {
    if (min_code < 2 or min_code > 11) return error.InvalidImage;
    const clear: u16 = @as(u16, 1) << @intCast(min_code);
    const eoi = clear + 1;
    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var first: [4096]u8 = undefined;
    var stack: [4097]u8 = undefined;
    for (0..clear) |i| {
        suffix[i] = @intCast(i & 0xff);
        first[i] = @intCast(i & 0xff);
        prefix[i] = 0xffff;
    }
    var size: u5 = @intCast(min_code + 1);
    var next: u16 = eoi + 1;
    var prev: ?u16 = null;
    var bits: u32 = 0;
    var nbits: u5 = 0;
    var written: usize = 0;
    var i: usize = 0;
    while (written < out.len) {
        while (nbits < size) {
            if (i >= data.len) return;
            bits |= @as(u32, data[i]) << nbits;
            nbits += 8;
            i += 1;
        }
        const code: u16 = @intCast(bits & ((@as(u32, 1) << size) - 1));
        bits >>= size;
        nbits -= size;
        if (code == clear) {
            size = @intCast(min_code + 1);
            next = eoi + 1;
            prev = null;
            continue;
        }
        if (code == eoi) return;
        const p = prev orelse {
            if (code >= clear) return error.InvalidImage;
            out[written] = @intCast(code);
            written += 1;
            prev = code;
            continue;
        };
        var cur = code;
        var sp: usize = 0;
        if (code >= next) {
            if (code != next) return error.InvalidImage;
            stack[sp] = first[p];
            sp += 1;
            cur = p;
        }
        while (cur >= clear) {
            if (sp >= stack.len) return error.InvalidImage;
            stack[sp] = suffix[cur];
            sp += 1;
            cur = prefix[cur];
        }
        stack[sp] = @intCast(cur);
        sp += 1;
        while (sp > 0 and written < out.len) {
            sp -= 1;
            out[written] = stack[sp];
            written += 1;
        }
        if (next < 4096) {
            prefix[next] = p;
            suffix[next] = @intCast(cur);
            first[next] = first[p];
            next += 1;
            if (next == (@as(u32, 1) << size) and size < 12) size += 1;
        }
        prev = code;
    }
}

const t = std.testing;

test "a 3x2 GIF with a transparent pixel" {
    // Hand-made: palette red, green, blue, black; indexes 0 1 2 / 2 1 3 (3 transparent).
    // LZW codes with min code 2 (clear 4, eoi 5), 3-bit codes: 4 0 1 2 2 1 3 5
    // packed little-endian.
    var codes = [_]u16{ 4, 0, 1, 2, 2, 1, 3, 5 };
    var packed_bits: [8]u8 = @splat(0);
    var bitpos: usize = 0;
    var size: u5 = 3;
    var next: u16 = 6;
    for (codes[0..], 0..) |c, k| {
        for (0..size) |bi| {
            if ((c >> @intCast(bi)) & 1 == 1) packed_bits[bitpos / 8] |= @as(u8, 1) << @intCast(bitpos % 8);
            bitpos += 1;
        }
        // The decoder adds a table entry for each code after the first data code.
        if (k >= 2 and c != 5) {
            next += 1;
            if (next == (@as(u32, 1) << size)) size += 1;
        }
    }
    const nbytes: u8 = @intCast((bitpos + 7) / 8);
    var g: std.ArrayList(u8) = .empty;
    defer g.deinit(t.allocator);
    try g.appendSlice(t.allocator, "GIF89a\x03\x00\x02\x00\x81\x00\x00");
    try g.appendSlice(t.allocator, &.{ 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0 });
    try g.appendSlice(t.allocator, &.{ 0x21, 0xF9, 4, 1, 0, 0, 3, 0 });
    try g.appendSlice(t.allocator, &.{ 0x2C, 0, 0, 0, 0, 3, 0, 2, 0, 0, 2, nbytes });
    try g.appendSlice(t.allocator, packed_bits[0..nbytes]);
    try g.appendSlice(t.allocator, &.{ 0, 0x3B });
    const b = try decode(t.allocator, g.items);
    defer b.deinit(t.allocator);
    try t.expectEqual([4]u8{ 255, 0, 0, 255 }, b.get(0, 0));
    try t.expectEqual([4]u8{ 0, 0, 255, 255 }, b.get(2, 0));
    try t.expectEqual([4]u8{ 0, 255, 0, 255 }, b.get(1, 1));
    try t.expectEqual(@as(u8, 0), b.get(2, 1)[3]);
}
