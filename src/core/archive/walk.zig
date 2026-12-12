//! Visits the entries of an indexed archive in archive order, handing each
//! file's bytes to a visitor as a `Stream`: zip entries are opened one by
//! one, 7z folders are decoded once each (skipping to wanted files), tar
//! formats stream through. Data errors in encrypted entries become
//! error.InvalidPassword. Tool-listed archives cannot be walked.
const std = @import("std");
const names = @import("names.zig");
const st = @import("stream.zig");
const index = @import("index.zig");
const zip_read = @import("zip_read.zig");
const decode = @import("sevenz_decode.zig");
const tar = @import("tar.zig");
const compressed = @import("compressed.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stream = st.Stream;
const Entry = index.Entry;
const Progress = progress.Progress;

pub const Visitor = struct {
    ctx: *anyopaque,
    /// `data` holds a file's bytes (null for folders). Bytes it leaves unread are skipped.
    visitFn: *const fn (ctx: *anyopaque, entry: *const Entry, data: ?Stream) anyerror!void,

    fn visit(v: Visitor, entry: *const Entry, data: ?Stream) !void {
        return v.visitFn(v.ctx, entry, data);
    }
};

/// Turns data errors into error.InvalidPassword for encrypted data.
const PasswordMap = struct {
    inner: Stream,
    active: bool,

    pub fn read(p: *PasswordMap, buf: []u8) anyerror!usize {
        return p.inner.read(buf) catch |e| {
            if (p.active and progress.isDataError(e)) return error.InvalidPassword;
            return e;
        };
    }
};

/// Whether the walker reports archive (compressed) bytes itself: tar and gz.
pub fn countsInput(kind: names.Kind) bool {
    return names.isTar(kind) or kind == .gz;
}

/// Visits every entry `wanted` marks (all when null; indexed like `ix.entries`).
pub fn walk(gpa: Allocator, io: Io, ix: *index.Index, password: ?[]const u8, wanted: ?[]const bool, prog: ?*Progress, v: Visitor) !void {
    if (ix.source != .native) return error.Unsupported;
    var file = try Io.Dir.cwd().openFile(io, ix.archive, .{});
    defer file.close(io);
    switch (ix.kind) {
        .zip => try walkZip(gpa, io, file, ix, password, wanted, prog, v),
        .seven_z => try walk7z(gpa, io, file, ix, password, wanted, prog, v),
        .gz => {
            if (wanted) |w| if (!w[0]) return;
            const d = try compressed.Decompressed.open(gpa, io, file, .gz, prog);
            defer d.destroy();
            try v.visit(&ix.entries[0], d.stream());
        },
        .rar => return error.Unsupported,
        else => try walkTar(gpa, io, file, ix, wanted, prog, v),
    }
}

fn isWanted(wanted: ?[]const bool, i: usize) bool {
    const w = wanted orelse return true;
    return w[i];
}

fn walkZip(gpa: Allocator, io: Io, file: Io.File, ix: *index.Index, password: ?[]const u8, wanted: ?[]const bool, prog: ?*Progress, v: Visitor) !void {
    for (ix.entries, 0..) |*e, i| {
        if (!isWanted(wanted, i)) continue;
        if (prog) |p| try p.check();
        if (e.is_dir) {
            try v.visit(e, null);
            continue;
        }
        const er = try zip_read.openEntry(gpa, io, file, ix.zip[e.loc], password);
        defer er.destroy();
        var pm: PasswordMap = .{ .inner = er.stream(), .active = e.encrypted };
        try v.visit(e, Stream.of(PasswordMap, &pm));
    }
}

fn walk7z(gpa: Allocator, io: Io, file: Io.File, ix: *index.Index, password: ?[]const u8, wanted: ?[]const bool, prog: ?*Progress, v: Visitor) !void {
    const sz = ix.sz orelse return error.CorruptArchive;
    // Folders and empty files first.
    for (ix.entries, 0..) |*e, i| {
        if (!isWanted(wanted, i)) continue;
        const f = sz.files[e.loc];
        if (f.has_stream) continue;
        if (prog) |p| try p.check();
        var empty: st.SliceStream = .{ .data = "" };
        try v.visit(e, if (f.is_dir) null else empty.stream());
    }
    for (sz.folders, 0..) |folder, fi| {
        var any = false;
        for (ix.entries, 0..) |e, i| {
            const f = sz.files[e.loc];
            if (f.has_stream and f.folder == fi and isWanted(wanted, i)) any = true;
        }
        if (!any) continue;
        if (prog) |p| try p.check();
        const fr = try decode.openFolder(gpa, io, file, folder, sz.pack_offsets[folder.first_pack], sz.pack_sizes[folder.first_pack], password);
        defer fr.destroy();
        var pm: PasswordMap = .{ .inner = fr.stream(), .active = folder.isEncrypted() and password != null };
        const data = Stream.of(PasswordMap, &pm);
        var pos: u64 = 0;
        for (ix.entries, 0..) |*e, i| {
            const f = sz.files[e.loc];
            if (!f.has_stream or f.folder != fi or !isWanted(wanted, i)) continue;
            if (prog) |p| try p.check();
            if (f.offset < pos) return error.CorruptArchive;
            try data.skip(f.offset - pos);
            var lim: st.Limited = .{ .inner = data, .left = f.size };
            var crc: st.CrcCheck = .{ .inner = lim.stream(), .expected = f.crc, .left = f.size };
            try v.visit(e, crc.stream());
            try data.skip(lim.left);
            pos = f.offset + f.size;
        }
    }
}

fn walkTar(gpa: Allocator, io: Io, file: Io.File, ix: *index.Index, wanted: ?[]const bool, prog: ?*Progress, v: Visitor) !void {
    const d = try compressed.Decompressed.open(gpa, io, file, ix.kind, prog);
    defer d.destroy();
    var r: tar.Reader = .init(gpa, d.stream());
    defer r.deinit();
    var cursor: usize = 0;
    var ordinal: u32 = 0;
    while (r.next() catch |e| return compressed.mapDecodeError(e)) |_| : (ordinal += 1) {
        while (cursor < ix.entries.len and ix.entries[cursor].loc < ordinal) cursor += 1;
        if (cursor >= ix.entries.len) break;
        const e = &ix.entries[cursor];
        if (e.loc != ordinal or !isWanted(wanted, cursor)) continue;
        v.visit(e, if (e.is_dir) null else r.stream()) catch |err| return compressed.mapDecodeError(err);
    }
}
