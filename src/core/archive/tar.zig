//! tar: a streaming reader (v7, ustar, GNU long names, pax `path`/`size`/
//! `mtime`, base-256 sizes) and a writer (ustar, pax records for long
//! names and huge sizes). The reader pulls from a `Stream`, so the same
//! code reads .tar, .tar.gz, .tar.bz2, .tar.xz and .tar.zst.
const std = @import("std");
const Stream = @import("stream.zig").Stream;

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const EntryKind = enum { file, dir, symlink, hardlink, other };

pub const Header = struct {
    /// Valid until the next `next` call.
    path: []const u8,
    kind: EntryKind,
    size: u64,
    modified_ms: i64,
};

pub const Reader = struct {
    gpa: Allocator,
    src: Stream,
    name: std.ArrayList(u8) = .empty,
    long_name: std.ArrayList(u8) = .empty,
    pax_size: ?u64 = null,
    pax_mtime: ?i64 = null,
    has_long_name: bool = false,
    data_left: u64 = 0,
    pad_left: u64 = 0,
    done: bool = false,

    pub fn init(gpa: Allocator, src: Stream) Reader {
        return .{ .gpa = gpa, .src = src };
    }

    pub fn deinit(r: *Reader) void {
        r.name.deinit(r.gpa);
        r.long_name.deinit(r.gpa);
    }

    /// The next entry header, skipping what is left of the current entry;
    /// null at the end of the archive.
    pub fn next(r: *Reader) !?Header {
        while (!r.done) {
            try r.src.skip(r.data_left + r.pad_left);
            r.data_left = 0;
            r.pad_left = 0;
            var block: [512]u8 = undefined;
            const got = try r.src.readFull(&block);
            if (got == 0) {
                r.done = true;
                return null;
            }
            if (got < 512) return error.CorruptArchive;
            if (std.mem.allEqual(u8, &block, 0)) {
                r.done = true; // the first of two zero blocks
                return null;
            }
            if (!checksumOk(&block)) return error.CorruptArchive;
            const header_size = try parseNumber(block[124..136]);
            const size = r.pax_size orelse header_size;
            r.data_left = size;
            r.pad_left = (512 - size % 512) % 512;
            const flag = block[156];
            switch (flag) {
                'L' => { // GNU long name: the data is the name
                    try r.readMeta(&r.long_name, size);
                    const trimmed = std.mem.sliceTo(r.long_name.items, 0);
                    r.long_name.shrinkRetainingCapacity(trimmed.len);
                    r.has_long_name = true;
                    continue;
                },
                'x' => {
                    var pax: std.ArrayList(u8) = .empty;
                    defer pax.deinit(r.gpa);
                    try r.readMeta(&pax, size);
                    try r.applyPax(pax.items);
                    continue;
                },
                'g', 'K' => { // global pax headers and long link names: not needed
                    continue;
                },
                else => {},
            }
            r.name.clearRetainingCapacity();
            if (r.has_long_name) {
                try r.name.appendSlice(r.gpa, r.long_name.items);
            } else {
                const is_ustar = std.mem.eql(u8, block[257..262], "ustar");
                const prefix = std.mem.sliceTo(block[345..500], 0);
                if (is_ustar and block[262] == 0 and prefix.len > 0) {
                    try r.name.appendSlice(r.gpa, prefix);
                    try r.name.append(r.gpa, '/');
                }
                try r.name.appendSlice(r.gpa, std.mem.sliceTo(block[0..100], 0));
            }
            const mtime_s: i64 = @intCast(@min(try parseNumber(block[136..148]), std.math.maxInt(i64) / 1000));
            const mtime = r.pax_mtime orelse mtime_s * 1000;
            r.has_long_name = false;
            r.pax_size = null;
            r.pax_mtime = null;
            var kind: EntryKind = switch (flag) {
                '0', 0, '7' => .file,
                '5' => .dir,
                '2' => .symlink,
                '1' => .hardlink,
                else => .other,
            };
            if (kind == .file and r.name.items.len > 0 and r.name.items[r.name.items.len - 1] == '/') kind = .dir;
            if (kind != .file) {
                r.pad_left += r.data_left;
                r.data_left = 0;
            }
            return .{ .path = r.name.items, .kind = kind, .size = if (kind == .file) size else 0, .modified_ms = mtime };
        }
        return null;
    }

    fn readMeta(r: *Reader, out: *std.ArrayList(u8), size: u64) !void {
        if (size > 1 << 20) return error.CorruptArchive;
        out.clearRetainingCapacity();
        try out.resize(r.gpa, @intCast(size));
        try r.src.readAll(out.items);
        r.data_left = 0;
    }

    fn applyPax(r: *Reader, data: []const u8) !void {
        var p: usize = 0;
        while (p < data.len) {
            const sp = std.mem.indexOfScalarPos(u8, data, p, ' ') orelse return error.CorruptArchive;
            const len = std.fmt.parseInt(usize, data[p..sp], 10) catch return error.CorruptArchive;
            if (len == 0 or p + len > data.len or data[p + len - 1] != '\n') return error.CorruptArchive;
            const rec = data[sp + 1 .. p + len - 1];
            p += len;
            const eq = std.mem.indexOfScalar(u8, rec, '=') orelse continue;
            const key = rec[0..eq];
            const val = rec[eq + 1 ..];
            if (std.mem.eql(u8, key, "path")) {
                r.long_name.clearRetainingCapacity();
                try r.long_name.appendSlice(r.gpa, val);
                r.has_long_name = true;
            } else if (std.mem.eql(u8, key, "size")) {
                r.pax_size = std.fmt.parseInt(u64, val, 10) catch return error.CorruptArchive;
            } else if (std.mem.eql(u8, key, "mtime")) {
                const whole = val[0 .. std.mem.indexOfScalar(u8, val, '.') orelse val.len];
                const secs = std.fmt.parseInt(i64, whole, 10) catch continue;
                r.pax_mtime = secs *| 1000;
            }
        }
    }

    /// Data of the current entry.
    pub fn read(r: *Reader, buf: []u8) anyerror!usize {
        if (r.data_left == 0) return 0;
        const want: usize = @intCast(@min(buf.len, r.data_left));
        const n = try r.src.read(buf[0..want]);
        if (n == 0) return error.EndOfStream;
        r.data_left -= n;
        return n;
    }

    pub fn stream(r: *Reader) Stream {
        return Stream.of(Reader, r);
    }
};

fn checksumOk(block: *const [512]u8) bool {
    const stored = parseNumber(block[148..156]) catch return false;
    var unsigned: u64 = 0;
    var signed: i64 = 0;
    for (block, 0..) |b, i| {
        const v: u8 = if (i >= 148 and i < 156) ' ' else b;
        unsigned += v;
        signed += @as(i8, @bitCast(v));
    }
    return stored == unsigned or @as(i64, @intCast(stored)) == signed;
}

/// An octal field (spaces and NULs around it) or a GNU base-256 number.
fn parseNumber(field: []const u8) !u64 {
    if (field.len > 0 and field[0] & 0x80 != 0) {
        var v: u64 = field[0] & 0x7F;
        for (field[1..]) |b| {
            if (v > std.math.maxInt(u64) >> 8) return error.CorruptArchive;
            v = (v << 8) | b;
        }
        return v;
    }
    const t = std.mem.trim(u8, field, " \x00");
    if (t.len == 0) return 0;
    return std.fmt.parseInt(u64, t, 8) catch error.CorruptArchive;
}

/// Writes entries to `out` (a file or a compressor).
pub const Writer = struct {
    out: *Io.Writer,

    fn octal(field: []u8, value: u64) void {
        @memset(field, '0');
        field[field.len - 1] = 0;
        var v = value;
        var i = field.len - 1;
        while (i > 0 and v > 0) {
            i -= 1;
            field[i] = '0' + @as(u8, @intCast(v & 7));
            v >>= 3;
        }
    }

    fn header(w: Writer, name: []const u8, size: u64, mtime_s: u64, mode: u32, flag: u8) !void {
        var b: [512]u8 = @splat(0);
        @memcpy(b[0..@min(name.len, 100)], name[0..@min(name.len, 100)]);
        octal(b[100..108], mode);
        octal(b[108..116], 0);
        octal(b[116..124], 0);
        octal(b[124..136], if (size < 0o77777777777) size else 0);
        octal(b[136..148], @min(mtime_s, 0o77777777777));
        b[156] = flag;
        @memcpy(b[257..263], "ustar\x00");
        @memcpy(b[263..265], "00");
        @memset(b[148..156], ' ');
        var sum: u32 = 0;
        for (b) |c| sum += c;
        octal(b[148..155], sum);
        b[155] = ' ';
        try w.out.writeAll(&b);
    }

    fn paxRecord(buf: *std.ArrayList(u8), gpa: Allocator, key: []const u8, val: []const u8) !void {
        // "<len> key=val\n" where len counts itself.
        const body = key.len + val.len + 3;
        var len = body + 1;
        while (std.fmt.count("{d}", .{len}) + body != len) len += 1;
        try buf.print(gpa, "{d} {s}={s}\n", .{ len, key, val });
    }

    /// The header of an entry (`/`-separated `name`); data follows for files.
    pub fn entry(w: Writer, gpa: Allocator, name: []const u8, is_dir: bool, size: u64, mtime_ms: i64) !void {
        const full = if (is_dir) try std.mem.concat(gpa, u8, &.{ name, "/" }) else try gpa.dupe(u8, name);
        defer gpa.free(full);
        const mtime_s: u64 = @intCast(@max(@divFloor(mtime_ms, 1000), 0));
        if (full.len > 100 or size >= 0o77777777777 or !isAscii(full)) {
            var pax: std.ArrayList(u8) = .empty;
            defer pax.deinit(gpa);
            try paxRecord(&pax, gpa, "path", full);
            if (size >= 0o77777777777) {
                var nb: [24]u8 = undefined;
                try paxRecord(&pax, gpa, "size", try std.fmt.bufPrint(&nb, "{d}", .{size}));
            }
            try w.header("././@PaxHeader", pax.items.len, mtime_s, 0o644, 'x');
            try w.out.writeAll(pax.items);
            try w.pad(pax.items.len);
        }
        try w.header(full, if (is_dir) 0 else size, mtime_s, if (is_dir) 0o755 else 0o644, if (is_dir) '5' else '0');
    }

    fn isAscii(s: []const u8) bool {
        for (s) |c| if (c >= 0x80) return false;
        return true;
    }

    /// Zero padding after `size` bytes of data.
    pub fn pad(w: Writer, size: u64) !void {
        const zeros: [512]u8 = @splat(0);
        const n: usize = @intCast((512 - size % 512) % 512);
        try w.out.writeAll(zeros[0..n]);
    }

    pub fn finish(w: Writer) !void {
        const zeros: [1024]u8 = @splat(0);
        try w.out.writeAll(&zeros);
    }
};

test "tar write then read, long and unicode names" {
    const gpa = std.testing.allocator;
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w: Writer = .{ .out = &aw.writer };
    var long_buf: [126]u8 = undefined;
    @memcpy(long_buf[0..2], "d/");
    @memset(long_buf[2..122], 'x');
    @memcpy(long_buf[122..], ".txt");
    const long: []const u8 = &long_buf;
    try w.entry(gpa, "d", true, 0, 1_700_000_000_000);
    try w.entry(gpa, long, false, 5, 1_700_000_000_000);
    try aw.writer.writeAll("hello");
    try w.pad(5);
    try w.entry(gpa, "d/名前.txt", false, 0, 0);
    try w.finish();

    const SliceStream = @import("stream.zig").SliceStream;
    var s: SliceStream = .{ .data = aw.written() };
    var r: Reader = .init(gpa, s.stream());
    defer r.deinit();
    const h1 = (try r.next()).?;
    try std.testing.expectEqualStrings("d/", h1.path);
    try std.testing.expectEqual(EntryKind.dir, h1.kind);
    const h2 = (try r.next()).?;
    try std.testing.expectEqualStrings(long, h2.path);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), h2.modified_ms);
    var buf: [16]u8 = undefined;
    const n = try r.stream().readFull(&buf);
    try std.testing.expectEqualStrings("hello", buf[0..n]);
    const h3 = (try r.next()).?;
    try std.testing.expectEqualStrings("d/名前.txt", h3.path);
    try std.testing.expect(try r.next() == null);
}

test "tar numbers" {
    try std.testing.expectEqual(@as(u64, 0o755), try parseNumber("0000755 \x00"));
    try std.testing.expectEqual(@as(u64, 0x1_0000_0000), try parseNumber(&.{ 0x80, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0 }));
}
