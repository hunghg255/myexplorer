//! A streaming bzip2 decoder (std has none): Huffman/MTF/RLE2 decoding of
//! one block into `tt`, then the inverse Burrows-Wheeler transform and RLE1
//! as bytes are pulled. Concatenated streams (pbzip2) are read through;
//! the long-deprecated "randomised" blocks are rejected.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

const max_groups = 6;
const max_alpha = 258;
const max_code_len = 20;
const group_size = 50;

const Huffman = struct {
    /// Symbols ordered by code length, then value.
    perm: [max_alpha]u16 = undefined,
    /// Per code length: first canonical code, offset into `perm`, count.
    first: [max_code_len + 2]u32 = undefined,
    offset: [max_code_len + 2]u32 = undefined,
    count: [max_code_len + 2]u32 = undefined,
    min_len: u5 = 1,
    max_len: u5 = 1,

    fn build(h: *Huffman, lens: []const u8) error{CorruptArchive}!void {
        h.count = @splat(0);
        var lo: u8 = max_code_len;
        var hi: u8 = 1;
        for (lens) |l| {
            h.count[l] += 1;
            lo = @min(lo, l);
            hi = @max(hi, l);
        }
        h.min_len = @intCast(lo);
        h.max_len = @intCast(hi);
        var code: u32 = 0;
        var off: u32 = 0;
        for (1..max_code_len + 1) |l| {
            h.first[l] = code;
            h.offset[l] = off;
            off += h.count[l];
            code = (code + h.count[l]) << 1;
        }
        var p: usize = 0;
        for (1..max_code_len + 1) |l| {
            for (lens, 0..) |sl, sym| if (sl == l) {
                h.perm[p] = @intCast(sym);
                p += 1;
            };
        }
    }
};

pub const Decoder = struct {
    gpa: Allocator,
    in: *Io.Reader,
    bit_buf: u64 = 0,
    bit_count: u6 = 0,
    block_size: u32 = 0,
    tt: []u32 = &.{},
    // Inverse-BWT output state.
    count_left: u32 = 0,
    pos: u32 = 0,
    current: u8 = 0,
    run_countdown: u8 = 5,
    copies: u32 = 0,
    block_crc: u32 = 0,
    want_crc: u32 = 0,
    in_block: bool = false,
    stream_crc: u32 = 0,
    state: enum { stream_header, block, done } = .stream_header,

    pub fn init(gpa: Allocator, in: *Io.Reader) Decoder {
        return .{ .gpa = gpa, .in = in };
    }

    pub fn deinit(d: *Decoder) void {
        d.gpa.free(d.tt);
    }

    fn bits(d: *Decoder, n: u6) !u32 {
        while (d.bit_count < n) {
            const b = try d.in.takeByte();
            d.bit_buf = (d.bit_buf << 8) | b;
            d.bit_count += 8;
        }
        d.bit_count -= n;
        const v = (d.bit_buf >> d.bit_count) & ((@as(u64, 1) << n) - 1);
        return @intCast(v);
    }

    fn bit(d: *Decoder) !u1 {
        return @intCast(try d.bits(1));
    }

    /// Reads "BZh1".."BZh9"; false at a clean end of input.
    fn streamHeader(d: *Decoder) !bool {
        d.bit_count = 0;
        const first = d.in.takeByte() catch |e| switch (e) {
            error.EndOfStream => return false,
            else => return e,
        };
        const rest = try d.in.takeArray(3);
        if (first != 'B' or rest[0] != 'Z' or rest[1] != 'h' or rest[2] < '1' or rest[2] > '9') {
            return error.CorruptArchive;
        }
        d.block_size = @as(u32, rest[2] - '0') * 100_000;
        if (d.tt.len < d.block_size) {
            d.gpa.free(d.tt);
            d.tt = &.{};
            d.tt = try d.gpa.alloc(u32, d.block_size);
        }
        d.stream_crc = 0;
        return true;
    }

    /// Decodes the next block into `tt`; false at the end-of-stream marker.
    fn readBlock(d: *Decoder) !bool {
        const magic_hi = try d.bits(24);
        const magic_lo = try d.bits(24);
        if (magic_hi == 0x177245 and magic_lo == 0x385090) {
            const crc = try d.bits(32);
            if (crc != d.stream_crc) return error.ChecksumMismatch;
            return false;
        }
        if (magic_hi != 0x314159 or magic_lo != 0x265359) return error.CorruptArchive;
        d.want_crc = try d.bits(32);
        if (try d.bit() != 0) return error.Unsupported; // randomised block
        const orig_ptr = try d.bits(24);

        // Symbol map: which bytes occur.
        var seq_to_unseq: [256]u8 = undefined;
        var in_use: u32 = 0;
        const used16 = try d.bits(16);
        for (0..16) |i| {
            if (used16 & (@as(u32, 0x8000) >> @intCast(i)) == 0) continue;
            const used = try d.bits(16);
            for (0..16) |j| if (used & (@as(u32, 0x8000) >> @intCast(j)) != 0) {
                seq_to_unseq[in_use] = @intCast(i * 16 + j);
                in_use += 1;
            };
        }
        if (in_use == 0) return error.CorruptArchive;
        const alpha = in_use + 2;

        const n_groups = try d.bits(3);
        if (n_groups < 2 or n_groups > max_groups) return error.CorruptArchive;
        const n_selectors = try d.bits(15);
        if (n_selectors == 0) return error.CorruptArchive;
        const selectors = try d.gpa.alloc(u8, n_selectors);
        defer d.gpa.free(selectors);
        var mtf_groups: [max_groups]u8 = .{ 0, 1, 2, 3, 4, 5 };
        for (selectors) |*s| {
            var j: u8 = 0;
            while (try d.bit() == 1) {
                j += 1;
                if (j >= n_groups) return error.CorruptArchive;
            }
            const v = mtf_groups[j];
            std.mem.copyBackwards(u8, mtf_groups[1 .. j + 1], mtf_groups[0..j]);
            mtf_groups[0] = v;
            s.* = v;
        }

        var tables: [max_groups]Huffman = undefined;
        for (tables[0..n_groups]) |*t| {
            var lens: [max_alpha]u8 = undefined;
            var len: i32 = @intCast(try d.bits(5));
            for (lens[0..alpha]) |*l| {
                while (true) {
                    if (len < 1 or len > max_code_len) return error.CorruptArchive;
                    if (try d.bit() == 0) break;
                    len += if (try d.bit() == 0) 1 else -1;
                }
                l.* = @intCast(len);
            }
            try t.build(lens[0..alpha]);
        }

        // MTF + RLE2 symbols into tt (bytes in the low 8 bits).
        var byte_count: [256]u32 = @splat(0);
        var mtf: [256]u8 = undefined;
        for (&mtf, 0..) |*m, i| m.* = @intCast(i);
        var n: u32 = 0;
        var sel_i: usize = 0;
        var group_left: u32 = 0;
        var table: *Huffman = &tables[0];
        var run: u32 = 0;
        var run_pos: u32 = 1;
        while (true) {
            if (group_left == 0) {
                if (sel_i >= selectors.len) return error.CorruptArchive;
                table = &tables[selectors[sel_i]];
                sel_i += 1;
                group_left = group_size;
            }
            group_left -= 1;
            const sym = try d.decodeSym(table);
            if (sym <= 1) { // RUNA, RUNB
                if (run_pos > d.block_size) return error.CorruptArchive;
                run += run_pos << @intCast(sym);
                run_pos <<= 1;
                continue;
            }
            if (run > 0) {
                const b = seq_to_unseq[mtf[0]];
                if (n + run > d.block_size) return error.CorruptArchive;
                byte_count[b] += run;
                @memset(d.tt[n .. n + run], b);
                n += run;
                run = 0;
                run_pos = 1;
            }
            if (sym == alpha - 1) break; // end of block
            if (n >= d.block_size) return error.CorruptArchive;
            const idx = sym - 1;
            const v = mtf[idx];
            std.mem.copyBackwards(u8, mtf[1 .. idx + 1], mtf[0..idx]);
            mtf[0] = v;
            const b = seq_to_unseq[v];
            byte_count[b] += 1;
            d.tt[n] = b;
            n += 1;
        }
        if (orig_ptr >= n) return error.CorruptArchive;

        // Inverse BWT links in the high 24 bits.
        var sum: u32 = 0;
        for (&byte_count) |*c| {
            const k = c.*;
            c.* = sum;
            sum += k;
        }
        for (0..n) |i| {
            const b: u8 = @truncate(d.tt[i]);
            d.tt[byte_count[b]] |= @as(u32, @intCast(i)) << 8;
            byte_count[b] += 1;
        }
        d.pos = d.tt[orig_ptr] >> 8;
        d.current = @truncate(d.tt[orig_ptr]);
        d.run_countdown = 5;
        d.count_left = n;
        d.copies = 0;
        d.block_crc = 0xFFFF_FFFF;
        return true;
    }

    fn decodeSym(d: *Decoder, h: *const Huffman) !u32 {
        var code: u32 = try d.bits(h.min_len);
        var l: u32 = h.min_len;
        while (true) {
            const rel = code -% h.first[l];
            if (rel < h.count[l]) return h.perm[h.offset[l] + rel];
            l += 1;
            if (l > h.max_len) return error.CorruptArchive;
            code = (code << 1) | try d.bit();
        }
    }

    inline fn emit(d: *Decoder, out: []u8, n: *usize, b: u8) void {
        out[n.*] = b;
        n.* += 1;
        d.block_crc = (d.block_crc << 8) ^ crc_table[(d.block_crc >> 24) ^ b];
    }

    pub fn read(d: *Decoder, out: []u8) anyerror!usize {
        var n: usize = 0;
        while (n < out.len) {
            switch (d.state) {
                .done => break,
                .stream_header => {
                    if (!try d.streamHeader()) {
                        d.state = .done;
                        break;
                    }
                    d.state = .block;
                },
                .block => {
                    if (!d.in_block) {
                        if (!try d.readBlock()) {
                            d.state = .stream_header; // another stream may follow
                            continue;
                        }
                        d.in_block = true;
                    }
                    if (d.copies > 0) {
                        d.copies -= 1;
                        d.emit(out, &n, d.current);
                        continue;
                    }
                    if (d.count_left == 0) {
                        const crc = ~d.block_crc;
                        if (crc != d.want_crc) return error.ChecksumMismatch;
                        d.stream_crc = ((d.stream_crc << 1) | (d.stream_crc >> 31)) ^ crc;
                        d.in_block = false;
                        continue;
                    }
                    d.count_left -= 1;
                    const prev = d.current;
                    const link = d.tt[d.pos];
                    d.current = @truncate(link);
                    d.pos = link >> 8;
                    d.run_countdown -= 1;
                    if (d.run_countdown == 0) {
                        // After four equal bytes, this one is a repeat count.
                        d.copies = d.current;
                        d.current = prev;
                        d.run_countdown = 5;
                        continue;
                    }
                    if (d.current != prev) d.run_countdown = 4;
                    d.emit(out, &n, d.current);
                },
            }
        }
        return n;
    }
};

const crc_table = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u32 = undefined;
    for (&t, 0..) |*e, i| {
        var c: u32 = @as(u32, i) << 24;
        for (0..8) |_| c = if (c & 0x8000_0000 != 0) (c << 1) ^ 0x04C11DB7 else c << 1;
        e.* = c;
    }
    break :blk t;
};

fn decodeAll(gpa: Allocator, data: []const u8) ![]u8 {
    var r: Io.Reader = .fixed(data);
    var d: Decoder = .init(gpa, &r);
    defer d.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [777]u8 = undefined;
    while (true) {
        const n = try d.read(&buf);
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

test "bzip2 runs and edge cases" {
    const gpa = std.testing.allocator;
    const got = try decodeAll(gpa, @embedFile("testdata/runs.bz2"));
    defer gpa.free(got);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    try want.appendNTimes(gpa, 'a', 1000);
    try want.appendNTimes(gpa, 'b', 4);
    try want.appendNTimes(gpa, 'c', 5);
    try want.appendSlice(gpa, "xyz");
    try want.appendNTimes(gpa, 'd', 259);
    try want.appendNTimes(gpa, 'e', 3);
    try std.testing.expectEqualSlices(u8, want.items, got);
}

test "bzip2 multi-block stream and concatenation" {
    const gpa = std.testing.allocator;
    const testutil = @import("testutil.zig");
    const one = @embedFile("testdata/gen.bz2");
    const got = try decodeAll(gpa, one);
    defer gpa.free(got);
    const want = try testutil.text(gpa, 210000);
    defer gpa.free(want);
    try std.testing.expectEqualSlices(u8, want, got);

    const two = try std.mem.concat(gpa, u8, &.{ @embedFile("testdata/runs.bz2"), @embedFile("testdata/runs.bz2") });
    defer gpa.free(two);
    const got2 = try decodeAll(gpa, two);
    defer gpa.free(got2);
    try std.testing.expectEqual(@as(usize, 2 * 1274), got2.len);
}

test "bzip2 rejects corruption" {
    const gpa = std.testing.allocator;
    const src = @embedFile("testdata/runs.bz2");
    const bad = try gpa.dupe(u8, src);
    defer gpa.free(bad);
    bad[30] ^= 0x55;
    if (decodeAll(gpa, bad)) |out| {
        gpa.free(out);
        return error.TestExpectedError;
    } else |_| {}
    try std.testing.expectError(error.CorruptArchive, decodeAll(gpa, "BZx9"));
}
