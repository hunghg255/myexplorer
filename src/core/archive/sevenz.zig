//! The 7z container (7zFormat.txt): signature header, packed and encoded
//! (and encrypted) headers, folders with their coders and bind pairs,
//! substreams, and file records (names, empty streams, times,
//! attributes). Folder data is decoded by sevenz_decode.zig.
const std = @import("std");
const decode = @import("sevenz_decode.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const signature = [6]u8{ '7', 'z', 0xBC, 0xAF, 0x27, 0x1C };

const Id = struct {
    const end = 0x00;
    const header = 0x01;
    const archive_properties = 0x02;
    const additional_streams = 0x03;
    const main_streams = 0x04;
    const files_info = 0x05;
    const pack_info = 0x06;
    const unpack_info = 0x07;
    const substreams_info = 0x08;
    const size = 0x09;
    const crc = 0x0A;
    const folder = 0x0B;
    const coders_unpack_size = 0x0C;
    const num_unpack_stream = 0x0D;
    const empty_stream = 0x0E;
    const empty_file = 0x0F;
    const name = 0x11;
    const mtime = 0x14;
    const win_attributes = 0x15;
    const encoded_header = 0x17;
    const dummy = 0x19;
};

pub const Coder = struct {
    id: []const u8,
    num_in: u32,
    num_out: u32,
    props: []const u8,
};

pub const BindPair = struct { in: u32, out: u32 };

pub const Folder = struct {
    coders: []Coder,
    bind_pairs: []BindPair,
    /// In-stream indices fed by pack streams, in pack-stream order.
    packed_streams: []u32,
    /// One size per coder out-stream.
    unpack_sizes: []u64,
    crc: ?u32 = null,
    /// Index of this folder's first pack stream.
    first_pack: u32 = 0,
    num_substreams: u64 = 1,

    /// The out-stream no bind pair consumes: the folder's output.
    pub fn mainOut(f: Folder) ?u32 {
        var total: u32 = 0;
        for (f.coders) |c| total += c.num_out;
        outer: for (0..total) |i| {
            for (f.bind_pairs) |bp| if (bp.out == i) continue :outer;
            return @intCast(i);
        }
        return null;
    }

    pub fn unpackSize(f: Folder) u64 {
        const m = f.mainOut() orelse return 0;
        return if (m < f.unpack_sizes.len) f.unpack_sizes[m] else 0;
    }

    pub fn isEncrypted(f: Folder) bool {
        for (f.coders) |c| if (std.mem.eql(u8, c.id, &decode.id_aes)) return true;
        return false;
    }
};

pub const File = struct {
    name: []const u8,
    is_dir: bool,
    has_stream: bool,
    size: u64 = 0,
    crc: ?u32 = null,
    modified_ms: i64 = 0,
    folder: u32 = 0,
    offset: u64 = 0,
};

pub const Archive = struct {
    /// Absolute file offset of each pack stream, and its size.
    pack_offsets: []u64,
    pack_sizes: []u64,
    folders: []Folder,
    files: []File,
    /// The header itself was encrypted.
    header_encrypted: bool = false,

    pub fn anyEncrypted(a: Archive) bool {
        for (a.folders) |f| if (f.isEncrypted()) return true;
        return false;
    }
};

/// Bytes of a header being parsed.
const Cursor = struct {
    buf: []const u8,
    pos: usize = 0,

    fn byte(c: *Cursor) !u8 {
        if (c.pos >= c.buf.len) return error.CorruptArchive;
        c.pos += 1;
        return c.buf[c.pos - 1];
    }

    fn bytes(c: *Cursor, n: u64) ![]const u8 {
        if (n > c.buf.len - c.pos) return error.CorruptArchive;
        const s = c.buf[c.pos..][0..@intCast(n)];
        c.pos += @intCast(n);
        return s;
    }

    fn number(c: *Cursor) !u64 {
        const first = try c.byte();
        var mask: u8 = 0x80;
        var value: u64 = 0;
        for (0..8) |i| {
            if (first & mask == 0) {
                const high: u64 = first & (mask -% 1);
                return value + (high << @intCast(i * 8));
            }
            value |= @as(u64, try c.byte()) << @intCast(i * 8);
            mask >>= 1;
        }
        return value;
    }

    fn count(c: *Cursor, max: u64) !u32 {
        const n = try c.number();
        if (n > max) return error.CorruptArchive;
        return @intCast(n);
    }

    fn u32le(c: *Cursor) !u32 {
        return std.mem.readInt(u32, (try c.bytes(4))[0..4], .little);
    }

    fn u64le(c: *Cursor) !u64 {
        return std.mem.readInt(u64, (try c.bytes(8))[0..8], .little);
    }

    fn bits(c: *Cursor, arena: Allocator, n: usize) ![]bool {
        const out = try arena.alloc(bool, n);
        var b: u8 = 0;
        for (out, 0..) |*o, i| {
            if (i % 8 == 0) b = try c.byte();
            o.* = b & (@as(u8, 0x80) >> @intCast(i % 8)) != 0;
        }
        return out;
    }

    /// "AllAreDefined" byte then a bit vector when not all are.
    fn defined(c: *Cursor, arena: Allocator, n: usize) ![]bool {
        if (try c.byte() != 0) {
            const out = try arena.alloc(bool, n);
            @memset(out, true);
            return out;
        }
        return c.bits(arena, n);
    }

    fn digests(c: *Cursor, arena: Allocator, n: usize) ![]?u32 {
        const def = try c.defined(arena, n);
        const out = try arena.alloc(?u32, n);
        for (out, def) |*o, d| o.* = if (d) try c.u32le() else null;
        return out;
    }
};

const limit_items = 1 << 24;

const Streams = struct {
    pack_pos: u64 = 0,
    pack_sizes: []u64 = &.{},
    folders: []Folder = &.{},
    /// Substream sizes and CRCs over all folders, in order.
    sub_sizes: []u64 = &.{},
    sub_crcs: []?u32 = &.{},
};

fn readStreams(arena: Allocator, c: *Cursor) !Streams {
    var s: Streams = .{};
    var have_sub = false;
    while (true) {
        switch (try c.byte()) {
            Id.end => break,
            Id.pack_info => try readPackInfo(arena, c, &s),
            Id.unpack_info => try readUnpackInfo(arena, c, &s),
            Id.substreams_info => {
                try readSubstreams(arena, c, &s);
                have_sub = true;
            },
            else => return error.CorruptArchive,
        }
    }
    if (!have_sub) {
        s.sub_sizes = try arena.alloc(u64, s.folders.len);
        s.sub_crcs = try arena.alloc(?u32, s.folders.len);
        for (s.folders, s.sub_sizes, s.sub_crcs) |f, *sz, *cr| {
            sz.* = f.unpackSize();
            cr.* = f.crc;
        }
    }
    var first: u32 = 0;
    for (s.folders) |*f| {
        f.first_pack = first;
        first += @intCast(f.packed_streams.len);
    }
    if (first > s.pack_sizes.len) return error.CorruptArchive;
    return s;
}

fn readPackInfo(arena: Allocator, c: *Cursor, s: *Streams) !void {
    s.pack_pos = try c.number();
    const n = try c.count(limit_items);
    s.pack_sizes = try arena.alloc(u64, n);
    @memset(s.pack_sizes, 0);
    while (true) {
        switch (try c.byte()) {
            Id.end => break,
            Id.size => for (s.pack_sizes) |*p| {
                p.* = try c.number();
            },
            Id.crc => _ = try c.digests(arena, n),
            else => return error.CorruptArchive,
        }
    }
}

fn readUnpackInfo(arena: Allocator, c: *Cursor, s: *Streams) !void {
    if (try c.byte() != Id.folder) return error.CorruptArchive;
    const n = try c.count(limit_items);
    if (try c.byte() != 0) return error.Unsupported; // external folders
    s.folders = try arena.alloc(Folder, n);
    for (s.folders) |*f| f.* = try readFolder(arena, c);
    if (try c.byte() != Id.coders_unpack_size) return error.CorruptArchive;
    for (s.folders) |*f| for (f.unpack_sizes) |*u| {
        u.* = try c.number();
    };
    while (true) {
        switch (try c.byte()) {
            Id.end => break,
            Id.crc => {
                const d = try c.digests(arena, n);
                for (s.folders, d) |*f, x| f.crc = x;
            },
            else => return error.CorruptArchive,
        }
    }
}

fn readFolder(arena: Allocator, c: *Cursor) !Folder {
    const n_coders = try c.count(32);
    if (n_coders == 0) return error.CorruptArchive;
    const coders = try arena.alloc(Coder, n_coders);
    var total_in: u32 = 0;
    var total_out: u32 = 0;
    for (coders) |*cd| {
        const flags = try c.byte();
        if (flags & 0x80 != 0) return error.Unsupported; // alternative methods
        cd.id = try c.bytes(flags & 0x0F);
        cd.num_in = 1;
        cd.num_out = 1;
        if (flags & 0x10 != 0) {
            cd.num_in = try c.count(32);
            cd.num_out = try c.count(32);
        }
        cd.props = if (flags & 0x20 != 0) try c.bytes(try c.number()) else "";
        total_in += cd.num_in;
        total_out += cd.num_out;
    }
    if (total_out == 0) return error.CorruptArchive;
    const bind_pairs = try arena.alloc(BindPair, total_out - 1);
    for (bind_pairs) |*bp| bp.* = .{ .in = try c.count(total_in), .out = try c.count(total_out) };
    if (total_in < bind_pairs.len) return error.CorruptArchive;
    const n_packed = total_in - @as(u32, @intCast(bind_pairs.len));
    const packed_streams = try arena.alloc(u32, n_packed);
    if (n_packed == 1) {
        packed_streams[0] = for (0..total_in) |i| {
            const bound = for (bind_pairs) |bp| {
                if (bp.in == i) break true;
            } else false;
            if (!bound) break @intCast(i);
        } else return error.CorruptArchive;
    } else for (packed_streams) |*p| {
        p.* = try c.count(total_in);
    }
    return .{
        .coders = coders,
        .bind_pairs = bind_pairs,
        .packed_streams = packed_streams,
        .unpack_sizes = try arena.alloc(u64, total_out),
    };
}

fn readSubstreams(arena: Allocator, c: *Cursor, s: *Streams) !void {
    var id = try c.byte();
    if (id == Id.num_unpack_stream) {
        for (s.folders) |*f| f.num_substreams = try c.count(limit_items);
        id = try c.byte();
    }
    var total: u64 = 0;
    for (s.folders) |f| total += f.num_substreams;
    if (total > limit_items) return error.CorruptArchive;
    s.sub_sizes = try arena.alloc(u64, @intCast(total));
    s.sub_crcs = try arena.alloc(?u32, @intCast(total));
    @memset(s.sub_crcs, null);
    var k: usize = 0;
    for (s.folders) |f| {
        if (f.num_substreams == 0) continue;
        var sum: u64 = 0;
        for (1..@intCast(f.num_substreams)) |_| {
            const sz = if (id == Id.size) try c.number() else 0;
            s.sub_sizes[k] = sz;
            sum +%= sz;
            k += 1;
        }
        const whole = f.unpackSize();
        if (sum > whole) return error.CorruptArchive;
        s.sub_sizes[k] = whole - sum;
        k += 1;
    }
    if (id == Id.size) id = try c.byte();
    // CRCs: listed for every substream except single-substream folders with a folder CRC.
    var unknown: usize = 0;
    for (s.folders) |f| {
        if (!(f.num_substreams == 1 and f.crc != null)) unknown += @intCast(f.num_substreams);
    }
    while (id != Id.end) : (id = try c.byte()) {
        if (id != Id.crc) return error.CorruptArchive;
        const d = try c.digests(arena, unknown);
        var di: usize = 0;
        k = 0;
        for (s.folders) |f| {
            if (f.num_substreams == 1 and f.crc != null) {
                s.sub_crcs[k] = f.crc;
                k += 1;
                continue;
            }
            for (0..@intCast(f.num_substreams)) |_| {
                s.sub_crcs[k] = d[di];
                di += 1;
                k += 1;
            }
        }
    }
    k = 0;
    for (s.folders) |f| {
        if (f.num_substreams == 1 and f.crc != null) s.sub_crcs[k] = f.crc;
        k += @intCast(f.num_substreams);
    }
}

fn readFiles(arena: Allocator, c: *Cursor, s: Streams) ![]File {
    const n = try c.count(limit_items);
    const files = try arena.alloc(File, n);
    for (files) |*f| f.* = .{ .name = "", .is_dir = false, .has_stream = true };
    var empty_stream: []bool = &.{};
    var empty_file: []bool = &.{};
    var attrs: []?u32 = &.{};
    while (true) {
        const id = try c.byte();
        if (id == Id.end) break;
        const size = try c.number();
        var p: Cursor = .{ .buf = try c.bytes(size) };
        switch (id) {
            Id.empty_stream => empty_stream = try p.bits(arena, n),
            Id.empty_file => {
                var n_empty: usize = 0;
                for (empty_stream) |e| n_empty += @intFromBool(e);
                empty_file = try p.bits(arena, n_empty);
            },
            Id.name => {
                if (try p.byte() != 0) return error.Unsupported;
                for (files) |*f| f.name = try readName(arena, &p);
            },
            Id.mtime => {
                const def = try p.defined(arena, n);
                if (try p.byte() != 0) return error.Unsupported;
                for (files, def) |*f, d| if (d) {
                    f.modified_ms = filetimeToMs(try p.u64le());
                };
            },
            Id.win_attributes => {
                const def = try p.defined(arena, n);
                if (try p.byte() != 0) return error.Unsupported;
                attrs = try arena.alloc(?u32, n);
                for (attrs, def) |*a, d| a.* = if (d) try p.u32le() else null;
            },
            else => {}, // times we do not show, anti items, padding
        }
    }
    var empty_i: usize = 0;
    var sub: usize = 0;
    var folder: u32 = 0;
    var in_folder: u64 = 0;
    var offset: u64 = 0;
    for (files, 0..) |*f, i| {
        const is_empty = empty_stream.len > 0 and empty_stream[i];
        if (is_empty) {
            const is_empty_file = empty_i < empty_file.len and empty_file[empty_i];
            empty_i += 1;
            f.has_stream = false;
            f.is_dir = !is_empty_file;
        } else {
            while (folder < s.folders.len and in_folder >= s.folders[folder].num_substreams) {
                folder += 1;
                in_folder = 0;
                offset = 0;
            }
            if (folder >= s.folders.len or sub >= s.sub_sizes.len) return error.CorruptArchive;
            f.folder = folder;
            f.offset = offset;
            f.size = s.sub_sizes[sub];
            f.crc = s.sub_crcs[sub];
            offset += f.size;
            in_folder += 1;
            sub += 1;
        }
        if (attrs.len > 0) if (attrs[i]) |a| {
            if (a & 0x10 != 0) f.is_dir = true;
        };
    }
    return files;
}

fn readName(arena: Allocator, p: *Cursor) ![]const u8 {
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(arena);
    while (true) {
        const b = try p.bytes(2);
        const u = std.mem.readInt(u16, b[0..2], .little);
        if (u == 0) break;
        try units.append(arena, u);
    }
    return std.unicode.utf16LeToUtf8Alloc(arena, units.items) catch error.CorruptArchive;
}

fn filetimeToMs(ft: u64) i64 {
    const ms: i64 = @intCast(ft / 10_000);
    return ms - 11_644_473_600_000;
}

/// Parses the archive's headers (decoding packed and encrypted headers).
/// Everything lives in `arena`; `gpa` is for decoder scratch.
pub fn open(arena: Allocator, gpa: Allocator, io: Io, file: Io.File, password: ?[]const u8) !Archive {
    var sig: [32]u8 = undefined;
    if (try file.readPositional(io, &.{&sig}, 0) != 32) return error.CorruptArchive;
    if (!std.mem.eql(u8, sig[0..6], &signature)) return error.CorruptArchive;
    if (std.hash.Crc32.hash(sig[12..32]) != std.mem.readInt(u32, sig[8..12], .little)) return error.CorruptArchive;
    const next_off = std.mem.readInt(u64, sig[12..20], .little);
    const next_size = std.mem.readInt(u64, sig[20..28], .little);
    const next_crc = std.mem.readInt(u32, sig[28..32], .little);
    if (next_size == 0) return .{ .pack_offsets = &.{}, .pack_sizes = &.{}, .folders = &.{}, .files = &.{} };
    if (next_size > 1 << 28) return error.CorruptArchive;
    const header = try arena.alloc(u8, @intCast(next_size));
    if (try file.readPositional(io, &.{header}, 32 + next_off) != header.len) return error.CorruptArchive;
    if (std.hash.Crc32.hash(header) != next_crc) return error.CorruptArchive;

    var buf: []const u8 = header;
    var encrypted = false;
    while (true) {
        var c: Cursor = .{ .buf = buf };
        switch (try c.byte()) {
            Id.header => {
                var a = readHeader(arena, &c) catch |e| return if (encrypted) error.InvalidPassword else e;
                a.header_encrypted = encrypted;
                return a;
            },
            Id.encoded_header => {
                const s = try readStreams(arena, &c);
                if (s.folders.len == 0) return error.CorruptArchive;
                const f = s.folders[0];
                if (f.isEncrypted()) encrypted = true;
                const pack_off = 32 + s.pack_pos;
                const plain = try decode.decodeToMemory(arena, gpa, io, file, f, pack_off, s.pack_sizes, password, 1 << 28);
                if (f.crc) |want| if (std.hash.Crc32.hash(plain) != want) {
                    return if (encrypted) error.InvalidPassword else error.ChecksumMismatch;
                };
                buf = plain;
            },
            else => return if (encrypted) error.InvalidPassword else error.CorruptArchive,
        }
    }
}

fn readHeader(arena: Allocator, c: *Cursor) !Archive {
    var s: Streams = .{};
    var files: []File = &.{};
    while (true) {
        switch (try c.byte()) {
            Id.end => break,
            Id.archive_properties => while (try c.byte() != 0) {
                _ = try c.bytes(try c.number());
            },
            Id.additional_streams => _ = try readStreams(arena, c),
            Id.main_streams => s = try readStreams(arena, c),
            Id.files_info => files = try readFiles(arena, c, s),
            else => return error.CorruptArchive,
        }
    }
    const offsets = try arena.alloc(u64, s.pack_sizes.len);
    var at: u64 = 32 + s.pack_pos;
    for (offsets, s.pack_sizes) |*o, sz| {
        o.* = at;
        at +|= sz;
    }
    return .{ .pack_offsets = offsets, .pack_sizes = s.pack_sizes, .folders = s.folders, .files = files };
}

test "7z numbers" {
    var c: Cursor = .{ .buf = &.{ 0x7F, 0x81, 0x02, 0xC0, 0x34, 0x12, 0xFF, 1, 0, 0, 0, 0, 0, 0, 0 } };
    try std.testing.expectEqual(@as(u64, 0x7F), try c.number());
    try std.testing.expectEqual(@as(u64, 0x102), try c.number());
    try std.testing.expectEqual(@as(u64, 0x1234), try c.number());
    try std.testing.expectEqual(@as(u64, 1), try c.number());
}
