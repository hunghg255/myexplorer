//! A streaming LZMA decoder (after the LZMA SDK's LzmaSpec reference):
//! output is pulled with `read`, so a 7z solid block or an xz stream is
//! never held in memory beyond its dictionary. `Lzma2` wraps it for
//! LZMA2 chunks (7z, xz). std's decoders accumulate whole streams.
const std = @import("std");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Error = error{ CorruptArchive, EndOfStream, ReadFailed, OutOfMemory };

const RangeDecoder = struct {
    range: u32 = 0xFFFF_FFFF,
    code: u32 = 0,

    fn init(rc: *RangeDecoder, in: *Io.Reader, count: *u64) Error!void {
        rc.range = 0xFFFF_FFFF;
        rc.code = 0;
        const b = try in.takeByte();
        for (0..4) |_| rc.code = (rc.code << 8) | try in.takeByte();
        count.* += 5;
        if (b != 0 or rc.code == rc.range) return error.CorruptArchive;
    }

    inline fn normalize(rc: *RangeDecoder, in: *Io.Reader, count: *u64) Error!void {
        if (rc.range < (1 << 24)) {
            rc.range <<= 8;
            rc.code = (rc.code << 8) | try in.takeByte();
            count.* += 1;
        }
    }

    fn bit(rc: *RangeDecoder, in: *Io.Reader, count: *u64, prob: *u16) Error!u1 {
        const v = prob.*;
        const bound = (rc.range >> 11) * v;
        var b: u1 = undefined;
        if (rc.code < bound) {
            prob.* = v + ((2048 - v) >> 5);
            rc.range = bound;
            b = 0;
        } else {
            prob.* = v - (v >> 5);
            rc.code -= bound;
            rc.range -= bound;
            b = 1;
        }
        try rc.normalize(in, count);
        return b;
    }

    fn direct(rc: *RangeDecoder, in: *Io.Reader, count: *u64, n: u5) Error!u32 {
        var res: u32 = 0;
        var i = n;
        while (i > 0) : (i -= 1) {
            rc.range >>= 1;
            rc.code -%= rc.range;
            const t: u32 = 0 -% (rc.code >> 31);
            rc.code +%= rc.range & t;
            if (rc.code == rc.range) return error.CorruptArchive;
            try rc.normalize(in, count);
            res = (res << 1) +% (t +% 1);
        }
        return res;
    }
};

fn BitTree(comptime bits: u5) type {
    return struct {
        probs: [1 << bits]u16 = @splat(1024),

        fn decode(t: *@This(), d: *Decoder) Error!u32 {
            var m: u32 = 1;
            for (0..bits) |_| m = (m << 1) + try d.rc.bit(d.in, &d.in_count, &t.probs[m]);
            return m - (1 << bits);
        }

        fn reverse(t: *@This(), d: *Decoder) Error!u32 {
            return reverseDecode(&t.probs, bits, d);
        }
    };
}

fn reverseDecode(probs: []u16, bits: u5, d: *Decoder) Error!u32 {
    var m: u32 = 1;
    var sym: u32 = 0;
    for (0..bits) |i| {
        const b = try d.rc.bit(d.in, &d.in_count, &probs[m]);
        m = (m << 1) + b;
        sym |= @as(u32, b) << @intCast(i);
    }
    return sym;
}

const LenDecoder = struct {
    choice: u16 = 1024,
    choice2: u16 = 1024,
    low: [16]BitTree(3) = @splat(.{}),
    mid: [16]BitTree(3) = @splat(.{}),
    high: BitTree(8) = .{},

    fn decode(l: *LenDecoder, d: *Decoder, pos_state: usize) Error!u32 {
        if (try d.rc.bit(d.in, &d.in_count, &l.choice) == 0) return l.low[pos_state].decode(d);
        if (try d.rc.bit(d.in, &d.in_count, &l.choice2) == 0) return 8 + try l.mid[pos_state].decode(d);
        return 16 + try l.high.decode(d);
    }
};

pub const Props = struct {
    lc: u4 = 3,
    lp: u3 = 0,
    pb: u3 = 2,

    pub fn fromByte(b: u8) Error!Props {
        if (b >= 9 * 5 * 5) return error.CorruptArchive;
        return .{ .lc = @intCast(b % 9), .lp = @intCast((b / 9) % 5), .pb = @intCast(b / 45) };
    }
};

/// The model and the dictionary. `Lzma` and `Lzma2` drive it.
pub const Decoder = struct {
    gpa: Allocator,
    in: *Io.Reader,
    /// Compressed bytes consumed so far.
    in_count: u64 = 0,
    rc: RangeDecoder = .{},
    props: Props = .{},
    lit_probs: []u16 = &.{},
    pos_slot: [4]BitTree(6) = @splat(.{}),
    align_tree: BitTree(4) = .{},
    pos_probs: [115]u16 = @splat(1024),
    is_match: [192]u16 = @splat(1024),
    is_rep: [12]u16 = @splat(1024),
    is_rep_g0: [12]u16 = @splat(1024),
    is_rep_g1: [12]u16 = @splat(1024),
    is_rep_g2: [12]u16 = @splat(1024),
    is_rep0_long: [192]u16 = @splat(1024),
    len_dec: LenDecoder = .{},
    rep_len_dec: LenDecoder = .{},
    state: usize = 0,
    reps: [4]u32 = @splat(0),
    /// The dictionary (a ring); `total` bytes went through it since the last reset.
    dict: []u8,
    dict_pos: usize = 0,
    total: u64 = 0,
    /// A match still to copy (`pending_len` bytes at distance reps[0]+1).
    pending_len: u32 = 0,
    finished: bool = false,

    /// A dictionary of `dict_size` bytes (capped to `size_hint` when known).
    pub fn init(gpa: Allocator, in: *Io.Reader, dict_size: u64, size_hint: ?u64) Error!Decoder {
        var size: u64 = @max(dict_size, 4096);
        if (size_hint) |h| size = @min(size, @max(h, 4096));
        const dict = try gpa.alloc(u8, @intCast(@min(size, 1 << 31)));
        return .{ .gpa = gpa, .in = in, .dict = dict };
    }

    pub fn deinit(d: *Decoder) void {
        d.gpa.free(d.lit_probs);
        d.gpa.free(d.dict);
    }

    pub fn setProps(d: *Decoder, p: Props) Error!void {
        const n = @as(usize, 0x300) << (@as(u5, p.lc) + p.lp);
        if (d.lit_probs.len != n) {
            d.gpa.free(d.lit_probs);
            d.lit_probs = &.{};
            d.lit_probs = try d.gpa.alloc(u16, n);
        }
        d.props = p;
    }

    pub fn resetState(d: *Decoder) void {
        @memset(d.lit_probs, 1024);
        d.pos_slot = @splat(.{});
        d.align_tree = .{};
        d.pos_probs = @splat(1024);
        d.is_match = @splat(1024);
        d.is_rep = @splat(1024);
        d.is_rep_g0 = @splat(1024);
        d.is_rep_g1 = @splat(1024);
        d.is_rep_g2 = @splat(1024);
        d.is_rep0_long = @splat(1024);
        d.len_dec = .{};
        d.rep_len_dec = .{};
        d.state = 0;
        d.reps = @splat(0);
        d.pending_len = 0;
    }

    pub fn resetDict(d: *Decoder) void {
        d.dict_pos = 0;
        d.total = 0;
    }

    inline fn getByte(d: *const Decoder, dist: u32) u8 {
        const i = if (dist <= d.dict_pos) d.dict_pos - dist else d.dict.len - (dist - d.dict_pos);
        return d.dict[i];
    }

    pub inline fn putByte(d: *Decoder, b: u8) void {
        d.dict[d.dict_pos] = b;
        d.dict_pos += 1;
        if (d.dict_pos == d.dict.len) d.dict_pos = 0;
        d.total += 1;
    }

    /// Copies the pending match into the dictionary and `out`; returns bytes written.
    fn flushPending(d: *Decoder, out: []u8, limit: u64) usize {
        const n: usize = @intCast(@min(@min(d.pending_len, out.len), limit));
        const dist = d.reps[0] + 1;
        for (out[0..n]) |*o| {
            const b = d.getByte(dist);
            d.putByte(b);
            o.* = b;
        }
        d.pending_len -= @intCast(n);
        return n;
    }

    /// Decodes up to `limit` bytes into `out` (each also kept in the
    /// dictionary). Sets `finished` at an end marker.
    pub fn decode(d: *Decoder, out: []u8, limit: u64) Error!usize {
        var n: usize = 0;
        const max: usize = @intCast(@min(out.len, limit));
        if (d.pending_len > 0) n += d.flushPending(out, max);
        while (n < max and !d.finished) {
            const pos_state: usize = @intCast(d.total & ((@as(u64, 1) << d.props.pb) - 1));
            const st = d.state;
            if (try d.rc.bit(d.in, &d.in_count, &d.is_match[(st << 4) + pos_state]) == 0) {
                out[n] = try d.literal();
                n += 1;
                d.state = if (st < 4) 0 else if (st < 10) st - 3 else st - 6;
                continue;
            }
            var len: u32 = undefined;
            if (try d.rc.bit(d.in, &d.in_count, &d.is_rep[st]) != 0) {
                if (d.total == 0) return error.CorruptArchive;
                if (try d.rc.bit(d.in, &d.in_count, &d.is_rep_g0[st]) == 0) {
                    if (try d.rc.bit(d.in, &d.in_count, &d.is_rep0_long[(st << 4) + pos_state]) == 0) {
                        d.state = if (st < 7) 9 else 11;
                        const b = d.getByte(d.reps[0] + 1);
                        d.putByte(b);
                        out[n] = b;
                        n += 1;
                        continue;
                    }
                } else {
                    var dist: u32 = undefined;
                    if (try d.rc.bit(d.in, &d.in_count, &d.is_rep_g1[st]) == 0) {
                        dist = d.reps[1];
                    } else {
                        if (try d.rc.bit(d.in, &d.in_count, &d.is_rep_g2[st]) == 0) {
                            dist = d.reps[2];
                        } else {
                            dist = d.reps[3];
                            d.reps[3] = d.reps[2];
                        }
                        d.reps[2] = d.reps[1];
                    }
                    d.reps[1] = d.reps[0];
                    d.reps[0] = dist;
                }
                len = try d.rep_len_dec.decode(d, pos_state);
                d.state = if (st < 7) 8 else 11;
            } else {
                d.reps[3] = d.reps[2];
                d.reps[2] = d.reps[1];
                d.reps[1] = d.reps[0];
                len = try d.len_dec.decode(d, pos_state);
                d.state = if (st < 7) 7 else 10;
                d.reps[0] = try d.distance(len);
                if (d.reps[0] == 0xFFFF_FFFF) {
                    if (d.rc.code != 0) return error.CorruptArchive;
                    d.finished = true;
                    break;
                }
                if (d.reps[0] >= d.dict.len or d.reps[0] >= d.total) return error.CorruptArchive;
            }
            d.pending_len = len + 2;
            n += d.flushPending(out[n..], max - n);
        }
        return n;
    }

    fn literal(d: *Decoder) Error!u8 {
        const prev: u32 = if (d.total == 0) 0 else d.getByte(1);
        const lp_mask = (@as(u64, 1) << d.props.lp) - 1;
        const lit_state: usize = @intCast(((d.total & lp_mask) << d.props.lc) + (prev >> @intCast(8 - @as(u5, d.props.lc))));
        const probs = d.lit_probs[0x300 * lit_state ..][0..0x300];
        var sym: u32 = 1;
        if (d.state >= 7) {
            var match_byte: u32 = d.getByte(d.reps[0] + 1);
            while (sym < 0x100) {
                const match_bit = (match_byte >> 7) & 1;
                match_byte <<= 1;
                const b = try d.rc.bit(d.in, &d.in_count, &probs[((1 + match_bit) << 8) + sym]);
                sym = (sym << 1) | b;
                if (match_bit != b) break;
            }
        }
        while (sym < 0x100) sym = (sym << 1) | try d.rc.bit(d.in, &d.in_count, &probs[sym]);
        const b: u8 = @truncate(sym);
        d.putByte(b);
        return b;
    }

    fn distance(d: *Decoder, len: u32) Error!u32 {
        const len_state = @min(len, 3);
        const slot = try d.pos_slot[len_state].decode(d);
        if (slot < 4) return slot;
        const direct_bits: u5 = @intCast((slot >> 1) - 1);
        var dist: u32 = (2 | (slot & 1)) << direct_bits;
        if (slot < 14) {
            dist += try reverseDecode(d.pos_probs[dist - slot ..], direct_bits, d);
        } else {
            dist += (try d.rc.direct(d.in, &d.in_count, direct_bits - 4)) << 4;
            dist += try d.align_tree.reverse(d);
        }
        return dist;
    }
};

/// A raw LZMA stream (7z's LZMA coder, zip method 14, .lzma bodies) of
/// `unpack_size` bytes, or up to its end marker when unknown.
pub const Lzma = struct {
    dec: Decoder,
    left: ?u64,

    /// `props` is the 5-byte properties (lc/lp/pb byte, LE32 dictionary size).
    pub fn init(gpa: Allocator, in: *Io.Reader, props: []const u8, unpack_size: ?u64) Error!Lzma {
        if (props.len < 5) return error.CorruptArchive;
        const dict_size = std.mem.readInt(u32, props[1..5], .little);
        var dec = try Decoder.init(gpa, in, dict_size, unpack_size);
        errdefer dec.deinit();
        try dec.setProps(try Props.fromByte(props[0]));
        dec.resetState();
        try dec.rc.init(in, &dec.in_count);
        return .{ .dec = dec, .left = unpack_size };
    }

    pub fn deinit(l: *Lzma) void {
        l.dec.deinit();
    }

    pub fn read(l: *Lzma, buf: []u8) anyerror!usize {
        const limit = l.left orelse std.math.maxInt(u64);
        if (limit == 0) return 0;
        const n = try l.dec.decode(buf, limit);
        if (l.left) |*left| {
            left.* -= n;
            if (n == 0 and left.* > 0) return error.EndOfStream;
        }
        return n;
    }
};

/// The LZMA2 dictionary size encoded in one property byte.
pub fn lzma2DictSize(b: u8) Error!u64 {
    if (b > 40) return error.CorruptArchive;
    if (b == 40) return 0xFFFF_FFFF;
    return @as(u64, 2 | (b & 1)) << @intCast(b / 2 + 11);
}

/// An LZMA2 stream: chunks of LZMA or stored data up to a 0x00 byte.
pub const Lzma2 = struct {
    dec: Decoder,
    /// Bytes left in the current chunk.
    chunk_left: u32 = 0,
    chunk_stored: bool = false,
    need_dict_reset: bool = true,
    need_props: bool = true,
    done: bool = false,

    pub fn init(gpa: Allocator, in: *Io.Reader, dict_size: u64, size_hint: ?u64) Error!Lzma2 {
        return .{ .dec = try Decoder.init(gpa, in, dict_size, size_hint) };
    }

    pub fn deinit(l: *Lzma2) void {
        l.dec.deinit();
    }

    fn nextChunk(l: *Lzma2) Error!void {
        const d = &l.dec;
        const ctrl = try d.in.takeByte();
        d.in_count += 1;
        if (ctrl == 0) {
            l.done = true;
            return;
        }
        if (ctrl == 1 or ctrl == 2) {
            if (ctrl == 1) {
                d.resetDict();
                l.need_dict_reset = false;
            } else if (l.need_dict_reset) return error.CorruptArchive;
            l.chunk_left = @as(u32, try d.in.takeInt(u16, .big)) + 1;
            d.in_count += 2;
            l.chunk_stored = true;
            return;
        }
        if (ctrl < 0x80) return error.CorruptArchive;
        const mode = (ctrl >> 5) & 3;
        l.chunk_left = ((@as(u32, ctrl & 0x1F) << 16) | try d.in.takeInt(u16, .big)) + 1;
        _ = try d.in.takeInt(u16, .big); // packed size
        d.in_count += 4;
        if (mode == 3) {
            d.resetDict();
            l.need_dict_reset = false;
        } else if (l.need_dict_reset) return error.CorruptArchive;
        if (mode >= 2) {
            const p = try Props.fromByte(try d.in.takeByte());
            d.in_count += 1;
            if (@as(u5, p.lc) + p.lp > 4) return error.CorruptArchive;
            try d.setProps(p);
            l.need_props = false;
        } else if (l.need_props) return error.CorruptArchive;
        if (mode >= 1) d.resetState();
        try d.rc.init(d.in, &d.in_count);
        d.finished = false;
        l.chunk_stored = false;
    }

    pub fn read(l: *Lzma2, buf: []u8) anyerror!usize {
        const d = &l.dec;
        while (!l.done) {
            if (l.chunk_left == 0) {
                if (!l.chunk_stored and d.pending_len != 0) return error.CorruptArchive;
                try l.nextChunk();
                continue;
            }
            const want: usize = @min(buf.len, l.chunk_left);
            var n: usize = 0;
            if (l.chunk_stored) {
                n = try d.in.readSliceShort(buf[0..want]);
                if (n == 0) return error.EndOfStream;
                d.in_count += n;
                for (buf[0..n]) |b| d.putByte(b);
            } else {
                n = try d.decode(buf[0..want], want);
                if (n == 0) return error.CorruptArchive; // an end marker inside a chunk
            }
            l.chunk_left -= @intCast(n);
            return n;
        }
        return 0;
    }
};

test "lzma2 stored chunks" {
    const data = [_]u8{ 0x01, 0x00, 0x05, 'H', 'e', 'l', 'l', 'o', 0x0A, 0x02, 0x00, 0x06, 'W', 'o', 'r', 'l', 'd', '!', 0x0A, 0x00 };
    var r: Io.Reader = .fixed(&data);
    var l = try Lzma2.init(std.testing.allocator, &r, 1 << 16, null);
    defer l.deinit();
    var out: [64]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const k = try l.read(out[n..]);
        if (k == 0) break;
        n += k;
    }
    try std.testing.expectEqualStrings("Hello\nWorld!\n", out[0..n]);
    try std.testing.expectEqual(@as(u64, 20), l.dec.in_count);
}

test "lzma2 dict sizes" {
    try std.testing.expectEqual(@as(u64, 4096), try lzma2DictSize(0));
    try std.testing.expectEqual(@as(u64, 6144), try lzma2DictSize(1));
    try std.testing.expectEqual(@as(u64, 1 << 20), try lzma2DictSize(16));
    try std.testing.expectError(error.CorruptArchive, lzma2DictSize(41));
}
