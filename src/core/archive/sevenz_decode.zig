//! Decodes one 7z folder as a stream: its coders form a chain from the
//! pack stream to the output (Copy, LZMA, LZMA2, Deflate, BZip2, BCJ x86,
//! 7zAES). 7zAES keys are SHA-256 over 2^n rounds of salt, UTF-16LE
//! password and a counter, then AES-256-CBC. Multi-input coders (BCJ2)
//! report error.UnsupportedMethod.
const std = @import("std");
const sevenz = @import("sevenz.zig");
const st = @import("stream.zig");
const lzma = @import("lzma.zig");
const bzip2 = @import("bzip2.zig");
const bcj = @import("bcj.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stream = st.Stream;
const flate = std.compress.flate;
const aes = std.crypto.core.aes;

pub const id_copy = [_]u8{0x00};
pub const id_lzma2 = [_]u8{0x21};
pub const id_lzma = [_]u8{ 0x03, 0x01, 0x01 };
pub const id_bcj = [_]u8{ 0x03, 0x03, 0x01, 0x03 };
pub const id_deflate = [_]u8{ 0x04, 0x01, 0x08 };
pub const id_bzip2 = [_]u8{ 0x04, 0x02, 0x02 };
pub const id_aes = [_]u8{ 0x06, 0xF1, 0x07, 0x01 };

const max_stages = 4;

/// AES-256-CBC decryption of whole blocks.
const AesCbc = struct {
    inner: Stream,
    ctx: aes.AesDecryptCtx(aes.Aes256),
    iv: [16]u8,
    buf: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub fn read(a: *AesCbc, out: []u8) anyerror!usize {
        if (a.start == a.end) {
            const got = try a.inner.readFull(&a.buf);
            const whole = got - got % 16;
            var i: usize = 0;
            while (i < whole) : (i += 16) {
                const block = a.buf[i..][0..16];
                const cipher = block.*;
                var plain: [16]u8 = undefined;
                a.ctx.decrypt(&plain, &cipher);
                for (&plain, a.iv) |*p, v| p.* ^= v;
                block.* = plain;
                a.iv = cipher;
            }
            a.start = 0;
            a.end = whole;
            if (whole == 0) return 0;
        }
        const n = @min(out.len, a.end - a.start);
        @memcpy(out[0..n], a.buf[a.start..][0..n]);
        a.start += n;
        return n;
    }
};

const KeyCache = struct {
    valid: bool = false,
    salt: [16]u8 = undefined,
    salt_len: usize = 0,
    power: u8 = 0,
    pw_hash: u64 = 0,
    key: [32]u8 = undefined,
};
var key_cache: KeyCache = .{};
var key_mutex: Io.Mutex = .init;

fn deriveKey(io: Io, gpa: Allocator, salt: []const u8, power: u8, password: []const u8) ![32]u8 {
    const pw_hash = std.hash.Wyhash.hash(0, password);
    key_mutex.lockUncancelable(io);
    defer key_mutex.unlock(io);
    const c = &key_cache;
    if (c.valid and c.power == power and c.pw_hash == pw_hash and std.mem.eql(u8, c.salt[0..c.salt_len], salt)) return c.key;
    const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, password);
    defer gpa.free(wide);
    const pw: []const u8 = std.mem.sliceAsBytes(wide);
    var key: [32]u8 = @splat(0);
    if (power == 0x3F) {
        const n1 = @min(salt.len, 32);
        @memcpy(key[0..n1], salt[0..n1]);
        const n2 = @min(pw.len, 32 - n1);
        @memcpy(key[n1..][0..n2], pw[0..n2]);
    } else {
        if (power > 24) return error.UnsupportedMethod;
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        const rounds = @as(u64, 1) << @intCast(power);
        var counter: u64 = 0;
        while (counter < rounds) : (counter += 1) {
            h.update(salt);
            h.update(pw);
            var cb: [8]u8 = undefined;
            std.mem.writeInt(u64, &cb, counter, .little);
            h.update(&cb);
        }
        h.final(&key);
    }
    c.* = .{ .valid = true, .salt_len = salt.len, .power = power, .pw_hash = pw_hash, .key = key };
    @memcpy(c.salt[0..salt.len], salt);
    return key;
}

fn initAes(io: Io, gpa: Allocator, inner: Stream, props: []const u8, password: ?[]const u8) !AesCbc {
    const pw = password orelse return error.PasswordRequired;
    if (pw.len == 0) return error.PasswordRequired;
    if (props.len < 1) return error.CorruptArchive;
    const b0 = props[0];
    const power = b0 & 0x3F;
    var salt_len: usize = 0;
    var iv_len: usize = 0;
    if (b0 & 0xC0 != 0) {
        if (props.len < 2) return error.CorruptArchive;
        salt_len = ((b0 >> 7) & 1) + (props[1] >> 4);
        iv_len = ((b0 >> 6) & 1) + (props[1] & 0x0F);
    }
    if (props.len < 2 + salt_len + iv_len) return error.CorruptArchive;
    const salt = props[2..][0..salt_len];
    var iv: [16]u8 = @splat(0);
    @memcpy(iv[0..iv_len], props[2 + salt_len ..][0..iv_len]);
    const key = try deriveKey(io, gpa, salt, power, pw);
    return .{ .inner = inner, .ctx = aes.Aes256.initDec(key), .iv = iv };
}

const Stage = struct {
    adapter: st.IoAdapter = undefined,
    adapter_buf: [64 * 1024]u8 = undefined,
    window: []u8 = &.{},
    from_io: st.FromIo = undefined,
    kind: union(enum) {
        copy: Stream,
        lzma: lzma.Lzma,
        lzma2: lzma.Lzma2,
        bcj: bcj.X86,
        aes: AesCbc,
        deflate: flate.Decompress,
        bzip2: bzip2.Decoder,
    } = undefined,

    fn stream(s: *Stage) Stream {
        return switch (s.kind) {
            .copy => |c| c,
            .lzma => Stream.of(lzma.Lzma, &s.kind.lzma),
            .lzma2 => Stream.of(lzma.Lzma2, &s.kind.lzma2),
            .bcj => Stream.of(bcj.X86, &s.kind.bcj),
            .aes => Stream.of(AesCbc, &s.kind.aes),
            .deflate => s.from_io.stream(),
            .bzip2 => Stream.of(bzip2.Decoder, &s.kind.bzip2),
        };
    }

    fn deinit(s: *Stage, gpa: Allocator) void {
        switch (s.kind) {
            .lzma => |*l| l.deinit(),
            .lzma2 => |*l| l.deinit(),
            .bzip2 => |*b| b.deinit(),
            else => {},
        }
        gpa.free(s.window);
    }
};

/// The output of one folder. Heap-allocated; `destroy` it.
pub const FolderReader = struct {
    gpa: Allocator,
    range: st.FileRange,
    stages: [max_stages]Stage = undefined,
    n_stages: usize = 0,
    out: Stream = undefined,
    left: u64,
    encrypted: bool,

    pub fn read(f: *FolderReader, buf: []u8) anyerror!usize {
        if (f.left == 0) return 0;
        const want: usize = @intCast(@min(buf.len, f.left));
        const n = try f.out.read(buf[0..want]);
        if (n == 0) return error.EndOfStream;
        f.left -= n;
        return n;
    }

    pub fn stream(f: *FolderReader) Stream {
        return Stream.of(FolderReader, f);
    }

    pub fn destroy(f: *FolderReader) void {
        for (f.stages[0..f.n_stages]) |*s| s.deinit(f.gpa);
        f.gpa.destroy(f);
    }
};

/// Opens `folder`, whose first pack stream starts at `pack_offset` and is `pack_size` long.
pub fn openFolder(gpa: Allocator, io: Io, file: Io.File, folder: sevenz.Folder, pack_offset: u64, pack_size: u64, password: ?[]const u8) !*FolderReader {
    for (folder.coders) |c| if (c.num_in != 1 or c.num_out != 1) return error.UnsupportedMethod;
    if (folder.packed_streams.len != 1 or folder.coders.len > max_stages) return error.UnsupportedMethod;
    // Walk back from the output to the coder fed by the pack stream.
    var chain: [max_stages]u32 = undefined;
    var n: usize = 0;
    var cur = folder.mainOut() orelse return error.CorruptArchive;
    while (true) {
        if (n == max_stages or cur >= folder.coders.len) return error.CorruptArchive;
        chain[n] = cur;
        n += 1;
        const feeder = for (folder.bind_pairs) |bp| {
            if (bp.in == cur) break bp.out;
        } else null;
        if (feeder) |o| cur = o else break;
    }
    if (folder.packed_streams[0] != chain[n - 1]) return error.CorruptArchive;

    const f = try gpa.create(FolderReader);
    f.* = .{ .gpa = gpa, .range = .init(file, io, pack_offset, pack_size), .left = folder.unpackSize(), .encrypted = folder.isEncrypted() };
    errdefer f.destroy();
    var input = f.range.stream();
    var i = n;
    while (i > 0) {
        i -= 1;
        const ci = chain[i];
        const coder = folder.coders[ci];
        const out_size = folder.unpack_sizes[ci];
        const s = &f.stages[f.n_stages];
        s.* = .{};
        const id = coder.id;
        if (std.mem.eql(u8, id, &id_copy)) {
            s.kind = .{ .copy = input };
        } else if (std.mem.eql(u8, id, &id_aes)) {
            s.kind = .{ .aes = try initAes(io, gpa, input, coder.props, password) };
        } else if (std.mem.eql(u8, id, &id_bcj)) {
            s.kind = .{ .bcj = .init(input, 0) };
        } else {
            s.adapter = .init(input, &s.adapter_buf);
            const in = &s.adapter.interface;
            if (std.mem.eql(u8, id, &id_lzma)) {
                s.kind = .{ .lzma = try lzma.Lzma.init(gpa, in, coder.props, out_size) };
            } else if (std.mem.eql(u8, id, &id_lzma2)) {
                if (coder.props.len < 1) return error.CorruptArchive;
                s.kind = .{ .lzma2 = try lzma.Lzma2.init(gpa, in, try lzma.lzma2DictSize(coder.props[0]), out_size) };
            } else if (std.mem.eql(u8, id, &id_deflate)) {
                s.window = try gpa.alloc(u8, flate.max_window_len);
                s.kind = .{ .deflate = .init(in, .raw, s.window) };
                s.from_io = .{ .reader = &s.kind.deflate.reader, .err_of = &s.adapter.err };
            } else if (std.mem.eql(u8, id, &id_bzip2)) {
                s.kind = .{ .bzip2 = .init(gpa, in) };
            } else return error.UnsupportedMethod;
        }
        f.n_stages += 1;
        input = s.stream();
    }
    f.out = input;
    return f;
}

/// Decodes a whole folder (an encoded header) into `arena`, at most `limit` bytes.
pub fn decodeToMemory(arena: Allocator, gpa: Allocator, io: Io, file: Io.File, folder: sevenz.Folder, pack_offset: u64, pack_sizes: []const u64, password: ?[]const u8, limit: u64) ![]u8 {
    if (pack_sizes.len == 0) return error.CorruptArchive;
    const size = folder.unpackSize();
    if (size > limit) return error.CorruptArchive;
    const f = try openFolder(gpa, io, file, folder, pack_offset, pack_sizes[0], password);
    defer f.destroy();
    const out = try arena.alloc(u8, @intCast(size));
    f.stream().readAll(out) catch |e| return if (f.encrypted and password != null) error.InvalidPassword else e;
    return out;
}
