//! ZIP reading: the central directory (ZIP64, UTF-8 flag, Info-ZIP Unicode
//! path, legacy code pages, extended timestamps, WinZip AES records) and
//! one entry as a stream: stored, deflate, bzip2, LZMA and zstd data, under
//! ZipCrypto or WinZip AES, with its CRC checked at the end.
const std = @import("std");
const names = @import("names.zig");
const st = @import("stream.zig");
const crypto = @import("zip_crypto.zig");
const bzip2 = @import("bzip2.zig");
const lzma = @import("lzma.zig");
const codepage = @import("../../platform/win32/codepage.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stream = st.Stream;
const le = st.le;
const flate = std.compress.flate;

pub const Record = struct {
    /// UTF-8 name as stored (not normalized).
    name: []const u8,
    method: u16,
    flags: u16,
    crc: u32,
    csize: u64,
    usize: u64,
    local_offset: u64,
    modified_ms: i64,
    is_dir: bool,
    aes: ?Aes = null,

    pub const Aes = struct { strength: crypto.Strength, method: u16, version: u16 };

    pub fn encrypted(r: Record) bool {
        return r.flags & 1 != 0;
    }

    /// The compression method behind any AES wrapping.
    pub fn realMethod(r: Record) u16 {
        return if (r.aes) |a| a.method else r.method;
    }
};

const eocd_sig = 0x06054b50;
const cd_sig = 0x02014b50;
const local_sig = 0x04034b50;

/// The central directory of the open zip `file`; strings live in `arena`.
pub fn readCentral(arena: Allocator, io: Io, file: Io.File) ![]Record {
    const size = try file.length(io);
    if (size < 22) return error.CorruptArchive;
    const tail_len: usize = @intCast(@min(size, 22 + 65535 + 20));
    const tail = try arena.alloc(u8, tail_len);
    try readAt(io, file, tail, size - tail_len);
    var at: usize = tail_len - 22;
    const eocd = while (true) : (at -= 1) {
        if (le(u32, tail, at) == eocd_sig) break at;
        if (at == 0) return error.CorruptArchive;
    };
    var count: u64 = le(u16, tail, eocd + 10);
    var cd_size: u64 = le(u32, tail, eocd + 12);
    var cd_offset: u64 = le(u32, tail, eocd + 16);
    if ((count == 0xFFFF or cd_size == 0xFFFF_FFFF or cd_offset == 0xFFFF_FFFF) and eocd >= 20 and le(u32, tail, eocd - 20) == 0x07064b50) {
        const z64_off = le(u64, tail, eocd - 20 + 8);
        var z: [56]u8 = undefined;
        try readAt(io, file, &z, z64_off);
        if (le(u32, &z, 0) != 0x06064b50) return error.CorruptArchive;
        count = le(u64, &z, 32);
        cd_size = le(u64, &z, 40);
        cd_offset = le(u64, &z, 48);
    }
    if (cd_offset +| cd_size > size or cd_size > 1 << 31) return error.CorruptArchive;
    const cd = try arena.alloc(u8, @intCast(cd_size));
    try readAt(io, file, cd, cd_offset);

    var out: std.ArrayList(Record) = try .initCapacity(arena, @intCast(@min(count, cd_size / 46)));
    var p: usize = 0;
    while (p + 46 <= cd.len and le(u32, cd, p) == cd_sig) {
        const name_len = le(u16, cd, p + 28);
        const extra_len = le(u16, cd, p + 30);
        const comment_len = le(u16, cd, p + 32);
        const end = p + 46 + name_len + extra_len + comment_len;
        if (end > cd.len) return error.CorruptArchive;
        const raw_name = cd[p + 46 ..][0..name_len];
        const extra = cd[p + 46 + name_len ..][0..extra_len];
        var r: Record = .{
            .name = "",
            .flags = le(u16, cd, p + 8),
            .method = le(u16, cd, p + 10),
            .crc = le(u32, cd, p + 16),
            .csize = le(u32, cd, p + 20),
            .usize = le(u32, cd, p + 24),
            .local_offset = le(u32, cd, p + 42),
            .modified_ms = names.dosToUnixMs(le(u16, cd, p + 14), le(u16, cd, p + 12), 0),
            .is_dir = false,
        };
        const unicode = try parseExtra(&r, extra);
        r.name = try decodeName(arena, raw_name, r.flags, unicode);
        const ext_attr = le(u32, cd, p + 38);
        const last = if (r.name.len > 0) r.name[r.name.len - 1] else 0;
        r.is_dir = last == '/' or last == '\\' or (ext_attr & 0x10 != 0 and r.usize == 0 and cd[p + 5] == 0);
        try out.append(arena, r);
        p = end;
    }
    return out.items;
}

fn readAt(io: Io, file: Io.File, buf: []u8, offset: u64) !void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = try file.readPositional(io, &.{buf[got..]}, offset + got);
        if (n == 0) return error.CorruptArchive;
        got += n;
    }
}

/// Applies ZIP64 sizes, AES info and extended times; returns an Info-ZIP
/// Unicode path when present.
fn parseExtra(r: *Record, extra: []const u8) !?[]const u8 {
    var unicode: ?[]const u8 = null;
    var p: usize = 0;
    while (p + 4 <= extra.len) {
        const id = le(u16, extra, p);
        const len = le(u16, extra, p + 2);
        if (p + 4 + len > extra.len) break;
        const d = extra[p + 4 ..][0..len];
        switch (id) {
            0x0001 => {
                var q: usize = 0;
                if (r.usize == 0xFFFF_FFFF and q + 8 <= d.len) {
                    r.usize = le(u64, d, q);
                    q += 8;
                }
                if (r.csize == 0xFFFF_FFFF and q + 8 <= d.len) {
                    r.csize = le(u64, d, q);
                    q += 8;
                }
                if (r.local_offset == 0xFFFF_FFFF and q + 8 <= d.len) r.local_offset = le(u64, d, q);
            },
            0x9901 => if (d.len >= 7) {
                const s = d[4];
                if (s < 1 or s > 3) return error.CorruptArchive;
                r.aes = .{ .strength = @fromBackingInt(s), .method = le(u16, d, 5), .version = le(u16, d, 0) };
            },
            0x5455 => if (d.len >= 5 and d[0] & 1 != 0) {
                r.modified_ms = @as(i64, le(i32, d, 1)) * 1000;
            },
            0x7075 => if (d.len > 5 and d[0] == 1) {
                unicode = d[5..];
            },
            else => {},
        }
        p += 4 + len;
    }
    return unicode;
}

/// The UTF-8 flag, then the Unicode path field, then valid UTF-8, then
/// GB18030/Big5/Shift-JIS on Windows, then CP437.
fn decodeName(arena: Allocator, raw: []const u8, flags: u16, unicode: ?[]const u8) ![]const u8 {
    if (flags & 0x800 != 0) return arena.dupe(u8, raw);
    if (unicode) |u| if (std.unicode.utf8ValidateSlice(u)) return arena.dupe(u8, u);
    if (std.unicode.utf8ValidateSlice(raw)) return arena.dupe(u8, raw);
    if (codepage.legacyToUtf8(arena, raw)) |s| return s;
    return names.cp437ToUtf8(arena, raw);
}

/// One entry's data as a stream. Heap-allocated (windows and buffers);
/// `destroy` it.
pub const EntryReader = struct {
    gpa: Allocator,
    range: st.FileRange,
    zc: crypto.ZipCryptoReader = undefined,
    aes: crypto.AesReader = undefined,
    adapter: st.IoAdapter = undefined,
    adapter_buf: [64 * 1024]u8 = undefined,
    inflate: flate.Decompress = undefined,
    window: []u8 = &.{},
    from_io: st.FromIo = undefined,
    bz: ?bzip2.Decoder = null,
    lz: ?lzma.Lzma = null,
    zstd: ?std.compress.zstd.Decompress = null,
    limited: st.Limited = undefined,
    crc: st.CrcCheck = undefined,

    pub fn stream(r: *EntryReader) Stream {
        return r.crc.stream();
    }

    pub fn destroy(r: *EntryReader) void {
        if (r.bz) |*b| b.deinit();
        if (r.lz) |*l| l.deinit();
        r.gpa.free(r.window);
        r.gpa.destroy(r);
    }
};

/// Opens `rec` of the zip `file`. error.PasswordRequired for encrypted
/// entries without a password, error.InvalidPassword when it is wrong.
pub fn openEntry(gpa: Allocator, io: Io, file: Io.File, rec: Record, password: ?[]const u8) !*EntryReader {
    var local: [30]u8 = undefined;
    try readAt(io, file, &local, rec.local_offset);
    if (le(u32, &local, 0) != local_sig) return error.CorruptArchive;
    const data_off = rec.local_offset + 30 + le(u16, &local, 26) + le(u16, &local, 28);

    const r = try gpa.create(EntryReader);
    r.* = .{ .gpa = gpa, .range = .init(file, io, data_off, rec.csize) };
    errdefer r.destroy();
    var raw = r.range.stream();
    var crc_expected: ?u32 = rec.crc;
    if (rec.encrypted()) {
        const pw = password orelse return error.PasswordRequired;
        if (pw.len == 0) return error.PasswordRequired;
        if (rec.method == 99) {
            const a = rec.aes orelse return error.CorruptArchive;
            r.aes = try crypto.AesReader.init(raw, a.strength, pw, rec.csize);
            raw = Stream.of(crypto.AesReader, &r.aes);
            if (a.version == 2) crc_expected = null; // AE-2 stores no CRC
        } else {
            if (rec.flags & 0x40 != 0) return error.UnsupportedMethod; // strong encryption
            var header: [12]u8 = undefined;
            try raw.readAll(&header);
            const check: u8 = if (rec.flags & 0x8 != 0) @truncate(le(u16, &local, 10) >> 8) else @truncate(rec.crc >> 24);
            r.zc = .{ .inner = raw, .keys = try crypto.zipCryptoStart(pw, &header, check) };
            raw = Stream.of(crypto.ZipCryptoReader, &r.zc);
        }
    }
    const data: Stream = switch (rec.realMethod()) {
        0 => raw,
        8 => blk: {
            r.adapter = .init(raw, &r.adapter_buf);
            r.window = try gpa.alloc(u8, flate.max_window_len);
            r.inflate = .init(&r.adapter.interface, .raw, r.window);
            r.from_io = .{ .reader = &r.inflate.reader, .err_of = &r.adapter.err };
            break :blk r.from_io.stream();
        },
        12 => blk: {
            r.adapter = .init(raw, &r.adapter_buf);
            r.bz = .init(gpa, &r.adapter.interface);
            break :blk Stream.of(bzip2.Decoder, &r.bz.?);
        },
        14 => blk: {
            r.adapter = .init(raw, &r.adapter_buf);
            const in = &r.adapter.interface;
            var hdr: [9]u8 = undefined;
            try in.readSliceAll(&hdr); // version (2), props size (2), props (5)
            if (le(u16, &hdr, 2) != 5) return error.CorruptArchive;
            r.lz = try lzma.Lzma.init(gpa, in, hdr[4..9], rec.usize);
            break :blk Stream.of(lzma.Lzma, &r.lz.?);
        },
        93 => blk: {
            r.adapter = .init(raw, &r.adapter_buf);
            const zstd = std.compress.zstd;
            r.window = try gpa.alloc(u8, zstd.default_window_len + zstd.block_size_max);
            r.zstd = .init(&r.adapter.interface, r.window, .{});
            r.from_io = .{ .reader = &r.zstd.?.reader, .err_of = &r.adapter.err };
            break :blk r.from_io.stream();
        },
        else => return error.UnsupportedMethod,
    };
    r.limited = .{ .inner = data, .left = rec.usize };
    r.crc = .{ .inner = r.limited.stream(), .expected = crc_expected, .left = rec.usize };
    return r;
}

test "zip fixtures: methods and encryption" {
    const testutil = @import("testutil.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var t = try testutil.Tmp.init();
    defer t.deinit();
    const note = try testutil.gen(gpa, 5000);
    defer gpa.free(note);
    const g3 = try testutil.gen(gpa, 3000);
    defer gpa.free(g3);
    const Case = struct { file: []const u8, data: []const u8, entry: []const u8, want: []const u8, pw: ?[]const u8 };
    const cases = [_]Case{
        .{ .file = "aes256.zip", .data = @embedFile("testdata/aes256.zip"), .entry = "sub/note.md", .want = note, .pw = "secret" },
        .{ .file = "aes128.zip", .data = @embedFile("testdata/aes128.zip"), .entry = "hello.txt", .want = "Hello, AES!\n", .pw = "secret" },
        .{ .file = "zc.zip", .data = @embedFile("testdata/zc.zip"), .entry = "note.md", .want = note, .pw = "secret" },
        .{ .file = "zc0.zip", .data = @embedFile("testdata/zc0.zip"), .entry = "hello.txt", .want = "Hello, ZipCrypto!\n", .pw = "secret" },
        .{ .file = "bzip2.zip", .data = @embedFile("testdata/bzip2.zip"), .entry = "b.txt", .want = g3, .pw = null },
        .{ .file = "lzma.zip", .data = @embedFile("testdata/lzma.zip"), .entry = "l.txt", .want = g3, .pw = null },
    };
    for (cases) |c| {
        const p = try t.fixture(c.file, c.data);
        var file = try Io.Dir.cwd().openFile(io, p, .{});
        defer file.close(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const recs = try readCentral(arena.allocator(), io, file);
        const rec = for (recs) |rc| {
            if (std.mem.eql(u8, rc.name, c.entry)) break rc;
        } else return error.TestUnexpectedResult;
        const er = try openEntry(gpa, io, file, rec, c.pw);
        defer er.destroy();
        const got = try er.stream().readAlloc(gpa, 1 << 20);
        defer gpa.free(got);
        try std.testing.expectEqualSlices(u8, c.want, got);
        if (c.pw != null) {
            try std.testing.expectError(error.PasswordRequired, openEntry(gpa, io, file, rec, null));
            if (openEntry(gpa, io, file, rec, "wrong")) |bad| {
                defer bad.destroy();
                // ZipCrypto's one-byte check passes 1 time in 256; the CRC catches it.
                if (bad.stream().readAlloc(gpa, 1 << 20)) |x| {
                    gpa.free(x);
                    return error.TestUnexpectedResult;
                } else |_| {}
            } else |e| try std.testing.expectEqual(error.InvalidPassword, e);
        }
    }
}
