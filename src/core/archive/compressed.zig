//! The decompressed byte stream of a .tar.* or .gz file (gzip and zstd
//! from std, bzip2 and xz from this folder), with the compressed bytes
//! read counted into a `Progress` (tar extraction reports archive bytes,
//! as VeloFiles did).
const std = @import("std");
const names = @import("names.zig");
const st = @import("stream.zig");
const bzip2 = @import("bzip2.zig");
const xz = @import("xz.zig");
const Progress = @import("progress.zig").Progress;

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stream = st.Stream;
const flate = std.compress.flate;
const zstd = std.compress.zstd;

/// Adds the bytes that pass to a progress (and honours its cancel flag).
pub const Counting = struct {
    inner: Stream,
    progress: ?*Progress,

    pub fn read(c: *Counting, buf: []u8) anyerror!usize {
        if (c.progress) |p| try p.check();
        const n = try c.inner.read(buf);
        if (c.progress) |p| p.addBytes(n);
        return n;
    }
};

pub const Decompressed = struct {
    gpa: Allocator,
    range: st.FileRange,
    counting: Counting = undefined,
    adapter: st.IoAdapter = undefined,
    adapter_buf: [64 * 1024]u8 = undefined,
    window: []u8 = &.{},
    from_io: st.FromIo = undefined,
    gz: flate.Decompress = undefined,
    zs: zstd.Decompress = undefined,
    bz: ?bzip2.Decoder = null,
    xz: ?xz.Decoder = null,
    out: Stream = undefined,

    /// The decoded stream of the whole `file` read as `kind`.
    pub fn open(gpa: Allocator, io: Io, file: Io.File, kind: names.Kind, progress: ?*Progress) !*Decompressed {
        const size = try file.length(io);
        const d = try gpa.create(Decompressed);
        d.* = .{ .gpa = gpa, .range = .init(file, io, 0, size) };
        errdefer d.destroy();
        d.counting = .{ .inner = d.range.stream(), .progress = progress };
        const raw = Stream.of(Counting, &d.counting);
        switch (kind) {
            .tar => d.out = raw,
            .tar_gz, .gz => {
                d.adapter = .init(raw, &d.adapter_buf);
                d.window = try gpa.alloc(u8, flate.max_window_len);
                d.gz = .init(&d.adapter.interface, .gzip, d.window);
                d.from_io = .{ .reader = &d.gz.reader, .err_of = &d.adapter.err };
                d.out = d.from_io.stream();
            },
            .tar_zst => {
                d.adapter = .init(raw, &d.adapter_buf);
                d.window = try gpa.alloc(u8, zstd.default_window_len + zstd.block_size_max);
                d.zs = .init(&d.adapter.interface, d.window, .{});
                d.from_io = .{ .reader = &d.zs.reader, .err_of = &d.adapter.err };
                d.out = d.from_io.stream();
            },
            .tar_bz2 => {
                d.adapter = .init(raw, &d.adapter_buf);
                d.bz = .init(gpa, &d.adapter.interface);
                d.out = Stream.of(bzip2.Decoder, &d.bz.?);
            },
            .tar_xz => {
                d.adapter = .init(raw, &d.adapter_buf);
                d.xz = .init(gpa, &d.adapter.interface);
                d.out = Stream.of(xz.Decoder, &d.xz.?);
            },
            else => return error.UnsupportedFormat,
        }
        return d;
    }

    pub fn stream(d: *Decompressed) Stream {
        return d.out;
    }

    pub fn destroy(d: *Decompressed) void {
        if (d.bz) |*b| b.deinit();
        if (d.xz) |*x| x.deinit();
        d.gpa.free(d.window);
        d.gpa.destroy(d);
    }
};

/// Maps std decoder failures to archive errors.
pub fn mapDecodeError(err: anyerror) anyerror {
    return switch (err) {
        error.ReadFailed, error.BadGzipHeader, error.WrongGzipChecksum, error.WrongGzipSize, error.InvalidCode, error.InvalidMatch, error.WrongStoredBlockNlen, error.InvalidBlockType, error.InvalidDynamicBlockHeader, error.OversubscribedHuffmanTree, error.IncompleteHuffmanTree, error.MissingEndOfBlockCode => error.CorruptArchive,
        else => err,
    };
}

test "gzip stream through the chain" {
    const testutil = @import("testutil.zig");
    var t = try testutil.Tmp.init();
    defer t.deinit();
    // "hello\n" gzipped by `gzip -n`.
    const gz = [_]u8{ 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0xe7, 0x02, 0x00, 0x20, 0x30, 0x3a, 0x36, 0x06, 0x00, 0x00, 0x00 };
    const p = try t.fixture("h.gz", &gz);
    var file = try Io.Dir.cwd().openFile(testutil.io, p, .{});
    defer file.close(testutil.io);
    var prog: Progress = .init(testutil.io);
    const d = try Decompressed.open(testutil.gpa, testutil.io, file, .gz, &prog);
    defer d.destroy();
    const got = try d.stream().readAlloc(testutil.gpa, 100);
    defer testutil.gpa.free(got);
    try std.testing.expectEqualStrings("hello\n", got);
    try std.testing.expectEqual(@as(u64, gz.len), prog.processed_bytes.load(.monotonic));
}
