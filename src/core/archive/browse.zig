//! Looking inside archives without extracting them: folder listings with
//! `archive://<archive>|<inner>` paths, reading one entry (file-preview,
//! .3mf) and extracting a selection (drag out, "extract selected").
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const names = @import("names.zig");
const st = @import("stream.zig");
const index = @import("index.zig");
const walk = @import("walk.zig");
const tool = @import("tool.zig");
const conflicts = @import("conflicts.zig");
const extract = @import("extract.zig");
const progress = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Stream = st.Stream;
const Progress = progress.Progress;
const types = fs.types;

/// `inner_dir` without separators at either end, `/`-separated ("" = root).
fn innerPrefix(out: []u8, inner_dir: []const u8) []const u8 {
    return std.mem.trim(u8, names.normalizeRel(out, inner_dir), "/");
}

fn lessName(_: void, a: types.FileEntry, b: types.FileEntry) bool {
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

/// The direct children of `inner_dir` ("" for the root) in `archive_path`.
/// Folders only implied by deeper entries are listed too. Every entry
/// carries the archive's own modification time (as VeloFiles does).
pub fn listArchiveDir(gpa: Allocator, io: Io, cache: ?*index.Cache, archive_path: []const u8, inner_dir: []const u8, password: ?[]const u8) !types.Listing {
    const ix = try index.acquire(gpa, io, cache, archive_path, password);
    defer ix.release();
    var listing: types.Listing = .{ .arena = .init(gpa), .path = "", .entries = &.{} };
    errdefer listing.deinit();
    const a = listing.arena.allocator();
    const pbuf = try a.alloc(u8, inner_dir.len + 1);
    const prefix = innerPrefix(pbuf, inner_dir);
    listing.path = if (prefix.len == 0)
        try a.print("{s}{s}", .{ types.virtual.archive, archive_path })
    else
        try a.print("{s}{s}{c}{s}", .{ types.virtual.archive, archive_path, types.virtual.archive_sep, prefix });

    const ms = ix.archiveMs();
    var seen: std.StringHashMapUnmanaged(usize) = .empty;
    defer seen.deinit(gpa);
    var out: std.ArrayList(types.FileEntry) = .empty;
    var found_dir = prefix.len == 0;
    for (ix.entries) |e| {
        if (!names.isSafeRel(.posix, e.path)) continue;
        var rest: []const u8 = e.path;
        const start = if (prefix.len > 0) prefix.len + 1 else 0;
        if (prefix.len > 0) {
            if (!std.mem.startsWith(u8, rest, prefix)) continue;
            if (rest.len == prefix.len) {
                if (e.is_dir) found_dir = true;
                continue;
            }
            if (rest[prefix.len] != '/') continue;
            rest = rest[prefix.len + 1 ..];
            found_dir = true;
        }
        rest = std.mem.trimEnd(u8, rest, "/");
        if (rest.len == 0) continue;
        const slash = std.mem.findScalar(u8, rest, '/');
        const child = if (slash) |i| rest[0..i] else rest;
        const is_dir = slash != null or e.is_dir;
        const rel = e.path[0 .. start + child.len];
        if (seen.get(child)) |at| {
            if (is_dir and !out.items[at].is_dir) out.items[at] = try conflicts.archiveEntry(a, archive_path, rel, true, 0, ms);
            continue;
        }
        const entry = try conflicts.archiveEntry(a, archive_path, rel, is_dir, e.size, ms);
        try seen.put(gpa, entry.name, out.items.len);
        try out.append(a, entry);
    }
    if (!found_dir) return error.EntryNotFound;
    std.mem.sort(types.FileEntry, out.items, {}, lessName);
    listing.entries = out.items;
    return listing;
}

pub const EntryData = struct {
    /// At most `limit` bytes of the entry (empty for folders), owned by the caller.
    data: []u8,
    total_size: u64,
    is_dir: bool,
};

fn findEntry(ix: *const index.Index, name: []const u8) ?usize {
    var buf: [1024]u8 = undefined;
    if (name.len > buf.len) return null;
    const want = std.mem.trimEnd(u8, names.normalizeRel(&buf, name), "/");
    for (ix.entries, 0..) |e, i| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, e.path, "/"), want)) return i;
    }
    return null;
}

const Collect = struct {
    gpa: Allocator,
    limit: usize,
    data: []u8 = &.{},

    fn visit(ctx: *anyopaque, e: *const index.Entry, data: ?Stream) anyerror!void {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        const src = data orelse return;
        const cap: usize = @intCast(@min(e.size, c.limit));
        var list: std.ArrayList(u8) = try .initCapacity(c.gpa, cap);
        errdefer list.deinit(c.gpa);
        var buf: [16 * 1024]u8 = undefined;
        while (list.items.len < c.limit) {
            const n = try src.read(buf[0..@min(buf.len, c.limit - list.items.len)]);
            if (n == 0) break;
            try list.appendSlice(c.gpa, buf[0..n]);
        }
        c.data = try list.toOwnedSlice(c.gpa);
    }
};

/// Reads `entry_name` from `archive_path` (up to `limit` bytes).
pub fn readEntry(gpa: Allocator, io: Io, cache: ?*index.Cache, archive_path: []const u8, entry_name: []const u8, limit: usize, password: ?[]const u8) !EntryData {
    const ix = try index.acquire(gpa, io, cache, archive_path, password);
    defer ix.release();
    const at = findEntry(ix, entry_name) orelse {
        if (isImpliedDir(ix, entry_name)) return .{ .data = &.{}, .total_size = 0, .is_dir = true };
        return error.EntryNotFound;
    };
    const e = ix.entries[at];
    if (e.is_dir) return .{ .data = &.{}, .total_size = 0, .is_dir = true };
    if (!extract.nativeCanDecode(ix)) return readWithTool(gpa, io, archive_path, e, limit, password);
    if (e.encrypted and (password == null or password.?.len == 0)) return error.PasswordRequired;
    const wanted = try gpa.alloc(bool, ix.entries.len);
    defer gpa.free(wanted);
    @memset(wanted, false);
    wanted[at] = true;
    var c: Collect = .{ .gpa = gpa, .limit = limit };
    walk.walk(gpa, io, ix, password, wanted, null, .{ .ctx = &c, .visitFn = Collect.visit }) catch |err| {
        gpa.free(c.data);
        return err;
    };
    return .{ .data = c.data, .total_size = e.size, .is_dir = false };
}

fn isImpliedDir(ix: *const index.Index, name: []const u8) bool {
    var buf: [1024]u8 = undefined;
    if (name.len > buf.len) return false;
    const want = innerPrefix(&buf, name);
    if (want.len == 0) return true;
    for (ix.entries) |e| {
        if (e.path.len > want.len and std.mem.startsWith(u8, e.path, want) and e.path[want.len] == '/') return true;
    }
    return false;
}

fn readWithTool(gpa: Allocator, io: Io, archive_path: []const u8, e: index.Entry, limit: usize, password: ?[]const u8) !EntryData {
    if (builtin.os.tag != .windows) return error.Unsupported;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var pw_arg: ?[]u8 = null;
    defer if (pw_arg) |p| gpa.free(p);
    var exe: []u8 = undefined;
    if (tool.find(gpa, io, .sevenzip)) |x| {
        exe = x;
        pw_arg = try std.mem.concat(gpa, u8, &.{ "-p", password orelse "" });
        try argv.appendSlice(gpa, &.{ exe, "e", "-so", "-sccUTF-8", pw_arg.?, "--", archive_path, e.path });
    } else if (tool.find(gpa, io, .bsdtar)) |x| {
        exe = x;
        try argv.appendSlice(gpa, &.{ exe, "-xOf", archive_path });
        if (password) |p| if (p.len > 0) try argv.appendSlice(gpa, &.{ "--passphrase", p });
        try argv.append(gpa, e.path);
    } else return error.Unsupported;
    defer gpa.free(exe);
    // The tool writes the whole entry; allow a little over `limit`.
    const r = try tool.run(gpa, io, argv.items, null, .none, @max(limit, @min(e.size, 512 << 20)) + 4096);
    defer r.deinit(gpa);
    if (!r.ok) return index.toolError(r.stderr, password);
    return .{ .data = try gpa.dupe(u8, r.stdout[0..@min(r.stdout.len, limit)]), .total_size = e.size, .is_dir = false };
}

/// VeloFiles' `match_selected_target`: where `entry` lands when the
/// selection `selected` is extracted (relative to the destination), or
/// null when `entry` is not `selected` or inside it.
pub fn matchSelected(entry: []const u8, selected: []const u8) ?[]const u8 {
    const e = std.mem.trimEnd(u8, entry, "/");
    const s = std.mem.trimEnd(u8, selected, "/");
    if (s.len == 0) return null;
    const base_start = if (std.mem.findScalarLast(u8, s, '/')) |i| i + 1 else 0;
    if (std.mem.eql(u8, e, s)) return e[base_start..];
    if (e.len > s.len and std.mem.startsWith(u8, e, s) and e[s.len] == '/') return e[base_start..];
    return null;
}

const Selected = struct {
    gpa: Allocator,
    io: Io,
    dest: []const u8,
    selection: []const []const u8,
    resolver: *const conflicts.Resolver,
    prog: ?*Progress,
    buf: []u8,

    fn visit(ctx: *anyopaque, e: *const index.Entry, data: ?Stream) anyerror!void {
        const x: *Selected = @ptrCast(@alignCast(ctx));
        const rel = for (x.selection) |s| {
            if (matchSelected(e.path, s)) |r| break r;
        } else return;
        const out = try names.safeJoin(x.gpa, x.dest, rel);
        defer x.gpa.free(out);
        if (e.is_dir) return x.resolver.dirTarget(x.io, rel, out);
        if (x.prog) |p| p.setName(rel);
        const target = try x.resolver.fileTarget(x.gpa, x.io, rel, out) orelse {
            if (x.prog) |p| p.addItems(1);
            return;
        };
        defer x.gpa.free(target);
        if (std.fs.path.dirname(target)) |parent| try Io.Dir.cwd().createDirPath(x.io, parent);
        try extract.writeFile(x.io, target, data.?, x.buf, x.prog, true, e.modified_ms);
        if (x.prog) |p| p.addItems(1);
    }
};

/// Extracts the entries `selected` (inner paths; folders bring their
/// contents) into the folder `dest_dir`, each under its own name.
/// Returns the top-level paths written, in `arena`.
pub fn extractArchiveEntries(arena: Allocator, gpa: Allocator, io: Io, cache: ?*index.Cache, archive_path: []const u8, selected: []const []const u8, dest_dir: []const u8, policy: types.ConflictPolicy, password: ?[]const u8, prog: ?*Progress) ![]const []const u8 {
    if (dest_dir.len == 0) return error.DestinationEmpty;
    if (!fs.isDir(io, dest_dir)) return error.DestinationNotDirectory;
    // Normalize and drop selections inside other selections.
    var picks: std.ArrayList([]const u8) = .empty;
    for (selected) |raw| {
        const n = std.mem.trim(u8, try names.normalizeRelAlloc(arena, raw), "/");
        if (n.len == 0 or !names.isSafeRel(names.native_style, n)) continue;
        try picks.append(arena, n);
    }
    var tops: std.ArrayList([]const u8) = .empty;
    outer: for (picks.items, 0..) |p, i| {
        for (picks.items, 0..) |q, j| {
            if (i == j) continue;
            if (matchSelected(p, q) != null and (!std.mem.eql(u8, p, q) or j < i)) continue :outer;
        }
        try tops.append(arena, p);
    }
    if (tops.items.len == 0) return error.NoEntriesSelected;

    const ix = try index.acquire(gpa, io, cache, archive_path, password);
    defer ix.release();
    const wanted = try arena.alloc(bool, ix.entries.len);
    var total_bytes: u64 = 0;
    var total_items: u64 = 0;
    var any = false;
    for (ix.entries, wanted) |e, *w| {
        w.* = for (tops.items) |t| {
            if (matchSelected(e.path, t) != null) break true;
        } else false;
        if (!w.*) continue;
        any = true;
        if (e.is_dir) continue;
        if (e.encrypted and (password == null or password.?.len == 0)) return error.PasswordRequired;
        total_bytes +|= e.size;
        total_items += 1;
    }
    // Folders only implied by deeper entries match through their children.
    if (!any) return error.EntriesNotFound;
    if (prog) |p| p.setTotals(total_bytes, total_items);

    var resolver = try conflicts.Resolver.init(gpa, &.{}, policy);
    defer resolver.deinit(gpa);
    if (extract.nativeCanDecode(ix)) {
        const buf = try gpa.alloc(u8, extract.chunk_size);
        defer gpa.free(buf);
        var x: Selected = .{ .gpa = gpa, .io = io, .dest = dest_dir, .selection = tops.items, .resolver = &resolver, .prog = prog, .buf = buf };
        try walk.walk(gpa, io, ix, password, wanted, prog, .{ .ctx = &x, .visitFn = Selected.visit });
    } else {
        try extractSelectedWithTool(gpa, io, archive_path, tops.items, dest_dir, password, prog, &resolver);
    }
    var written: std.ArrayList([]const u8) = .empty;
    for (tops.items) |t| {
        const base = if (std.mem.findScalarLast(u8, t, '/')) |i| t[i + 1 ..] else t;
        try written.append(arena, try fs.joinPath(arena, dest_dir, base));
    }
    return written.items;
}

fn extractSelectedWithTool(gpa: Allocator, io: Io, archive_path: []const u8, tops: []const []const u8, dest: []const u8, password: ?[]const u8, prog: ?*Progress, resolver: *const conflicts.Resolver) !void {
    if (builtin.os.tag != .windows) return error.Unsupported;
    const stage = try extract.makeStage(gpa, io, dest);
    defer gpa.free(stage);
    defer Io.Dir.cwd().deleteTree(io, stage) catch {};
    try extract.toolExtract(gpa, io, archive_path, stage, password, prog);
    for (tops) |t| {
        const src = try names.safeJoin(gpa, stage, t);
        defer gpa.free(src);
        if (!fs.exists(io, src)) continue;
        // Merge "<stage>/<parent of t>" restricted to t's base name.
        const parent = if (std.mem.findScalarLast(u8, t, '/')) |i| t[0..i] else "";
        const base = t[if (parent.len == 0) 0 else parent.len + 1..];
        const root = if (parent.len == 0) try gpa.dupe(u8, stage) else try names.safeJoin(gpa, stage, parent);
        defer gpa.free(root);
        const out = try names.safeJoin(gpa, dest, base);
        defer gpa.free(out);
        if (fs.isDir(io, src)) {
            try resolver.dirTarget(io, base, out);
            try extract.mergeStaged(gpa, io, root, base, dest, prog, resolver);
        } else if (try resolver.fileTarget(gpa, io, base, out)) |target| {
            defer gpa.free(target);
            try Io.Dir.rename(.cwd(), src, .cwd(), target, io);
        }
    }
}
