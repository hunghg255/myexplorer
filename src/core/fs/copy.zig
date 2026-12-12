//! The copy/move engine shared by the synchronous operations and the
//! transfer jobs: chunked file copies with pause/cancel checkpoints,
//! folder trees, moves that fall back to copy+delete across drives, and
//! the backup swap that makes "overwrite" atomic (VeloFiles' ops.rs and
//! transfer.rs).
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const paths = @import("paths.zig");
const win = @import("win.zig");
const jobs = @import("../jobs.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const chunk_size = 256 * 1024;

/// Pause, cancel and byte progress of a running transfer. Synchronous
/// operations pass `null` where a `?*Control` is taken.
pub const Control = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    paused: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    transferred: std.atomic.Value(u64) = .init(0),
    /// Tests only: a sleep after each chunk, so pause/cancel can land mid-file.
    throttle_ns: u64 = 0,
    /// Links (symlinks, junctions) inside folders that could not be made
    /// again at the destination (Windows without the privilege): skipped.
    skipped_links: std.atomic.Value(u32) = .init(0),
    /// Why a move's source could not be removed (`error.SourceNotRemoved`).
    remove_error: ?anyerror = null,
    /// Tests only: moves copy then delete as across drives.
    force_copy: bool = false,
    /// Tests only: replaces the removal of a moved source.
    remove_hook: ?*const fn (io: Io, path: []const u8) anyerror!void = null,

    /// Waits while paused; error.Cancelled once cancelled (or once the
    /// app shuts its jobs down: a paused transfer never holds up the exit).
    pub fn checkpoint(c: *Control) error{Cancelled}!void {
        if (c.stopped()) return error.Cancelled;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        while (c.paused and !c.stopped()) {
            const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(jobs.poll_ms), .clock = .awake } };
            c.cond.waitTimeout(c.io, &c.mutex, timeout) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return error.Cancelled,
            };
        }
        if (c.stopped()) return error.Cancelled;
    }

    fn stopped(c: *const Control) bool {
        return c.cancel.load(.acquire) or jobs.shuttingDown();
    }

    pub fn setPaused(c: *Control, paused: bool) void {
        c.mutex.lockUncancelable(c.io);
        c.paused = paused;
        c.mutex.unlock(c.io);
        c.cond.broadcast(c.io);
    }

    pub fn requestCancel(c: *Control) void {
        c.mutex.lockUncancelable(c.io);
        c.cancel.store(true, .release);
        c.paused = false;
        c.mutex.unlock(c.io);
        c.cond.broadcast(c.io);
    }

    fn add(c: *Control, n: u64) void {
        _ = c.transferred.fetchAdd(n, .monotonic);
        if (c.throttle_ns > 0) c.io.sleep(.fromNanoseconds(c.throttle_ns), .awake) catch {};
    }
};

fn check(ctl: ?*Control) error{Cancelled}!void {
    if (ctl) |c| try c.checkpoint();
}

/// Copies the file `src` to the new file `dst` (which must not exist),
/// `buf` at a time; a failed or cancelled copy removes `dst`.
pub fn copyFile(io: Io, src: []const u8, dst: []const u8, buf: []u8, ctl: ?*Control) !void {
    try check(ctl);
    const cwd = Io.Dir.cwd();
    var in = try cwd.openFile(io, src, .{});
    defer in.close(io);
    var out = try cwd.createFile(io, dst, .{ .exclusive = true });
    var ok = false;
    defer if (!ok) cwd.deleteFile(io, dst) catch {};
    defer out.close(io);
    var offset: u64 = 0;
    while (true) {
        try check(ctl);
        const n = try in.readPositional(io, &.{buf}, offset);
        if (n == 0) break;
        try out.writePositionalAll(io, buf[0..n], offset);
        offset += n;
        if (ctl) |c| c.add(n);
    }
    if (in.stat(io)) |st| out.setPermissions(io, st.permissions) catch {} else |_| {}
    ok = true;
}

const FileTask = struct { src: []const u8, dst: []const u8 };

/// What a folder copy makes, collected before anything is written.
const Tree = struct {
    dirs: std.ArrayList([]const u8) = .empty,
    files: std.ArrayList(FileTask) = .empty,
    /// Symlinks and junctions: made again as links, never followed (a
    /// link to a parent folder would otherwise recurse without end).
    links: std.ArrayList(FileTask) = .empty,
};

/// Copies `src` (a file or a folder tree) to the new path `dst`. The tree
/// is scanned first, then folders are made, files copied and links made
/// again as links; on failure or cancel the partial copy at `dst` is
/// removed. `src` itself is followed when it is a link (what was picked).
pub fn copyTree(gpa: Allocator, io: Io, src: []const u8, dst: []const u8, buf: []u8, ctl: ?*Control) anyerror!void {
    try check(ctl);
    const st = try Io.Dir.cwd().statFile(io, src, .{});
    if (st.kind != .directory) return copyFile(io, src, dst, buf, ctl);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tree: Tree = .{};
    try collect(arena, io, src, dst, &tree, ctl);

    try Io.Dir.cwd().createDir(io, dst, .default_dir);
    copyCollected(io, &tree, buf, ctl) catch |err| {
        Io.Dir.cwd().deleteTree(io, dst) catch {};
        return err;
    };
}

fn copyCollected(io: Io, tree: *const Tree, buf: []u8, ctl: ?*Control) !void {
    for (tree.dirs.items) |d| {
        try check(ctl);
        try Io.Dir.cwd().createDir(io, d, .default_dir);
    }
    for (tree.files.items) |f| try copyFile(io, f.src, f.dst, buf, ctl);
    for (tree.links.items) |l| {
        try check(ctl);
        copyLink(io, l.src, l.dst) catch |err| switch (err) {
            // Windows makes symlinks only with the privilege (or developer
            // mode): the link is skipped and counted, its target untouched.
            error.AccessDenied, error.PermissionDenied => if (builtin.os.tag == .windows) {
                if (ctl) |c| _ = c.skipped_links.fetchAdd(1, .monotonic);
            } else return err,
            else => return err,
        };
    }
}

/// Makes the link `dst` pointing where the link `src` points.
fn copyLink(io: Io, src: []const u8, dst: []const u8) !void {
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, src, &target_buf);
    const is_dir = if (builtin.os.tag == .windows) blk: {
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        break :blk if (win.attrs(fba.allocator(), src)) |a| a.isDir() else false;
    } else false;
    try Io.Dir.cwd().symLink(io, target_buf[0..n], dst, .{ .is_directory = is_dir });
}

/// The kind of `name` in `dir`, links not followed. On Windows real links
/// and junctions are `.sym_link`; cloud placeholders are files or folders.
fn entryKind(io: Io, dir: Io.Dir, name: []const u8) !Io.File.Kind {
    const st = try dir.statFile(io, name, .{ .follow_symlinks = false });
    return st.kind;
}

fn collect(arena: Allocator, io: Io, src: []const u8, dst: []const u8, tree: *Tree, ctl: ?*Control) !void {
    try check(ctl);
    var dir = try Io.Dir.cwd().openDir(io, src, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try check(ctl);
        const child_src = try paths.join(arena, src, e.name);
        const child_dst = try paths.join(arena, dst, e.name);
        switch (try entryKind(io, dir, e.name)) {
            .directory => {
                try tree.dirs.append(arena, child_dst);
                try collect(arena, io, child_src, child_dst, tree, ctl);
            },
            .sym_link => try tree.links.append(arena, .{ .src = child_src, .dst = child_dst }),
            else => try tree.files.append(arena, .{ .src = child_src, .dst = child_dst }),
        }
    }
}

/// Total bytes of the files under `path` (0 when it cannot be read).
pub fn measure(io: Io, path: []const u8, ctl: ?*Control) error{Cancelled}!u64 {
    try check(ctl);
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    if (st.kind != .directory) return st.size;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    return measureDir(io, dir, ctl);
}

fn measureDir(io: Io, dir: Io.Dir, ctl: ?*Control) error{Cancelled}!u64 {
    var total: u64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        try check(ctl);
        // Links are copied as links: nothing below them is counted.
        const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .sym_link) continue;
        if (st.kind == .directory) {
            var sub = dir.openDir(io, e.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            total +|= try measureDir(io, sub, ctl);
        } else total +|= st.size;
    }
    return total;
}

/// Removes a file or a folder tree.
pub fn removePath(io: Io, path: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const st = try cwd.statFile(io, path, .{ .follow_symlinks = false });
    if (st.kind == .directory) return cwd.deleteTree(io, path);
    if (builtin.os.tag == .windows and st.kind == .sym_link) {
        // A folder symlink or junction goes with RemoveDirectoryW (its target stays).
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        if (win.attrs(fba.allocator(), path)) |a| if (a.isDir()) return cwd.deleteDir(io, path);
    }
    return cwd.deleteFile(io, path);
}

/// Moves `src` to the new path `dst`: a rename, or copy then delete
/// across drives. `item_bytes` counts as progress for a rename.
///
/// Once the copy is complete, `dst` is committed: if removing the source
/// then fails part way (a locked file), the error is
/// `error.SourceNotRemoved` (the reason in `ctl.remove_error`), `dst`
/// stays whole and what could not be deleted stays at `src`. Nothing is
/// rolled back: files already deleted from `src` exist only at `dst`.
pub fn movePath(gpa: Allocator, io: Io, src: []const u8, dst: []const u8, item_bytes: u64, buf: []u8, ctl: ?*Control) anyerror!void {
    try check(ctl);
    const force_copy = if (ctl) |c| c.force_copy else false;
    if (force_copy) {} else if (Io.Dir.rename(.cwd(), src, .cwd(), dst, io)) {
        if (ctl) |c| _ = c.transferred.fetchAdd(item_bytes, .monotonic);
        return;
    } else |err| switch (err) {
        error.CrossDevice => {},
        else => return err,
    }
    try copyTree(gpa, io, src, dst, buf, ctl);
    const hook = if (ctl) |c| c.remove_hook else null;
    const removed = if (hook) |h| h(io, src) else removePath(io, src);
    removed catch |err| {
        if (ctl) |c| c.remove_error = err;
        return error.SourceNotRemoved;
    };
}

var backup_seq: std.atomic.Value(u64) = .init(1);

/// A free `.velofiles_replace_tmp_<nanos>_<seq>` path in `dest_dir`.
pub fn uniqueTempBackup(gpa: Allocator, io: Io, dest_dir: []const u8) ![]u8 {
    const stamp = Io.Timestamp.now(io, .real).nanoseconds;
    while (true) {
        const seq = backup_seq.fetchAdd(1, .monotonic);
        const name = try gpa.print(".velofiles_replace_tmp_{d}_{d}", .{ stamp, seq });
        defer gpa.free(name);
        const candidate = try paths.join(gpa, dest_dir, name);
        if (!paths.exists(io, candidate)) return candidate;
        gpa.free(candidate);
    }
}

/// Copies or moves `src` to `dst`. With `overwrite`, the existing `dst`
/// is first renamed to a backup, deleted on success, restored on failure
/// (except after a move whose copy completed: see `movePath`).
pub fn executeTarget(gpa: Allocator, io: Io, src: []const u8, dst: []const u8, dest_dir: []const u8, kind: types.TransferKind, overwrite: bool, item_bytes: u64, buf: []u8, ctl: ?*Control) anyerror!void {
    if (!overwrite) return run(gpa, io, src, dst, kind, item_bytes, buf, ctl);
    const backup = try uniqueTempBackup(gpa, io, dest_dir);
    defer gpa.free(backup);
    try Io.Dir.rename(.cwd(), dst, .cwd(), backup, io);
    run(gpa, io, src, dst, kind, item_bytes, buf, ctl) catch |err| {
        if (err == error.SourceNotRemoved) {
            // The new `dst` is complete and part of the source may be gone
            // already: keep it, drop the old destination as on success.
            removePath(io, backup) catch {};
            return err;
        }
        if (paths.exists(io, dst)) removePath(io, dst) catch {};
        Io.Dir.rename(.cwd(), backup, .cwd(), dst, io) catch {};
        return err;
    };
    removePath(io, backup) catch {};
}

fn run(gpa: Allocator, io: Io, src: []const u8, dst: []const u8, kind: types.TransferKind, item_bytes: u64, buf: []u8, ctl: ?*Control) anyerror!void {
    return switch (kind) {
        .copy => copyTree(gpa, io, src, dst, buf, ctl),
        .move => movePath(gpa, io, src, dst, item_bytes, buf, ctl),
    };
}

/// Whether two existing paths are the same entry (canonical paths), else plain equality.
pub fn sameExistingPath(gpa: Allocator, io: Io, a: []const u8, b: []const u8) bool {
    const ca = Io.Dir.cwd().realPathFileAlloc(io, a, gpa) catch return std.mem.eql(u8, a, b);
    defer gpa.free(ca);
    const cb = Io.Dir.cwd().realPathFileAlloc(io, b, gpa) catch return std.mem.eql(u8, a, b);
    defer gpa.free(cb);
    return if (paths.native == .windows) std.ascii.eqlIgnoreCase(ca, cb) else std.mem.eql(u8, ca, cb);
}

/// error.IntoItself when `dest_dir` is the folder `src` or lies inside it.
pub fn checkNotIntoItself(gpa: Allocator, io: Io, src: []const u8, dest_dir: []const u8) !void {
    const parent = try Io.Dir.cwd().realPathFileAlloc(io, dest_dir, gpa);
    defer gpa.free(parent);
    const original = try Io.Dir.cwd().realPathFileAlloc(io, src, gpa);
    defer gpa.free(original);
    if (paths.pathStartsWith(parent, original)) return error.IntoItself;
}

pub const Outcome = struct { pair: types.TransferPair, overwritten: bool };

/// Transfers `src` into `dest_dir` under `policy`: the same name when
/// free; else skip (null), keep both (`name - Copy`) or overwrite.
/// The pair's strings are owned by `gpa`.
pub fn transferOne(gpa: Allocator, io: Io, src: []const u8, dest_dir: []const u8, kind: types.TransferKind, policy: types.ConflictPolicy, item_bytes: u64, buf: []u8, ctl: ?*Control) anyerror!?Outcome {
    try check(ctl);
    const st = try Io.Dir.cwd().statFile(io, src, .{});
    const name = paths.baseName(src);
    if (name.len == 0) return error.InvalidSource;
    if (st.kind == .directory) try checkNotIntoItself(gpa, io, src, dest_dir);

    var dst = try paths.join(gpa, dest_dir, name);
    errdefer gpa.free(dst);
    var overwrite = false;
    if (paths.exists(io, dst)) switch (policy) {
        .skip => {
            gpa.free(dst);
            return null;
        },
        .keep_both => {
            const unique = try paths.uniqueDestination(gpa, io, dest_dir, name, null);
            gpa.free(dst);
            dst = unique;
        },
        .overwrite => {
            if (sameExistingPath(gpa, io, src, dst)) return error.OverwriteSelf;
            overwrite = true;
        },
    };
    try executeTarget(gpa, io, src, dst, dest_dir, kind, overwrite, item_bytes, buf, ctl);
    return .{ .pair = .{ .from = try gpa.dupe(u8, src), .to = dst }, .overwritten = overwrite };
}
