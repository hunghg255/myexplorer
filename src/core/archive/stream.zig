//! The byte pipes every format reader is built from. A `Stream` is a
//! pull source (`read` returns 0 at the end); `IoAdapter` turns one into a
//! buffered `std.Io.Reader` for decoders that want `takeByte`, and
//! `fromIo` goes the other way. `FileRange` reads a window of a file with
//! positional reads, so several entries of one archive can be open at once.
const std = @import("std");

const Io = std.Io;

pub const Stream = struct {
    ptr: *anyopaque,
    readFn: *const fn (ptr: *anyopaque, buf: []u8) anyerror!usize,

    /// Up to `buf.len` bytes; 0 only at the end of the stream.
    pub fn read(s: Stream, buf: []u8) anyerror!usize {
        if (buf.len == 0) return 0;
        return s.readFn(s.ptr, buf);
    }

    /// Fills `buf` completely or fails with error.EndOfStream.
    pub fn readAll(s: Stream, buf: []u8) anyerror!void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try s.read(buf[got..]);
            if (n == 0) return error.EndOfStream;
            got += n;
        }
    }

    /// Reads as much as fits in `buf`; short only at the end of the stream.
    pub fn readFull(s: Stream, buf: []u8) anyerror!usize {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try s.read(buf[got..]);
            if (n == 0) break;
            got += n;
        }
        return got;
    }

    /// Skips `n` bytes (error.EndOfStream when shorter).
    pub fn skip(s: Stream, n: u64) anyerror!void {
        var buf: [4096]u8 = undefined;
        var left = n;
        while (left > 0) {
            const want: usize = @intCast(@min(left, buf.len));
            const got = try s.read(buf[0..want]);
            if (got == 0) return error.EndOfStream;
            left -= got;
        }
    }

    /// Reads to the end into a new slice, failing past `limit` bytes.
    pub fn readAlloc(s: Stream, gpa: std.mem.Allocator, limit: usize) anyerror![]u8 {
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        while (true) {
            try list.ensureUnusedCapacity(gpa, 16 * 1024);
            const room = list.unusedCapacitySlice();
            const n = try s.read(room);
            if (n == 0) break;
            list.items.len += n;
            if (list.items.len > limit) return error.StreamTooLong;
        }
        return list.toOwnedSlice(gpa);
    }

    /// A stream over `T` whose `read(*T, []u8) !usize` does the work.
    pub fn of(comptime T: type, ptr: *T) Stream {
        const gen = struct {
            fn readOpaque(p: *anyopaque, buf: []u8) anyerror!usize {
                const self: *T = @ptrCast(@alignCast(p));
                return self.read(buf);
            }
        };
        return .{ .ptr = ptr, .readFn = gen.readOpaque };
    }
};

/// A stream over a fixed slice (tests, in-memory headers).
pub const SliceStream = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn read(s: *SliceStream, buf: []u8) anyerror!usize {
        const n = @min(buf.len, s.data.len - s.pos);
        @memcpy(buf[0..n], s.data[s.pos..][0..n]);
        s.pos += n;
        return n;
    }

    pub fn stream(s: *SliceStream) Stream {
        return Stream.of(SliceStream, s);
    }
};

/// Bytes `[start, end)` of an open file, by positional reads.
pub const FileRange = struct {
    file: Io.File,
    io: Io,
    pos: u64,
    end: u64,

    pub fn init(file: Io.File, io: Io, start: u64, len: u64) FileRange {
        return .{ .file = file, .io = io, .pos = start, .end = start +| len };
    }

    pub fn read(r: *FileRange, buf: []u8) anyerror!usize {
        if (r.pos >= r.end) return 0;
        const want: usize = @intCast(@min(buf.len, r.end - r.pos));
        const n = try r.file.readPositional(r.io, &.{buf[0..want]}, r.pos);
        if (n == 0) return error.EndOfStream; // the file is shorter than its header says
        r.pos += n;
        return n;
    }

    pub fn stream(r: *FileRange) Stream {
        return Stream.of(FileRange, r);
    }
};

/// At most `left` bytes of another stream.
pub const Limited = struct {
    inner: Stream,
    left: u64,

    pub fn read(l: *Limited, buf: []u8) anyerror!usize {
        if (l.left == 0) return 0;
        const want: usize = @intCast(@min(buf.len, l.left));
        const n = try l.inner.read(buf[0..want]);
        if (n == 0) return error.EndOfStream;
        l.left -= n;
        return n;
    }

    pub fn stream(l: *Limited) Stream {
        return Stream.of(Limited, l);
    }
};

/// Counts the bytes that pass and checks their CRC-32 at the end.
pub const CrcCheck = struct {
    inner: Stream,
    crc: std.hash.Crc32 = .init(),
    expected: ?u32,
    /// Bytes still expected (null: unknown).
    left: ?u64,

    pub fn read(c: *CrcCheck, buf: []u8) anyerror!usize {
        const n = try c.inner.read(buf);
        c.crc.update(buf[0..n]);
        if (c.left) |*l| {
            if (n > l.*) return error.CorruptArchive;
            l.* -= n;
        }
        if (n == 0) {
            if (c.left) |l| if (l != 0) return error.EndOfStream;
            if (c.expected) |e| if (c.crc.final() != e) return error.ChecksumMismatch;
        }
        return n;
    }

    pub fn stream(c: *CrcCheck) Stream {
        return Stream.of(CrcCheck, c);
    }
};

/// A `Stream` seen as a buffered `std.Io.Reader`. The error behind a
/// `ReadFailed` is kept in `err`.
pub const IoAdapter = struct {
    interface: Io.Reader,
    src: Stream,
    err: ?anyerror = null,

    pub fn init(src: Stream, buffer: []u8) IoAdapter {
        return .{
            .src = src,
            .interface = .{ .vtable = &vtable, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    const vtable: Io.Reader.VTable = .{ .stream = streamFn };

    fn streamFn(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const a: *IoAdapter = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = a.src.read(dest) catch |e| {
            a.err = e;
            return error.ReadFailed;
        };
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }
};

/// A `std.Io.Reader` (a std decompressor's output) seen as a `Stream`.
/// `err_of` finds the real error behind `ReadFailed`, when known.
pub const FromIo = struct {
    reader: *Io.Reader,
    err_of: ?*const ?anyerror = null,

    pub fn read(f: *FromIo, buf: []u8) anyerror!usize {
        return f.reader.readSliceShort(buf) catch |e| {
            if (f.err_of) |p| if (p.*) |inner| return inner;
            return e;
        };
    }

    pub fn stream(f: *FromIo) Stream {
        return Stream.of(FromIo, f);
    }
};

/// Little-endian integer at `off` in `b`.
pub fn le(comptime T: type, b: []const u8, off: usize) T {
    return std.mem.readInt(T, b[off..][0..@sizeOf(T)], .little);
}

test "slice, limited and crc streams" {
    var s: SliceStream = .{ .data = "hello world" };
    var l: Limited = .{ .inner = s.stream(), .left = 5 };
    var c: CrcCheck = .{ .inner = l.stream(), .expected = std.hash.Crc32.hash("hello"), .left = 5 };
    const got = try c.stream().readAlloc(std.testing.allocator, 100);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("hello", got);

    var s2: SliceStream = .{ .data = "hello" };
    var c2: CrcCheck = .{ .inner = s2.stream(), .expected = 1, .left = null };
    var buf: [16]u8 = undefined;
    _ = try c2.stream().read(&buf);
    try std.testing.expectError(error.ChecksumMismatch, c2.stream().read(&buf));
}

test "io adapter round trip" {
    var s: SliceStream = .{ .data = "abcdef" };
    var buf: [4]u8 = undefined;
    var a: IoAdapter = .init(s.stream(), &buf);
    try std.testing.expectEqual(@as(u8, 'a'), try a.interface.takeByte());
    var f: FromIo = .{ .reader = &a.interface };
    var out: [10]u8 = undefined;
    const n = try f.stream().readFull(&out);
    try std.testing.expectEqualStrings("bcdef", out[0..n]);
}
