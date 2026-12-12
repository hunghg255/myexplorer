//! The .xz container on the streaming LZMA2 decoder: blocks with an
//! optional x86 BCJ filter, concatenated streams and stream padding.
//! Integrity checks are skipped (tar and the decoders catch damage).
const std = @import("std");
const lzma = @import("lzma.zig");
const bcj = @import("bcj.zig");
const Stream = @import("stream.zig").Stream;

const Io = std.Io;
const Allocator = std.mem.Allocator;

const magic = [6]u8{ 0xFD, '7', 'z', 'X', 'Z', 0x00 };

pub const Decoder = struct {
    gpa: Allocator,
    in: *Io.Reader,
    check_size: usize = 0,
    lz: ?lzma.Lzma2 = null,
    filter: ?bcj.X86 = null,
    block_header_len: u64 = 0,
    state: enum { stream_start, block_start, in_block, done } = .stream_start,

    pub fn init(gpa: Allocator, in: *Io.Reader) Decoder {
        return .{ .gpa = gpa, .in = in };
    }

    pub fn deinit(d: *Decoder) void {
        if (d.lz) |*l| l.deinit();
        d.lz = null;
    }

    fn readVarint(d: *Decoder) !u64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try d.in.takeByte();
            v |= @as(u64, b & 0x7F) << @intCast(shift);
            if (b & 0x80 == 0) return v;
            shift += 7;
            if (shift >= 63) return error.CorruptArchive;
        }
    }

    /// Stream header; false at the end of the input (after padding).
    fn streamStart(d: *Decoder) !bool {
        while (true) {
            const head = d.in.peek(4) catch |e| switch (e) {
                error.EndOfStream => {
                    if (d.in.bufferedLen() == 0) return false;
                    return error.CorruptArchive;
                },
                else => return e,
            };
            if (std.mem.eql(u8, head, &.{ 0, 0, 0, 0 })) {
                d.in.toss(4); // stream padding
                continue;
            }
            break;
        }
        const h = try d.in.takeArray(12);
        if (!std.mem.eql(u8, h[0..6], &magic) or h[6] != 0) return error.CorruptArchive;
        const check: u4 = @intCast(h[7] & 0x0F);
        const sizes = [16]usize{ 0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64 };
        d.check_size = sizes[check];
        return true;
    }

    /// A block header, or the index and footer (then false).
    fn blockStart(d: *Decoder) !bool {
        const size_byte = try d.in.takeByte();
        if (size_byte == 0) {
            try d.skipIndexAndFooter();
            return false;
        }
        const header_len: usize = (@as(usize, size_byte) + 1) * 4;
        const rest = try d.in.take(header_len - 1);
        var r: Io.Reader = .fixed(rest);
        const flags = try r.takeByte();
        const n_filters = (flags & 3) + 1;
        const sub: Decoder = .{ .gpa = d.gpa, .in = &r };
        var tmp = sub;
        if (flags & 0x40 != 0) _ = try tmp.readVarint();
        if (flags & 0x80 != 0) _ = try tmp.readVarint();
        var dict: ?u64 = null;
        var use_bcj = false;
        var bcj_start: u32 = 0;
        for (0..n_filters) |i| {
            const id = try tmp.readVarint();
            const props_len = try tmp.readVarint();
            const props = try r.take(@intCast(props_len));
            const last = i + 1 == n_filters;
            if (id == 0x21 and last) {
                if (props.len != 1) return error.CorruptArchive;
                dict = try lzma.lzma2DictSize(props[0]);
            } else if (id == 0x04 and !last and !use_bcj) {
                use_bcj = true;
                if (props.len == 4) bcj_start = std.mem.readInt(u32, props[0..4], .little);
            } else return error.Unsupported;
        }
        const d_size = dict orelse return error.CorruptArchive;
        if (d.lz) |*l| l.deinit();
        d.lz = null;
        d.lz = try lzma.Lzma2.init(d.gpa, d.in, d_size, null);
        d.filter = if (use_bcj) bcj.X86.init(Stream.of(lzma.Lzma2, &d.lz.?), bcj_start) else null;
        d.block_header_len = header_len;
        return true;
    }

    fn endBlock(d: *Decoder) !void {
        const l = &d.lz.?;
        const unpadded = d.block_header_len + l.dec.in_count;
        const pad: usize = @intCast((4 - unpadded % 4) % 4);
        const p = try d.in.take(pad);
        for (p) |b| if (b != 0) return error.CorruptArchive;
        _ = try d.in.take(d.check_size);
        l.deinit();
        d.lz = null;
        d.filter = null;
    }

    fn skipIndexAndFooter(d: *Decoder) !void {
        var len: u64 = 1;
        const count = try d.readVarintCounted(&len);
        for (0..count) |_| {
            _ = try d.readVarintCounted(&len);
            _ = try d.readVarintCounted(&len);
        }
        const pad: usize = @intCast((4 - len % 4) % 4);
        _ = try d.in.take(pad + 4); // padding, CRC32
        const footer = try d.in.takeArray(12);
        if (footer[10] != 'Y' or footer[11] != 'Z') return error.CorruptArchive;
    }

    fn readVarintCounted(d: *Decoder, len: *u64) !u64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try d.in.takeByte();
            len.* += 1;
            v |= @as(u64, b & 0x7F) << @intCast(shift);
            if (b & 0x80 == 0) return v;
            shift += 7;
            if (shift >= 63) return error.CorruptArchive;
        }
    }

    pub fn read(d: *Decoder, out: []u8) anyerror!usize {
        while (true) switch (d.state) {
            .done => return 0,
            .stream_start => d.state = if (try d.streamStart()) .block_start else .done,
            .block_start => d.state = if (try d.blockStart()) .in_block else .stream_start,
            .in_block => {
                const n = if (d.filter) |*f| try f.read(out) else try d.lz.?.read(out);
                if (n > 0) return n;
                try d.endBlock();
                d.state = .block_start;
            },
        };
    }
};

fn decodeAll(gpa: Allocator, data: []const u8) ![]u8 {
    var r: Io.Reader = .fixed(data);
    var d: Decoder = .init(gpa, &r);
    defer d.deinit();
    return Stream.of(Decoder, &d).readAlloc(gpa, 1 << 24);
}

test "xz streams, with and without BCJ, concatenated" {
    const gpa = std.testing.allocator;
    const testutil = @import("testutil.zig");
    const want = try testutil.gen(gpa, 30000);
    defer gpa.free(want);
    for ([_][]const u8{ @embedFile("testdata/gen.xz"), @embedFile("testdata/gen_bcj.xz") }) |data| {
        const got = try decodeAll(gpa, data);
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, want, got);
    }
    const two = try std.mem.concat(gpa, u8, &.{ @embedFile("testdata/gen.xz"), &.{ 0, 0, 0, 0 }, @embedFile("testdata/gen_bcj.xz") });
    defer gpa.free(two);
    const got = try decodeAll(gpa, two);
    defer gpa.free(got);
    try std.testing.expectEqual(want.len * 2, got.len);
}

test "lzma alone and raw lzma2 fixtures" {
    const gpa = std.testing.allocator;
    const testutil = @import("testutil.zig");
    {
        const data = @embedFile("testdata/gen.lzma");
        var r: Io.Reader = .fixed(data[13..]);
        const size = std.mem.readInt(u64, data[5..13], .little);
        var l = try lzma.Lzma.init(gpa, &r, data[0..5], if (size == std.math.maxInt(u64)) null else size);
        defer l.deinit();
        const got = try Stream.of(lzma.Lzma, &l).readAlloc(gpa, 1 << 20);
        defer gpa.free(got);
        const want = try testutil.gen(gpa, 20000);
        defer gpa.free(want);
        try std.testing.expectEqualSlices(u8, want, got);
    }
    {
        var r: Io.Reader = .fixed(@embedFile("testdata/gen.lzma2"));
        var l = try lzma.Lzma2.init(gpa, &r, 1 << 16, null);
        defer l.deinit();
        const got = try Stream.of(lzma.Lzma2, &l).readAlloc(gpa, 1 << 20);
        defer gpa.free(got);
        const want = try testutil.gen(gpa, 60000);
        defer gpa.free(want);
        try std.testing.expectEqualSlices(u8, want, got);
    }
}

test "xz rejects garbage" {
    try std.testing.expectError(error.CorruptArchive, decodeAll(std.testing.allocator, "not an xz stream at all"));
}
