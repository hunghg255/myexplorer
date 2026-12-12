//! The parsed table of contents of one archive (`Index`) and a small cache
//! of them keyed by path, size and mtime. Zip and 7z keep their native
//! records for random access; tar formats are scanned once; RAR and
//! archives the native readers reject come from a tool listing.
const std = @import("std");
const names = @import("names.zig");
const zip_read = @import("zip_read.zig");
const sevenz = @import("sevenz.zig");
const tar = @import("tar.zig");
const compressed = @import("compressed.zig");
const tool = @import("tool.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    /// Normalized (`/`-separated, no leading `./`); may still be unsafe.
    path: []const u8,
    is_dir: bool,
    size: u64,
    /// 0 when the archive does not say.
    modified_ms: i64,
    encrypted: bool = false,
    /// Zip record, 7z file or tar ordinal.
    loc: u32,
};

pub const Source = enum { native, sevenzip, bsdtar };

pub const Index = struct {
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    archive: []const u8,
    kind: names.Kind,
    source: Source = .native,
    size: u64,
    mtime_ns: i96,
    entries: []Entry = &.{},
    zip: []zip_read.Record = &.{},
    sz: ?sevenz.Archive = null,
    /// Set for 7z archives whose header needed this password.
    password_hash: ?u64 = null,
    refs: std.atomic.Value(u32) = .init(1),

    pub fn archiveMs(ix: *const Index) i64 {
        return @intCast(@divFloor(ix.mtime_ns, std.time.ns_per_ms));
    }

    pub fn retain(ix: *Index) *Index {
        _ = ix.refs.fetchAdd(1, .monotonic);
        return ix;
    }

    pub fn release(ix: *Index) void {
        if (ix.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = ix.gpa;
        ix.arena.deinit();
        gpa.destroy(ix);
    }
};

fn passwordHash(password: ?[]const u8) ?u64 {
    const pw = password orelse return null;
    if (pw.len == 0) return null;
    return std.hash.Wyhash.hash(0x7a, pw);
}

/// Parses `archive_path` (no cache). error.ArchiveNotFound when it is not a file.
pub fn build(gpa: Allocator, io: Io, archive_path: []const u8, password: ?[]const u8) !*Index {
    const kind = names.kindOf(archive_path) orelse return error.UnsupportedFormat;
    var file = Io.Dir.cwd().openFile(io, archive_path, .{}) catch |e| return switch (e) {
        error.FileNotFound, error.IsDir, error.NotDir => error.ArchiveNotFound,
        else => e,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind == .directory) return error.ArchiveNotFound;

    const ix = try gpa.create(Index);
    ix.* = .{ .arena = .init(gpa), .gpa = gpa, .archive = "", .kind = kind, .size = stat.size, .mtime_ns = stat.mtime.nanoseconds };
    errdefer ix.release();
    const a = ix.arena.allocator();
    ix.archive = try a.dupe(u8, archive_path);
    const native: anyerror!void = switch (kind) {
        .zip => buildZip(ix, io, file),
        .seven_z => build7z(ix, io, file, password),
        .tar, .tar_gz, .tar_bz2, .tar_xz, .tar_zst => buildTar(ix, io, file),
        .gz => buildGz(ix),
        .rar => error.UnsupportedFormat,
    };
    native catch |err| switch (err) {
        error.PasswordRequired, error.InvalidPassword, error.OutOfMemory => return err,
        else => {
            buildWithTool(ix, io, password) catch |tool_err| {
                if (kind == .rar) return tool_err;
                return err;
            };
        },
    };
    return ix;
}

fn buildZip(ix: *Index, io: Io, file: Io.File) !void {
    const a = ix.arena.allocator();
    ix.zip = try zip_read.readCentral(a, io, file);
    var out: std.ArrayList(Entry) = try .initCapacity(a, ix.zip.len);
    for (ix.zip, 0..) |r, i| {
        const path = try names.normalizeRelAlloc(a, r.name);
        if (path.len == 0) continue;
        out.appendAssumeCapacity(.{
            .path = path,
            .is_dir = r.is_dir,
            .size = if (r.is_dir) 0 else r.usize,
            .modified_ms = r.modified_ms,
            .encrypted = r.encrypted(),
            .loc = @intCast(i),
        });
    }
    ix.entries = out.items;
}

fn build7z(ix: *Index, io: Io, file: Io.File, password: ?[]const u8) !void {
    const a = ix.arena.allocator();
    const sz = try sevenz.open(a, ix.gpa, io, file, password);
    ix.sz = sz;
    if (sz.header_encrypted) ix.password_hash = passwordHash(password);
    var out: std.ArrayList(Entry) = try .initCapacity(a, sz.files.len);
    for (sz.files, 0..) |f, i| {
        const path = try names.normalizeRelAlloc(a, f.name);
        if (path.len == 0) continue;
        const enc = f.has_stream and sz.folders[f.folder].isEncrypted();
        out.appendAssumeCapacity(.{ .path = path, .is_dir = f.is_dir, .size = f.size, .modified_ms = f.modified_ms, .encrypted = enc, .loc = @intCast(i) });
    }
    ix.entries = out.items;
}

fn buildTar(ix: *Index, io: Io, file: Io.File) !void {
    const a = ix.arena.allocator();
    const d = try compressed.Decompressed.open(ix.gpa, io, file, ix.kind, null);
    defer d.destroy();
    var r: tar.Reader = .init(ix.gpa, d.stream());
    defer r.deinit();
    var out: std.ArrayList(Entry) = .empty;
    var ordinal: u32 = 0;
    while (r.next() catch |e| return compressed.mapDecodeError(e)) |h| : (ordinal += 1) {
        if (h.kind != .file and h.kind != .dir) continue;
        const path = try names.normalizeRelAlloc(a, h.path);
        if (path.len == 0) continue;
        try out.append(a, .{ .path = path, .is_dir = h.kind == .dir, .size = h.size, .modified_ms = h.modified_ms, .loc = ordinal });
    }
    ix.entries = out.items;
}

/// A plain .gz holds one file named after the archive (size: the archive's, as VeloFiles showed).
fn buildGz(ix: *Index) !void {
    const a = ix.arena.allocator();
    const e = try a.alloc(Entry, 1);
    e[0] = .{ .path = try a.dupe(u8, names.archiveStem(ix.archive)), .is_dir = false, .size = ix.size, .modified_ms = 0, .loc = 0 };
    ix.entries = e;
}

fn buildWithTool(ix: *Index, io: Io, password: ?[]const u8) !void {
    const gpa = ix.gpa;
    const a = ix.arena.allocator();
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var pw_arg: ?[]u8 = null;
    defer if (pw_arg) |p| gpa.free(p);
    var listed: []tool.Listed = undefined;
    if (tool.find(gpa, io, .sevenzip)) |exe| {
        defer gpa.free(exe);
        pw_arg = try std.mem.concat(gpa, u8, &.{ "-p", password orelse "" });
        try argv.appendSlice(gpa, &.{ exe, "l", "-slt", "-sccUTF-8", pw_arg.?, "--", ix.archive });
        const r = try tool.run(gpa, io, argv.items, null, .none, 256 << 20);
        defer r.deinit(gpa);
        if (!r.ok) return toolError(r.stderr, password);
        listed = try tool.parseSevenZipList(a, r.stdout);
        ix.source = .sevenzip;
    } else if (tool.find(gpa, io, .bsdtar)) |exe| {
        defer gpa.free(exe);
        try argv.appendSlice(gpa, &.{ exe, "-tvf", ix.archive });
        if (password) |p| if (p.len > 0) try argv.appendSlice(gpa, &.{ "--passphrase", p });
        const r = try tool.run(gpa, io, argv.items, null, .none, 256 << 20);
        defer r.deinit(gpa);
        if (!r.ok) return toolError(r.stderr, password);
        listed = try tool.parseBsdtarList(a, r.stdout);
        ix.source = .bsdtar;
    } else return error.Unsupported;
    var out: std.ArrayList(Entry) = try .initCapacity(a, listed.len);
    for (listed, 0..) |l, i| {
        const path = try names.normalizeRelAlloc(a, l.path);
        if (path.len == 0) continue;
        out.appendAssumeCapacity(.{ .path = path, .is_dir = l.is_dir, .size = l.size, .modified_ms = 0, .loc = @intCast(i) });
    }
    ix.entries = out.items;
}

/// The error a failed tool run stands for.
pub fn toolError(stderr: []const u8, password: ?[]const u8) anyerror {
    if (tool.mentionsPassword(stderr)) {
        const has = password != null and password.?.len > 0;
        return if (has) error.InvalidPassword else error.PasswordRequired;
    }
    return error.ToolFailed;
}

/// A few parsed indices, reused while the archive's size and mtime hold.
pub const Cache = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    slots: [capacity]?*Index = @splat(null),
    used: [capacity]u64 = @splat(0),
    tick: u64 = 0,

    pub const capacity = 6;

    pub fn init(gpa: Allocator, io: Io) Cache {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(c: *Cache) void {
        for (&c.slots) |*s| if (s.*) |ix| {
            ix.release();
            s.* = null;
        };
    }

    /// The index of `archive_path` (retained: `release` it), parsing it
    /// when the cached one is missing or stale.
    pub fn get(c: *Cache, archive_path: []const u8, password: ?[]const u8) !*Index {
        const st = Io.Dir.cwd().statFile(c.io, archive_path, .{}) catch |e| return switch (e) {
            error.FileNotFound, error.NotDir => error.ArchiveNotFound,
            else => e,
        };
        if (c.lookup(archive_path, st, password)) |ix| return ix;
        const ix = try build(c.gpa, c.io, archive_path, password);
        c.store(ix);
        return ix;
    }

    fn lookup(c: *Cache, path: []const u8, st: Io.File.Stat, password: ?[]const u8) ?*Index {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (&c.slots, &c.used) |*s, *u| {
            const ix = s.* orelse continue;
            if (!std.mem.eql(u8, ix.archive, path)) continue;
            const fresh = ix.size == st.size and ix.mtime_ns == st.mtime.nanoseconds;
            const pw_ok = ix.password_hash == null or ix.password_hash == passwordHash(password);
            if (!fresh) {
                ix.release();
                s.* = null;
                return null;
            }
            if (!pw_ok) return null;
            c.tick += 1;
            u.* = c.tick;
            return ix.retain();
        }
        return null;
    }

    fn store(c: *Cache, ix: *Index) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        var victim: usize = 0;
        for (c.slots, c.used, 0..) |s, u, i| {
            if (s == null) {
                victim = i;
                break;
            }
            if (u < c.used[victim]) victim = i;
        }
        if (c.slots[victim]) |old| old.release();
        c.tick += 1;
        c.slots[victim] = ix.retain();
        c.used[victim] = c.tick;
    }

    /// Forgets `archive_path` (after it was rewritten in place).
    pub fn invalidate(c: *Cache, archive_path: []const u8) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (&c.slots) |*s| if (s.*) |ix| if (std.mem.eql(u8, ix.archive, archive_path)) {
            ix.release();
            s.* = null;
        };
    }
};

/// The index through `cache` when given, else freshly built.
pub fn acquire(gpa: Allocator, io: Io, cache: ?*Cache, archive_path: []const u8, password: ?[]const u8) !*Index {
    if (cache) |c| return c.get(archive_path, password);
    if (!fileExists(io, archive_path)) return error.ArchiveNotFound;
    return build(gpa, io, archive_path, password);
}

fn fileExists(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind != .directory;
}
