//! Extracting a whole archive (VeloFiles' extract.rs): native readers walk
//! the entries and write them under the conflict resolver; RAR and methods
//! they lack go through a tool into a staging folder that is then merged
//! with the same rules. Paths that leave the destination fail the
//! extraction (zip-slip). Progress counts entry bytes for zip and 7z and
//! archive bytes for tar formats.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const names = @import("names.zig");
const st = @import("stream.zig");
const index = @import("index.zig");
const walk = @import("walk.zig");
const tool = @import("tool.zig");
const conflicts = @import("conflicts.zig");
const zip_read = @import("zip_read.zig");
const decode = @import("sevenz_decode.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stream = st.Stream;
const Progress = progress.Progress;
const types = fs.types;

pub const chunk_size = 128 * 1024;

/// Writes `data` to the new (or truncated) file `path`; a failed or
/// cancelled write removes it. Counts bytes into `prog` when `count`.
pub fn writeFile(io: Io, path: []const u8, data: Stream, buf: []u8, prog: ?*Progress, count: bool, modified_ms: i64) !void {
    if (prog) |p| try p.check();
    var file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    var ok = false;
    defer if (!ok) Io.Dir.cwd().deleteFile(io, path) catch {};
    defer file.close(io);
    var offset: u64 = 0;
    while (true) {
        if (prog) |p| try p.check();
        const n = try data.read(buf);
        if (n == 0) break;
        try file.writePositionalAll(io, buf[0..n], offset);
        offset += n;
        if (count) if (prog) |p| p.addBytes(n);
    }
    if (modified_ms > 0) {
        const ts: Io.Timestamp = .{ .nanoseconds = @as(i96, modified_ms) * std.time.ns_per_ms };
        file.setTimestamps(io, .{ .modify_timestamp = .{ .new = ts } }) catch {};
    }
    ok = true;
}

/// Whether the native readers can decode every entry (else a tool extracts).
pub fn nativeCanDecode(ix: *const index.Index) bool {
    if (ix.source != .native) return false;
    switch (ix.kind) {
        .zip => for (ix.zip) |r| {
            if (r.is_dir) continue;
            const m = r.realMethod();
            if (m != 0 and m != 8 and m != 12 and m != 14 and m != 93) return false;
            if (r.aes) |a| if (a.strength == .aes192) return false;
            if (r.encrypted() and r.method != 99 and r.flags & 0x40 != 0) return false;
        },
        .seven_z => if (ix.sz) |sz| for (sz.folders) |f| {
            if (f.packed_streams.len != 1 or f.coders.len > 4) return false;
            for (f.coders) |c| {
                if (c.num_in != 1 or c.num_out != 1) return false;
                const known = [_][]const u8{ &decode.id_copy, &decode.id_lzma, &decode.id_lzma2, &decode.id_bcj, &decode.id_deflate, &decode.id_bzip2, &decode.id_aes };
                const ok = for (known) |k| {
                    if (std.mem.eql(u8, k, c.id)) break true;
                } else false;
                if (!ok) return false;
            }
        },
        else => {},
    }
    return true;
}

const Extractor = struct {
    gpa: Allocator,
    io: Io,
    dest: []const u8,
    resolver: *const conflicts.Resolver,
    prog: ?*Progress,
    count_output: bool,
    buf: []u8,

    fn visit(ctx: *anyopaque, e: *const index.Entry, data: ?Stream) anyerror!void {
        const x: *Extractor = @ptrCast(@alignCast(ctx));
        const out = try names.safeJoin(x.gpa, x.dest, e.path);
        defer x.gpa.free(out);
        if (e.is_dir) return x.resolver.dirTarget(x.io, e.path, out);
        if (x.prog) |p| p.setName(e.path);
        const target = try x.resolver.fileTarget(x.gpa, x.io, e.path, out) orelse {
            if (x.prog) |p| {
                if (x.count_output) p.addBytes(e.size);
                p.addItems(1);
            }
            return;
        };
        defer x.gpa.free(target);
        if (std.fs.path.dirname(target)) |parent| try Io.Dir.cwd().createDirPath(x.io, parent);
        try writeFile(x.io, target, data.?, x.buf, x.prog, x.count_output, e.modified_ms);
        if (x.prog) |p| p.addItems(1);
    }
};

/// Extracts every entry of `ix` into the existing folder `dest`.
pub fn extractAll(gpa: Allocator, io: Io, ix: *index.Index, dest: []const u8, password: ?[]const u8, prog: ?*Progress, resolver: *const conflicts.Resolver) !void {
    if (!nativeCanDecode(ix)) return extractWithTool(gpa, io, ix.archive, dest, password, prog, resolver);
    const has_pw = password != null and password.?.len > 0;
    var total_bytes: u64 = 0;
    var total_items: u64 = 0;
    for (ix.entries) |e| {
        if (e.is_dir) continue;
        if (e.encrypted and !has_pw) return error.PasswordRequired;
        total_bytes +|= e.size;
        total_items += 1;
    }
    const count_output = !walk.countsInput(ix.kind);
    if (prog) |p| {
        if (count_output) p.setTotals(total_bytes, total_items) else p.setTotals(ix.size, if (ix.kind == .gz) 1 else 0);
    }
    try Io.Dir.cwd().createDirPath(io, dest);
    const buf = try gpa.alloc(u8, chunk_size);
    defer gpa.free(buf);
    var x: Extractor = .{ .gpa = gpa, .io = io, .dest = dest, .resolver = resolver, .prog = prog, .count_output = count_output, .buf = buf };
    try walk.walk(gpa, io, ix, password, null, prog, .{ .ctx = &x, .visitFn = Extractor.visit });
}

var stage_seq: std.atomic.Value(u32) = .init(1);

/// A new, empty staging folder inside `dest` (owned by `gpa`).
pub fn makeStage(gpa: Allocator, io: Io, dest: []const u8) ![]u8 {
    const stamp = Io.Timestamp.now(io, .real).nanoseconds;
    const name = try gpa.print(".velofiles-stage-{d}-{d}", .{ stamp, stage_seq.fetchAdd(1, .monotonic) });
    defer gpa.free(name);
    const p = try fs.joinPath(gpa, dest, name);
    errdefer gpa.free(p);
    try Io.Dir.cwd().createDirPath(io, p);
    return p;
}

/// Runs the best tool to extract all of `archive` (or `entries`) into `dest`.
pub fn toolExtract(gpa: Allocator, io: Io, archive: []const u8, dest: []const u8, password: ?[]const u8, prog: ?*Progress) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var owned: std.ArrayList([]u8) = .empty;
    defer {
        for (owned.items) |s| gpa.free(s);
        owned.deinit(gpa);
    }
    var watch: tool.Watch = .none;
    if (tool.find(gpa, io, .sevenzip)) |exe| {
        try owned.append(gpa, exe);
        const out_arg = try std.mem.concat(gpa, u8, &.{ "-o", dest });
        try owned.append(gpa, out_arg);
        const pw_arg = try std.mem.concat(gpa, u8, &.{ "-p", password orelse "" });
        try owned.append(gpa, pw_arg);
        try argv.appendSlice(gpa, &.{ exe, "x", "-y", "-bsp1", "-bso0", "-sccUTF-8", out_arg, pw_arg, "--", archive });
        watch = .sevenzip_percent;
    } else if (tool.find(gpa, io, .bsdtar)) |exe| {
        try owned.append(gpa, exe);
        try argv.appendSlice(gpa, &.{ exe, "-xvf", archive, "-C", dest });
        if (password) |p| if (p.len > 0) try argv.appendSlice(gpa, &.{ "--passphrase", p });
        watch = .bsdtar_lines;
    } else return error.Unsupported;
    const r = try tool.run(gpa, io, argv.items, prog, watch, 64 << 20);
    defer r.deinit(gpa);
    if (!r.ok) return index.toolError(r.stderr, password);
}

fn extractWithTool(gpa: Allocator, io: Io, archive: []const u8, dest: []const u8, password: ?[]const u8, prog: ?*Progress, resolver: *const conflicts.Resolver) !void {
    if (builtin.os.tag != .windows) return error.Unsupported;
    const size = (Io.Dir.cwd().statFile(io, archive, .{}) catch return error.ArchiveNotFound).size;
    if (prog) |p| {
        p.setTotals(size, 0);
        p.setName(std.fs.path.basename(archive));
    }
    try Io.Dir.cwd().createDirPath(io, dest);
    if (!resolver.needsStaging()) return toolExtract(gpa, io, archive, dest, password, prog);
    const stage = try makeStage(gpa, io, dest);
    defer gpa.free(stage);
    defer Io.Dir.cwd().deleteTree(io, stage) catch {};
    try toolExtract(gpa, io, archive, stage, password, prog);
    try mergeStaged(gpa, io, stage, "", dest, prog, resolver);
}

/// Moves the tree at `stage/rel` into `dest/rel` under the resolver.
pub fn mergeStaged(gpa: Allocator, io: Io, stage: []const u8, rel: []const u8, dest: []const u8, prog: ?*Progress, resolver: *const conflicts.Resolver) anyerror!void {
    const dir_path = if (rel.len == 0) try gpa.dupe(u8, stage) else try names.safeJoin(gpa, stage, rel);
    defer gpa.free(dir_path);
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (prog) |p| try p.check();
        const child_rel = if (rel.len == 0) try gpa.dupe(u8, e.name) else try std.mem.concat(gpa, u8, &.{ rel, "/", e.name });
        defer gpa.free(child_rel);
        const src = try names.safeJoin(gpa, stage, child_rel);
        defer gpa.free(src);
        const out = try names.safeJoin(gpa, dest, child_rel);
        defer gpa.free(out);
        const kind = (try dir.statFile(io, e.name, .{ .follow_symlinks = false })).kind;
        if (kind == .directory) {
            try resolver.dirTarget(io, child_rel, out);
            try mergeStaged(gpa, io, stage, child_rel, dest, prog, resolver);
            continue;
        }
        const target = try resolver.fileTarget(gpa, io, child_rel, out) orelse {
            if (prog) |p| p.addItems(1);
            continue;
        };
        defer gpa.free(target);
        if (std.fs.path.dirname(target)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
        if (prog) |p| p.setName(child_rel);
        Io.Dir.rename(.cwd(), src, .cwd(), target, io) catch {
            var file = try Io.Dir.cwd().openFile(io, src, .{});
            defer file.close(io);
            var fr: st.FileRange = .init(file, io, 0, try file.length(io));
            var buf: [64 * 1024]u8 = undefined;
            try writeFile(io, target, fr.stream(), &buf, null, false, 0);
        };
        if (prog) |p| p.addItems(1);
    }
}

/// VeloFiles' `extract_archive_with_conflicts`: extracts into `dest_dir`
/// or a new "<stem>" folder in it; returns the folder written (owned by `gpa`).
pub fn extractArchive(gpa: Allocator, io: Io, cache: ?*index.Cache, archive_path: []const u8, dest_dir: []const u8, into_subfolder: bool, rules: []const types.ExtractConflictRule, default_policy: types.ConflictPolicy, password: ?[]const u8, prog: ?*Progress) ![]u8 {
    const target = try conflicts.validateTarget(gpa, io, archive_path, dest_dir, into_subfolder);
    errdefer gpa.free(target);
    const created = into_subfolder or !fs.exists(io, target);
    var resolver = if (into_subfolder) conflicts.Resolver.overwrite_all else try conflicts.Resolver.init(gpa, rules, default_policy);
    defer resolver.deinit(gpa);
    runInto(gpa, io, cache, archive_path, target, password, prog, &resolver, created) catch |err| {
        const cancelled = err == error.Cancelled;
        if (into_subfolder or (cancelled and created)) Io.Dir.cwd().deleteTree(io, target) catch {};
        return err;
    };
    if (prog) |p| {
        const total = p.total_bytes.load(.monotonic);
        if (total > 0) p.processed_bytes.store(total, .monotonic);
    }
    return target;
}

fn runInto(gpa: Allocator, io: Io, cache: ?*index.Cache, archive_path: []const u8, target: []const u8, password: ?[]const u8, prog: ?*Progress, resolver: *const conflicts.Resolver, create: bool) !void {
    if (create) try Io.Dir.cwd().createDirPath(io, target);
    const ix = index.acquire(gpa, io, cache, archive_path, password) catch |err| switch (err) {
        error.Unsupported, error.UnsupportedFormat, error.CorruptArchive, error.UnsupportedMethod => {
            return extractWithTool(gpa, io, archive_path, target, password, prog, resolver) catch err;
        },
        else => return err,
    };
    defer ix.release();
    try extractAll(gpa, io, ix, target, password, prog, resolver);
}
