//! Creating archives (VeloFiles' compress.rs). Zip, tar and tar.gz are
//! written natively; 7z and tar.xz use 7z.exe when installed, else the
//! bsdtar that ships with Windows (error.Unsupported elsewhere). A failed
//! or cancelled run removes the partial archive.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const names = @import("names.zig");
const st = @import("stream.zig");
const tar = @import("tar.zig");
const tool = @import("tool.zig");
const zip_write = @import("zip_write.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Progress = progress.Progress;
const types = fs.types;
const flate = std.compress.flate;

pub fn extension(format: types.ArchiveFormat) []const u8 {
    return switch (format) {
        .zip => ".zip",
        .seven_z => ".7z",
        .tar => ".tar",
        .tar_gz => ".tar.gz",
        .tar_xz => ".tar.xz",
    };
}

/// VeloFiles' `validate_compress_target`: the archive path to create,
/// owned by `gpa`. `name` is the user's file name (its archive extension
/// is optional); without one the single source's stem or "Archive" is used.
pub fn validateTarget(gpa: Allocator, io: Io, sources: []const []const u8, dest_dir: []const u8, name: ?[]const u8, format: types.ArchiveFormat) ![]u8 {
    if (sources.len == 0) return error.NothingToCompress;
    if (dest_dir.len == 0) return error.DestinationEmpty;
    if (!fs.isDir(io, dest_dir)) return error.DestinationNotDirectory;
    const ext = extension(format);
    var stem: []const u8 = "Archive";
    const trimmed = std.mem.trim(u8, name orelse "", " \t");
    if (trimmed.len > 0) {
        if (std.mem.findAny(u8, trimmed, "/\\") != null) return error.NameHasSeparator;
        stem = trimmed;
        if (stem.len > ext.len and std.ascii.endsWithIgnoreCase(stem, ext)) stem = stem[0 .. stem.len - ext.len];
    } else if (sources.len == 1) {
        const base = std.fs.path.basename(std.mem.trimEnd(u8, sources[0], "/\\"));
        stem = if (fs.isDir(io, sources[0])) base else names.archiveStem(base);
        if (stem.len == 0) stem = "Archive";
    }
    return names.uniqueArchivePath(gpa, io, dest_dir, stem, ext);
}

pub const Item = struct {
    path: []const u8,
    /// `/`-separated name inside the archive.
    rel: []const u8,
    is_dir: bool,
    size: u64,
    modified_ms: i64,
};

fn statMs(stat: Io.File.Stat) i64 {
    return @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_ms));
}

/// Every file and folder under `sources`, in `arena`.
pub fn collect(arena: Allocator, io: Io, sources: []const []const u8, prog: ?*Progress) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    for (sources) |src| {
        const stat = Io.Dir.cwd().statFile(io, src, .{}) catch |e| return switch (e) {
            error.FileNotFound => error.FileNotFound,
            else => e,
        };
        const base = std.fs.path.basename(std.mem.trimEnd(u8, src, "/\\"));
        const is_dir = stat.kind == .directory;
        try out.append(arena, .{ .path = src, .rel = base, .is_dir = is_dir, .size = if (is_dir) 0 else stat.size, .modified_ms = statMs(stat) });
        if (is_dir) try collectDir(arena, io, src, base, &out, prog);
    }
    return out.items;
}

fn collectDir(arena: Allocator, io: Io, dir_path: []const u8, rel: []const u8, out: *std.ArrayList(Item), prog: ?*Progress) !void {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (prog) |p| try p.check();
        const path = try fs.joinPath(arena, dir_path, e.name);
        const child = try std.mem.concat(arena, u8, &.{ rel, "/", e.name });
        const stat = dir.statFile(io, e.name, .{}) catch continue;
        switch (stat.kind) {
            .directory => {
                try out.append(arena, .{ .path = path, .rel = child, .is_dir = true, .size = 0, .modified_ms = statMs(stat) });
                if (e.kind != .sym_link) try collectDir(arena, io, path, child, out, prog);
            },
            .file => try out.append(arena, .{ .path = path, .rel = child, .is_dir = false, .size = stat.size, .modified_ms = statMs(stat) }),
            else => {},
        }
    }
}

/// Creates the archive for `sources` in `dest_dir`; returns its path (owned by `gpa`).
pub fn compress(gpa: Allocator, io: Io, sources: []const []const u8, dest_dir: []const u8, name: ?[]const u8, format: types.ArchiveFormat, password: ?[]const u8, prog: ?*Progress) ![]u8 {
    const out_path = try validateTarget(gpa, io, sources, dest_dir, name, format);
    errdefer gpa.free(out_path);
    writeArchive(gpa, io, sources, out_path, format, password orelse "", prog) catch |err| {
        Io.Dir.cwd().deleteFile(io, out_path) catch {};
        return err;
    };
    return out_path;
}

fn writeArchive(gpa: Allocator, io: Io, sources: []const []const u8, out_path: []const u8, format: types.ArchiveFormat, password: []const u8, prog: ?*Progress) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (format == .seven_z or format == .tar_xz) return compressWithTool(arena, io, sources, out_path, format, password, prog);

    const items = try collect(arena, io, sources, prog);
    if (prog) |p| {
        var bytes: u64 = 0;
        var files: u64 = 0;
        for (items) |it| if (!it.is_dir) {
            bytes +|= it.size;
            files += 1;
        };
        p.setTotals(bytes, files);
    }
    var file = try Io.Dir.cwd().createFile(io, out_path, .{ .exclusive = true });
    defer file.close(io);
    switch (format) {
        .zip => {
            var z = try zip_write.ZipWriter.init(gpa, io, file, .aes256, password, prog);
            defer z.deinit();
            for (items) |it| {
                if (prog) |p| p.setName(it.path);
                if (it.is_dir) {
                    try z.addDir(it.rel, it.modified_ms);
                    continue;
                }
                var src = try Io.Dir.cwd().openFile(io, it.path, .{});
                defer src.close(io);
                var fr: st.FileRange = .init(src, io, 0, try src.length(io));
                try z.addFile(it.rel, fr.stream(), it.size, it.modified_ms);
            }
            try z.finish();
        },
        .tar, .tar_gz => {
            const buf = try gpa.alloc(u8, 64 * 1024);
            defer gpa.free(buf);
            var fw = file.writer(io, buf);
            if (format == .tar) {
                writeTar(gpa, io, &fw.interface, items, prog) catch |e| return fw.err orelse e;
            } else {
                const window = try gpa.alloc(u8, flate.max_window_len);
                defer gpa.free(window);
                const c = try gpa.create(flate.Compress);
                defer gpa.destroy(c);
                c.* = flate.Compress.init(&fw.interface, window, .gzip, .default) catch return fw.err orelse error.WriteFailed;
                writeTar(gpa, io, &c.writer, items, prog) catch |e| return fw.err orelse e;
                c.finish() catch return fw.err orelse error.WriteFailed;
            }
            fw.interface.flush() catch return fw.err orelse error.WriteFailed;
        },
        .seven_z, .tar_xz => unreachable,
    }
}

fn writeTar(gpa: Allocator, io: Io, out: *Io.Writer, items: []const Item, prog: ?*Progress) !void {
    const w: tar.Writer = .{ .out = out };
    const buf = try gpa.alloc(u8, 128 * 1024);
    defer gpa.free(buf);
    for (items) |it| {
        if (prog) |p| {
            try p.check();
            p.setName(it.path);
        }
        if (it.is_dir) {
            try w.entry(gpa, it.rel, true, 0, it.modified_ms);
            continue;
        }
        var src = try Io.Dir.cwd().openFile(io, it.path, .{});
        defer src.close(io);
        // The header promises `size` bytes; a file that changed is cut or padded.
        try w.entry(gpa, it.rel, false, it.size, it.modified_ms);
        var left = it.size;
        var off: u64 = 0;
        while (left > 0) {
            if (prog) |p| try p.check();
            const want: usize = @intCast(@min(left, buf.len));
            var n = try src.readPositional(io, &.{buf[0..want]}, off);
            if (n == 0) {
                n = want;
                @memset(buf[0..n], 0);
            }
            try out.writeAll(buf[0..n]);
            off += n;
            left -= n;
            if (prog) |p| p.addBytes(n);
        }
        try w.pad(it.size);
        if (prog) |p| p.addItems(1);
    }
    try w.finish();
}

fn compressWithTool(arena: Allocator, io: Io, sources: []const []const u8, out_path: []const u8, format: types.ArchiveFormat, password: []const u8, prog: ?*Progress) !void {
    if (builtin.os.tag != .windows) return error.Unsupported;
    var argv: std.ArrayList([]const u8) = .empty;
    var watch: tool.Watch = .none;
    const seven = if (format == .seven_z) tool.find(arena, io, .sevenzip) else null;
    if (seven) |exe| {
        try argv.appendSlice(arena, &.{ exe, "a", "-t7z", "-mx=5", "-y", "-bsp1", "-bso0", "-sccUTF-8" });
        if (password.len > 0) try argv.appendSlice(arena, &.{ try std.mem.concat(arena, u8, &.{ "-p", password }), "-mhe=on" });
        try argv.appendSlice(arena, &.{ "--", out_path });
        try argv.appendSlice(arena, sources);
        watch = .sevenzip_percent;
    } else if (tool.find(arena, io, .bsdtar)) |exe| {
        // bsdtar cannot encrypt 7z archives.
        if (password.len > 0) return error.Unsupported;
        try argv.appendSlice(arena, &.{ exe, if (format == .seven_z) "--format=7zip" else "-J", "-cvf", out_path });
        for (sources) |s| {
            const trimmed = std.mem.trimEnd(u8, s, "/\\");
            try argv.appendSlice(arena, &.{ "-C", std.fs.path.dirname(trimmed) orelse ".", std.fs.path.basename(trimmed) });
        }
        watch = .bsdtar_lines;
    } else return error.Unsupported;
    if (prog) |p| {
        const items = try collect(arena, io, sources, prog);
        var bytes: u64 = 0;
        for (items) |it| bytes +|= it.size;
        p.setTotals(bytes, items.len);
        p.setName(std.fs.path.basename(out_path));
    }
    const r = try tool.run(arena, io, argv.items, prog, watch, 64 << 20);
    if (!r.ok) return error.ToolFailed;
}
