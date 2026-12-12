//! Writing zip archives: deflate (stored for empty files), UTF-8 names,
//! extended timestamps, ZIP64 when sizes or offsets need it, and optional
//! encryption: WinZip AES-256 (AE-2) or traditional ZipCrypto.
const std = @import("std");
const names = @import("names.zig");
const st = @import("stream.zig");
const zc = @import("zip_crypto.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Writer = Io.Writer;
const flate = std.compress.flate;
const Stream = st.Stream;
const Progress = progress.Progress;

pub const Encryption = enum { none, zipcrypto, aes256 };

const max32: u64 = 0xFFFF_FFFF;
/// Files at least this big get ZIP64 local sizes up front (deflate may grow data).
const zip64_threshold: u64 = 0xFFFF_0000;

const CdEntry = struct {
    name: []const u8,
    flags: u16,
    method: u16,
    time: u16,
    date: u16,
    crc: u32,
    csize: u64,
    usize: u64,
    offset: u64,
    mtime_s: u32,
    is_dir: bool,
    aes: bool,
};

/// Positional file output that can encrypt what passes through it.
const Sink = struct {
    interface: Writer,
    io: Io,
    file: Io.File,
    offset: u64,
    written: u64 = 0,
    enc: union(enum) { none, zipcrypto: zc.Keys, aes: zc.AesState } = .none,
    err: ?anyerror = null,
    scratch: [16 * 1024]u8 = undefined,

    fn raw(s: *Sink, bytes: []const u8) !void {
        try s.file.writePositionalAll(s.io, bytes, s.offset);
        s.offset += bytes.len;
        s.written += bytes.len;
    }

    fn emit(s: *Sink, bytes: []const u8) !void {
        if (s.enc == .none) return s.raw(bytes);
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, s.scratch.len);
            const chunk = s.scratch[0..n];
            @memcpy(chunk, rest[0..n]);
            switch (s.enc) {
                .zipcrypto => |*k| k.encrypt(chunk),
                .aes => |*a| a.encrypt(chunk),
                .none => unreachable,
            }
            try s.raw(chunk);
            rest = rest[n..];
        }
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const s: *Sink = @alignCast(@fieldParentPtr("interface", w));
        s.emitAll(w, data, splat) catch |e| {
            s.err = e;
            return error.WriteFailed;
        };
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| n += d.len;
        return n + data[data.len - 1].len * splat;
    }

    fn emitAll(s: *Sink, w: *Writer, data: []const []const u8, splat: usize) !void {
        try s.emit(w.buffer[0..w.end]);
        w.end = 0;
        for (data[0 .. data.len - 1]) |d| try s.emit(d);
        for (0..splat) |_| try s.emit(data[data.len - 1]);
    }
};

pub const ZipWriter = struct {
    gpa: Allocator,
    io: Io,
    sink: *Sink,
    sink_buf: []u8,
    window: []u8,
    deflate: *flate.Compress,
    encryption: Encryption,
    password: []const u8,
    prog: ?*Progress,
    entries: std.ArrayList(CdEntry) = .empty,
    names_arena: std.heap.ArenaAllocator,
    read_buf: []u8,

    /// Writes into the new, empty `file` (owned by the caller).
    pub fn init(gpa: Allocator, io: Io, file: Io.File, encryption: Encryption, password: []const u8, prog: ?*Progress) !ZipWriter {
        const sink = try gpa.create(Sink);
        errdefer gpa.destroy(sink);
        const sink_buf = try gpa.alloc(u8, 64 * 1024);
        errdefer gpa.free(sink_buf);
        const window = try gpa.alloc(u8, flate.max_window_len);
        errdefer gpa.free(window);
        const deflate = try gpa.create(flate.Compress);
        errdefer gpa.destroy(deflate);
        const read_buf = try gpa.alloc(u8, 128 * 1024);
        sink.* = .{ .interface = .{ .buffer = sink_buf, .vtable = &.{ .drain = Sink.drain } }, .io = io, .file = file, .offset = 0 };
        return .{
            .gpa = gpa,
            .io = io,
            .sink = sink,
            .sink_buf = sink_buf,
            .window = window,
            .deflate = deflate,
            .encryption = if (password.len == 0) .none else encryption,
            .password = password,
            .prog = prog,
            .names_arena = .init(gpa),
            .read_buf = read_buf,
        };
    }

    pub fn deinit(z: *ZipWriter) void {
        z.entries.deinit(z.gpa);
        z.names_arena.deinit();
        z.gpa.free(z.read_buf);
        z.gpa.destroy(z.deflate);
        z.gpa.free(z.window);
        z.gpa.free(z.sink_buf);
        z.gpa.destroy(z.sink);
    }

    fn header(z: *ZipWriter, e: *const CdEntry, zip64: bool) !void {
        var b: [30 + 4 + 16 + 9 + 11]u8 = undefined;
        var extra: std.ArrayList(u8) = .initBuffer(b[30..]);
        if (zip64) {
            extra.appendSliceAssumeCapacity(&.{ 1, 0, 16, 0 });
            extra.appendSliceAssumeCapacity(&@as([16]u8, @splat(0)));
        }
        extra.appendSliceAssumeCapacity(&.{ 0x55, 0x54, 5, 0, 1 });
        extra.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, e.mtime_s)));
        if (e.aes) extra.appendSliceAssumeCapacity(&.{ 0x01, 0x99, 7, 0, 2, 0, 'A', 'E', 3, @intCast(e.method & 0xff), 0 });
        const h = b[0..30];
        std.mem.writeInt(u32, h[0..4], 0x04034b50, .little);
        std.mem.writeInt(u16, h[4..6], if (e.aes) 51 else if (zip64) 45 else 20, .little);
        std.mem.writeInt(u16, h[6..8], e.flags, .little);
        std.mem.writeInt(u16, h[8..10], if (e.aes) 99 else e.method, .little);
        std.mem.writeInt(u16, h[10..12], e.time, .little);
        std.mem.writeInt(u16, h[12..14], e.date, .little);
        @memset(h[14..26], 0);
        if (zip64) @memset(h[18..26], 0xff);
        std.mem.writeInt(u16, h[26..28], @intCast(e.name.len), .little);
        std.mem.writeInt(u16, h[28..30], @intCast(extra.items.len), .little);
        try z.sink.raw(h);
        try z.sink.raw(e.name);
        try z.sink.raw(extra.items);
    }

    fn newEntry(z: *ZipWriter, name: []const u8, is_dir: bool, mtime_ms: i64) !CdEntry {
        if (name.len == 0 or name.len > 0xFFFF - 1) return error.NameTooLong;
        const stored = if (is_dir and !std.mem.endsWith(u8, name, "/"))
            try std.mem.concat(z.names_arena.allocator(), u8, &.{ name, "/" })
        else
            try z.names_arena.allocator().dupe(u8, name);
        const dos = names.unixMsToDos(mtime_ms);
        var flags: u16 = 0;
        for (stored) |c| if (c >= 0x80) {
            flags |= 0x800;
            break;
        };
        return .{
            .name = stored,
            .flags = flags,
            .method = 0,
            .time = dos.time,
            .date = dos.date,
            .crc = 0,
            .csize = 0,
            .usize = 0,
            .offset = z.sink.offset,
            .mtime_s = @intCast(std.math.clamp(@divFloor(mtime_ms, 1000), 0, max32)),
            .is_dir = is_dir,
            .aes = false,
        };
    }

    /// Adds a folder entry (`name` with or without the trailing '/').
    pub fn addDir(z: *ZipWriter, name: []const u8, mtime_ms: i64) !void {
        const e = try z.newEntry(name, true, mtime_ms);
        try z.header(&e, false);
        try z.entries.append(z.gpa, e);
    }

    /// Adds a file whose bytes come from `src`; `size_hint` is its expected size.
    pub fn addFile(z: *ZipWriter, name: []const u8, src: Stream, size_hint: u64, mtime_ms: i64) !void {
        var e = try z.newEntry(name, false, mtime_ms);
        const zip64 = size_hint >= zip64_threshold;
        e.method = if (size_hint == 0) 0 else 8;
        switch (z.encryption) {
            .none => {},
            .aes256 => {
                e.aes = true;
                e.flags |= 1;
            },
            .zipcrypto => e.flags |= 1 | 8,
        }
        try z.header(&e, zip64);
        const data_start = z.sink.offset;

        // Encryption header.
        switch (z.encryption) {
            .none => z.sink.enc = .none,
            .aes256 => {
                var salt: [16]u8 = undefined;
                z.io.randomSecure(&salt) catch z.io.random(&salt);
                const state, const verifier = try zc.AesState.init(.aes256, z.password, &salt);
                try z.sink.raw(&salt);
                try z.sink.raw(&verifier);
                z.sink.enc = .{ .aes = state };
            },
            .zipcrypto => {
                var keys: zc.Keys = .init(z.password);
                var hdr: [12]u8 = undefined;
                z.io.randomSecure(hdr[0..11]) catch z.io.random(hdr[0..11]);
                hdr[11] = @intCast(e.time >> 8);
                keys.encrypt(&hdr);
                try z.sink.raw(&hdr);
                z.sink.enc = .{ .zipcrypto = keys };
            },
        }
        defer z.sink.enc = .none;

        // Data.
        var crc: std.hash.Crc32 = .init();
        var total: u64 = 0;
        const w = &z.sink.interface;
        var deflating = false;
        if (e.method == 8) {
            z.deflate.* = flate.Compress.init(w, z.window, .raw, .default) catch return z.sinkError();
            deflating = true;
        }
        while (true) {
            if (z.prog) |p| try p.check();
            const n = try src.read(z.read_buf);
            if (n == 0) break;
            crc.update(z.read_buf[0..n]);
            total += n;
            const out = if (deflating) &z.deflate.writer else w;
            out.writeAll(z.read_buf[0..n]) catch return z.sinkError();
            if (z.prog) |p| p.addBytes(n);
        }
        if (deflating) z.deflate.finish() catch return z.sinkError();
        w.flush() catch return z.sinkError();
        if (z.sink.enc == .aes) {
            const tag = z.sink.enc.aes.tag();
            z.sink.enc = .none;
            try z.sink.raw(&tag);
        }
        z.sink.enc = .none;
        e.crc = crc.final();
        e.usize = total;
        e.csize = z.sink.offset - data_start;
        if (!zip64 and (e.usize >= max32 or e.csize >= max32)) return error.FileTooBig;

        // Patch the local header (ZipCrypto entries use a data descriptor).
        if (z.encryption == .zipcrypto) {
            var d: [24]u8 = undefined;
            std.mem.writeInt(u32, d[0..4], 0x08074b50, .little);
            std.mem.writeInt(u32, d[4..8], e.crc, .little);
            if (zip64) {
                std.mem.writeInt(u64, d[8..16], e.csize, .little);
                std.mem.writeInt(u64, d[16..24], e.usize, .little);
                try z.sink.raw(d[0..24]);
            } else {
                std.mem.writeInt(u32, d[8..12], @intCast(e.csize), .little);
                std.mem.writeInt(u32, d[12..16], @intCast(e.usize), .little);
                try z.sink.raw(d[0..16]);
            }
        } else {
            var p: [12]u8 = undefined;
            std.mem.writeInt(u32, p[0..4], if (e.aes) 0 else e.crc, .little);
            std.mem.writeInt(u32, p[4..8], if (zip64) @intCast(max32) else @intCast(e.csize), .little);
            std.mem.writeInt(u32, p[8..12], if (zip64) @intCast(max32) else @intCast(e.usize), .little);
            try z.sink.file.writePositionalAll(z.io, &p, e.offset + 14);
            if (zip64) {
                var x: [16]u8 = undefined;
                std.mem.writeInt(u64, x[0..8], e.usize, .little);
                std.mem.writeInt(u64, x[8..16], e.csize, .little);
                try z.sink.file.writePositionalAll(z.io, &x, e.offset + 30 + e.name.len + 4);
            }
        }
        if (z.prog) |p| p.addItems(1);
        try z.entries.append(z.gpa, e);
    }

    fn sinkError(z: *ZipWriter) anyerror {
        return z.sink.err orelse error.WriteFailed;
    }

    /// Writes the central directory. The file is complete afterwards.
    pub fn finish(z: *ZipWriter) !void {
        const cd_start = z.sink.offset;
        for (z.entries.items) |*e| {
            var b: [46 + 4 + 24 + 9 + 11]u8 = undefined;
            var extra: std.ArrayList(u8) = .initBuffer(b[46..]);
            const big_u = e.usize >= max32;
            const big_c = e.csize >= max32;
            const big_o = e.offset >= max32;
            if (big_u or big_c or big_o) {
                const len: u8 = 8 * (@as(u8, @intFromBool(big_u)) + @intFromBool(big_c) + @intFromBool(big_o));
                extra.appendSliceAssumeCapacity(&.{ 1, 0, len, 0 });
                if (big_u) extra.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u64, e.usize)));
                if (big_c) extra.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u64, e.csize)));
                if (big_o) extra.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u64, e.offset)));
            }
            extra.appendSliceAssumeCapacity(&.{ 0x55, 0x54, 5, 0, 1 });
            extra.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, e.mtime_s)));
            if (e.aes) extra.appendSliceAssumeCapacity(&.{ 0x01, 0x99, 7, 0, 2, 0, 'A', 'E', 3, @intCast(e.method & 0xff), 0 });
            const h = b[0..46];
            const needed: u16 = if (e.aes) 51 else if (big_u or big_c or big_o) 45 else 20;
            std.mem.writeInt(u32, h[0..4], 0x02014b50, .little);
            std.mem.writeInt(u16, h[4..6], 63, .little);
            std.mem.writeInt(u16, h[6..8], needed, .little);
            std.mem.writeInt(u16, h[8..10], e.flags, .little);
            std.mem.writeInt(u16, h[10..12], if (e.aes) 99 else e.method, .little);
            std.mem.writeInt(u16, h[12..14], e.time, .little);
            std.mem.writeInt(u16, h[14..16], e.date, .little);
            std.mem.writeInt(u32, h[16..20], if (e.aes) 0 else e.crc, .little);
            std.mem.writeInt(u32, h[20..24], @intCast(@min(e.csize, max32)), .little);
            std.mem.writeInt(u32, h[24..28], @intCast(@min(e.usize, max32)), .little);
            std.mem.writeInt(u16, h[28..30], @intCast(e.name.len), .little);
            std.mem.writeInt(u16, h[30..32], @intCast(extra.items.len), .little);
            @memset(h[32..38], 0);
            std.mem.writeInt(u32, h[38..42], if (e.is_dir) 0x10 else 0x20, .little);
            std.mem.writeInt(u32, h[42..46], @intCast(@min(e.offset, max32)), .little);
            try z.sink.raw(h);
            try z.sink.raw(e.name);
            try z.sink.raw(extra.items);
        }
        const cd_end = z.sink.offset;
        const count: u64 = z.entries.items.len;
        const cd_size = cd_end - cd_start;
        if (count >= 0xFFFF or cd_start >= max32 or cd_size >= max32) {
            var r: [56 + 20]u8 = undefined;
            std.mem.writeInt(u32, r[0..4], 0x06064b50, .little);
            std.mem.writeInt(u64, r[4..12], 44, .little);
            std.mem.writeInt(u16, r[12..14], 45, .little);
            std.mem.writeInt(u16, r[14..16], 45, .little);
            @memset(r[16..24], 0);
            std.mem.writeInt(u64, r[24..32], count, .little);
            std.mem.writeInt(u64, r[32..40], count, .little);
            std.mem.writeInt(u64, r[40..48], cd_size, .little);
            std.mem.writeInt(u64, r[48..56], cd_start, .little);
            std.mem.writeInt(u32, r[56..60], 0x07064b50, .little);
            std.mem.writeInt(u32, r[60..64], 0, .little);
            std.mem.writeInt(u64, r[64..72], cd_end, .little);
            std.mem.writeInt(u32, r[72..76], 1, .little);
            try z.sink.raw(&r);
        }
        var eocd: [22]u8 = undefined;
        std.mem.writeInt(u32, eocd[0..4], 0x06054b50, .little);
        @memset(eocd[4..8], 0);
        std.mem.writeInt(u16, eocd[8..10], @intCast(@min(count, 0xFFFF)), .little);
        std.mem.writeInt(u16, eocd[10..12], @intCast(@min(count, 0xFFFF)), .little);
        std.mem.writeInt(u32, eocd[12..16], @intCast(@min(cd_size, max32)), .little);
        std.mem.writeInt(u32, eocd[16..20], @intCast(@min(cd_start, max32)), .little);
        @memset(eocd[20..22], 0);
        try z.sink.raw(&eocd);
    }
};
