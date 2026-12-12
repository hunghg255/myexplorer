//! An in-memory file system behind `Backend`, for tests. Jobs finish when
//! started; `fail_after` makes the next transfer stop after n items.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const backend = @import("backend.zig");
const paths = @import("paths.zig");
const str = @import("strings.zig");
const Allocator = std.mem.Allocator;
const Backend = backend.Backend;

pub const Node = struct { path: []const u8, is_dir: bool, size: u64 = 0, modified_ms: i64 = 1 };

const JobResult = struct {
    completed: []types.TransferPair,
    error_message: ?[]const u8,
    overwritten: []const []const u8 = &.{},

    fn deinit(r: JobResult, gpa: Allocator) void {
        for (r.completed) |p| {
            gpa.free(p.from);
            gpa.free(p.to);
        }
        gpa.free(r.completed);
        if (r.error_message) |m| gpa.free(m);
        for (r.overwritten) |o| gpa.free(o);
        gpa.free(r.overwritten);
    }
};

const Job = struct {
    id: backend.JobId,
    result: JobResult,
    total: u64,
    skipped: u32,
    folder_sizes: []types.FolderSize = &.{},
};

pub const FakeBackend = struct {
    gpa: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    jobs: std.ArrayList(Job) = .empty,
    next_job: backend.JobId = 1,
    home: []const u8 = "C:\\Users\\me",
    cwd: []const u8 = "C:\\Users\\me",
    quick: []const types.QuickAccessItem = &.{},
    watched: std.ArrayList([]const u8) = .empty,
    changes: std.ArrayList([]const u8) = .empty,
    fail_after: ?usize = null,

    pub fn init(gpa: Allocator) FakeBackend {
        return .{ .gpa = gpa };
    }

    pub fn deinit(f: *FakeBackend) void {
        for (f.nodes.items) |n| f.gpa.free(n.path);
        f.nodes.deinit(f.gpa);
        for (f.jobs.items) |j| freeJob(f.gpa, j);
        f.jobs.deinit(f.gpa);
        str.freeList(f.gpa, &f.watched);
        str.freeList(f.gpa, &f.changes);
    }

    fn freeJob(gpa: Allocator, j: Job) void {
        j.result.deinit(gpa);
        for (j.folder_sizes) |s| gpa.free(s.path);
        gpa.free(j.folder_sizes);
    }

    pub fn add(f: *FakeBackend, path: []const u8, is_dir: bool, size: u64) !void {
        try f.nodes.append(f.gpa, .{ .path = try f.gpa.dupe(u8, path), .is_dir = is_dir, .size = size });
    }

    pub fn find(f: *const FakeBackend, path: []const u8) ?usize {
        for (f.nodes.items, 0..) |n, i| if (paths.pathsEqual(n.path, path)) return i;
        return null;
    }

    pub fn exists(f: *const FakeBackend, path: []const u8) bool {
        return f.find(path) != null;
    }

    pub fn backendIface(f: *FakeBackend) Backend {
        return .{ .ctx = f, .vtable = &vtable };
    }

    fn self(ctx: *anyopaque) *FakeBackend {
        return @ptrCast(@alignCast(ctx));
    }

    fn entryOf(a: Allocator, n: Node) !types.FileEntry {
        const name = paths.folderTitle(n.path);
        const ext = if (n.is_dir) "" else blk: {
            const e = str.splitName(name, false).ext;
            break :blk if (e.len > 0) try str.lower(a, e[1..]) else "";
        };
        return .{
            .name = try a.dupe(u8, name),
            .path = try a.dupe(u8, n.path),
            .is_dir = n.is_dir,
            .is_hidden = name.len > 0 and name[0] == '.',
            .size = if (n.is_dir) 0 else n.size,
            .modified_ms = n.modified_ms,
            .extension = ext,
            .kind = if (n.is_dir) .folder else .document,
        };
    }

    fn listDir(ctx: *anyopaque, gpa: Allocator, path: []const u8, show_hidden: bool) anyerror!types.Listing {
        const f = self(ctx);
        if (f.find(path) == null) return error.FileNotFound;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(types.FileEntry) = .empty;
        for (f.nodes.items) |n| {
            const parent = paths.parentDir(n.path) orelse continue;
            if (!paths.pathsEqual(parent, path)) continue;
            const e = try entryOf(a, n);
            if (e.is_hidden and !show_hidden) continue;
            try list.append(a, e);
        }
        return .{ .arena = arena, .path = try a.dupe(u8, path), .entries = list.items };
    }

    fn statEntries(ctx: *anyopaque, gpa: Allocator, ps: []const []const u8) anyerror!types.Listing {
        const f = self(ctx);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(types.FileEntry) = .empty;
        for (ps) |p| if (f.find(p)) |i| try list.append(a, try entryOf(a, f.nodes.items[i]));
        return .{ .arena = arena, .path = "", .entries = list.items };
    }

    /// Moves `from` (and what is below it) to `to`.
    fn relocate(f: *FakeBackend, from: []const u8, to: []const u8) !void {
        if (f.find(to) != null) return error.PathAlreadyExists;
        if (f.find(from) == null) return error.FileNotFound;
        for (f.nodes.items) |*n| {
            if (!paths.isSameOrBelow(n.path, from)) continue;
            const rest = n.path[str.trimSeps(from).len..];
            const np = try f.gpa.print("{s}{s}", .{ to, rest });
            f.gpa.free(n.path);
            n.path = np;
        }
    }

    fn renameEntry(ctx: *anyopaque, gpa: Allocator, path: []const u8, new_name: []const u8) anyerror![]u8 {
        const f = self(ctx);
        const parent = paths.parentDir(path) orelse return error.InvalidPath;
        const to = try paths.join(gpa, parent, new_name);
        errdefer gpa.free(to);
        if (f.find(to)) |i| if (!paths.pathsEqual(f.nodes.items[i].path, path)) return error.PathAlreadyExists;
        if (paths.pathsEqual(to, path)) return to;
        try f.relocate(path, to);
        return to;
    }

    fn createEntry(ctx: *anyopaque, gpa: Allocator, dir: []const u8, name: []const u8, folder: bool) anyerror![]u8 {
        const f = self(ctx);
        const p = try paths.join(gpa, dir, name);
        errdefer gpa.free(p);
        if (f.find(p) != null) return error.PathAlreadyExists;
        try f.add(p, folder, 0);
        return p;
    }

    fn moveExact(ctx: *anyopaque, from: []const u8, to: []const u8) anyerror!void {
        try self(ctx).relocate(from, to);
    }

    fn uniqueName(f: *FakeBackend, gpa: Allocator, dir: []const u8, name: []const u8, is_dir: bool) ![]u8 {
        const first = try paths.join(gpa, dir, name);
        if (f.find(first) == null) return first;
        gpa.free(first);
        const parts = str.splitName(name, is_dir);
        var n: usize = 1;
        while (true) : (n += 1) {
            const candidate = if (n == 1)
                try gpa.print("{s} - Copy{s}", .{ parts.stem, parts.ext })
            else
                try gpa.print("{s} - Copy ({d}){s}", .{ parts.stem, n, parts.ext });
            defer gpa.free(candidate);
            const p = try paths.join(gpa, dir, candidate);
            if (f.find(p) == null) return p;
            gpa.free(p);
        }
    }

    fn copyTree(f: *FakeBackend, from: []const u8, to: []const u8) !void {
        const count = f.nodes.items.len;
        for (0..count) |i| {
            const n = f.nodes.items[i];
            if (!paths.isSameOrBelow(n.path, from)) continue;
            const np = try f.gpa.print("{s}{s}", .{ to, n.path[str.trimSeps(from).len..] });
            try f.nodes.append(f.gpa, .{ .path = np, .is_dir = n.is_dir, .size = n.size });
        }
    }

    fn copyInto(ctx: *anyopaque, gpa: Allocator, from: []const u8, dest: []const u8) anyerror![]u8 {
        const f = self(ctx);
        const i = f.find(from) orelse return error.FileNotFound;
        const to = try f.uniqueName(gpa, dest, paths.folderTitle(from), f.nodes.items[i].is_dir);
        errdefer gpa.free(to);
        try f.copyTree(from, to);
        return to;
    }

    fn deleteEntries(ctx: *anyopaque, ps: []const []const u8) anyerror!void {
        const f = self(ctx);
        for (ps) |p| {
            var i: usize = 0;
            while (i < f.nodes.items.len) {
                if (paths.isSameOrBelow(f.nodes.items[i].path, p)) {
                    f.gpa.free(f.nodes.orderedRemove(i).path);
                } else i += 1;
            }
        }
    }

    fn startTransfer(ctx: *anyopaque, plan: []const types.TransferPlanItem, dest: []const u8, kind: types.TransferKind) anyerror!backend.JobId {
        const f = self(ctx);
        const gpa = f.gpa;
        var done: std.ArrayList(types.TransferPair) = .empty;
        var err: ?[]const u8 = null;
        var skipped: u32 = 0;
        var overwritten: std.ArrayList([]const u8) = .empty;
        for (plan, 0..) |item, idx| {
            if (f.fail_after) |n| if (idx >= n) {
                err = try gpa.dupe(u8, "Access is denied.");
                break;
            };
            const name = paths.folderTitle(item.source);
            const si = f.find(item.source) orelse continue;
            const is_dir = f.nodes.items[si].is_dir;
            const target = try paths.join(gpa, dest, name);
            var to: []u8 = target;
            if (f.find(target) != null) switch (item.policy) {
                .skip => {
                    gpa.free(target);
                    skipped += 1;
                    continue;
                },
                .overwrite => {
                    try deleteEntries(ctx, &.{target});
                    try overwritten.append(gpa, try gpa.dupe(u8, target));
                },
                .keep_both => {
                    gpa.free(target);
                    to = try f.uniqueName(gpa, dest, name, is_dir);
                },
            };
            if (kind == .copy) try f.copyTree(item.source, to) else try f.relocate(item.source, to);
            try done.append(gpa, .{ .from = try gpa.dupe(u8, item.source), .to = to });
        }
        f.fail_after = null;
        const id = f.next_job;
        f.next_job += 1;
        try f.jobs.append(gpa, .{ .id = id, .result = .{ .completed = try done.toOwnedSlice(gpa), .error_message = err, .overwritten = try overwritten.toOwnedSlice(gpa) }, .total = plan.len, .skipped = skipped });
        return id;
    }

    fn job(f: *FakeBackend, id: backend.JobId) ?*Job {
        for (f.jobs.items) |*j| if (j.id == id) return j;
        return null;
    }

    fn pollTransfer(ctx: *anyopaque, arena: Allocator, id: backend.JobId) anyerror!?types.TransferProgress {
        const j = self(ctx).job(id) orelse return null;
        const done = try arena.alloc(types.TransferPair, j.result.completed.len);
        for (j.result.completed, done) |p, *o| o.* = .{ .from = try arena.dupe(u8, p.from), .to = try arena.dupe(u8, p.to) };
        const over = try arena.alloc([]const u8, j.result.overwritten.len);
        for (j.result.overwritten, over) |p, *o| o.* = try arena.dupe(u8, p);
        return .{
            .state = if (j.result.error_message != null) .failed else .done,
            .total_bytes = 0,
            .transferred_bytes = 0,
            .total_items = j.total,
            .processed_items = j.result.completed.len + j.skipped,
            .current_name = "",
            .bytes_per_sec = 0,
            .skipped_count = j.skipped,
            .error_message = if (j.result.error_message) |m| try arena.dupe(u8, m) else null,
            .completed = done,
            .overwritten_destinations = over,
        };
    }

    fn noop(_: *anyopaque, _: backend.JobId) void {}
    fn noopPause(_: *anyopaque, _: backend.JobId, _: bool) void {}

    fn release(ctx: *anyopaque, id: backend.JobId) void {
        const f = self(ctx);
        for (f.jobs.items, 0..) |j, i| if (j.id == id) {
            freeJob(f.gpa, f.jobs.orderedRemove(i));
            return;
        };
    }

    fn startDelete(ctx: *anyopaque, ps: []const []const u8) anyerror!backend.JobId {
        try deleteEntries(ctx, ps);
        const f = self(ctx);
        const id = f.next_job;
        f.next_job += 1;
        try f.jobs.append(f.gpa, .{ .id = id, .result = .{ .completed = &.{}, .error_message = null }, .total = ps.len, .skipped = 0 });
        return id;
    }

    fn pollDelete(ctx: *anyopaque, _: Allocator, id: backend.JobId) anyerror!?types.DeleteProgress {
        const j = self(ctx).job(id) orelse return null;
        return .{ .state = .done, .total_items = j.total, .processed_items = j.total, .total_bytes = 0, .deleted_bytes = 0, .current_name = "", .error_message = null };
    }

    fn startFolderSize(ctx: *anyopaque, ps: []const []const u8) anyerror!backend.JobId {
        const f = self(ctx);
        const sizes = try f.gpa.alloc(types.FolderSize, ps.len);
        for (ps, sizes) |p, *s| {
            var total: u64 = 0;
            var files: u64 = 0;
            for (f.nodes.items) |n| if (!n.is_dir and paths.isSameOrBelow(n.path, p)) {
                total += n.size;
                files += 1;
            };
            s.* = .{ .path = try f.gpa.dupe(u8, p), .bytes = total, .file_count = files };
        }
        const id = f.next_job;
        f.next_job += 1;
        try f.jobs.append(f.gpa, .{ .id = id, .result = .{ .completed = &.{}, .error_message = null }, .total = ps.len, .skipped = 0, .folder_sizes = sizes });
        return id;
    }

    fn pollFolderSize(ctx: *anyopaque, arena: Allocator, id: backend.JobId) anyerror!?types.FolderSizeProgress {
        const f = self(ctx);
        const j = f.job(id) orelse return null;
        const out = try arena.alloc(types.FolderSize, j.folder_sizes.len);
        for (j.folder_sizes, out) |s, *o| o.* = .{ .path = try arena.dupe(u8, s.path), .bytes = s.bytes, .file_count = s.file_count };
        for (j.folder_sizes) |s| f.gpa.free(s.path);
        f.gpa.free(j.folder_sizes);
        j.folder_sizes = &.{};
        return .{ .done = true, .cancelled = false, .total_folders = j.total, .completed_folders = j.total, .newly_completed = out };
    }

    fn homeDir(ctx: *anyopaque) []const u8 {
        return self(ctx).home;
    }
    fn currentDir(ctx: *anyopaque) []const u8 {
        return self(ctx).cwd;
    }
    fn quickAccess(ctx: *anyopaque) []const types.QuickAccessItem {
        return self(ctx).quick;
    }

    fn setWatchedDirs(ctx: *anyopaque, ps: []const []const u8) void {
        const f = self(ctx);
        for (f.watched.items) |s| f.gpa.free(s);
        f.watched.clearRetainingCapacity();
        for (ps) |p| {
            const d = f.gpa.dupe(u8, p) catch return;
            f.watched.append(f.gpa, d) catch return f.gpa.free(d);
        }
    }

    fn takeDirChanges(ctx: *anyopaque, gpa: Allocator) anyerror![][]u8 {
        const f = self(ctx);
        const out = try gpa.alloc([]u8, f.changes.items.len);
        for (f.changes.items, out) |c, *o| o.* = try gpa.dupe(u8, c);
        for (f.changes.items) |c| f.gpa.free(c);
        f.changes.clearRetainingCapacity();
        return out;
    }

    const vtable: Backend.VTable = .{
        .homeDir = homeDir,
        .currentDir = currentDir,
        .quickAccess = quickAccess,
        .listDir = listDir,
        .statEntries = statEntries,
        .renameEntry = renameEntry,
        .createEntry = createEntry,
        .moveExact = moveExact,
        .copyInto = copyInto,
        .deleteEntries = deleteEntries,
        .startTransfer = startTransfer,
        .pollTransfer = pollTransfer,
        .pauseTransfer = noopPause,
        .cancelTransfer = noop,
        .releaseTransfer = release,
        .startDelete = startDelete,
        .pollDelete = pollDelete,
        .cancelDelete = noop,
        .releaseDelete = release,
        .startFolderSize = startFolderSize,
        .pollFolderSize = pollFolderSize,
        .releaseFolderSize = release,
        .cancelFolderSize = noop,
        .setWatchedDirs = setWatchedDirs,
        .takeDirChanges = takeDirChanges,
    };
};

test "fake file system" {
    const t = std.testing;
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    try fake.add("C:\\", true, 0);
    try fake.add("C:\\a", true, 0);
    try fake.add("C:\\a\\x.txt", false, 10);
    try fake.add("C:\\b", true, 0);
    const b = fake.backendIface();
    var l = try b.listDir(t.allocator, "C:\\a", false);
    defer l.deinit();
    try t.expectEqual(@as(usize, 1), l.entries.len);
    try t.expectEqualStrings("txt", l.entries[0].extension);
    const id = try b.startTransfer(&.{.{ .source = "C:\\a\\x.txt", .policy = .keep_both }}, "C:\\b", .copy);
    const id2 = try b.startTransfer(&.{.{ .source = "C:\\a\\x.txt", .policy = .keep_both }}, "C:\\b", .copy);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const r = (try b.pollTransfer(arena.allocator(), id2)).?;
    try t.expectEqualStrings("C:\\b\\x - Copy.txt", r.completed[0].to);
    b.releaseTransfer(id);
    const np = try b.renameEntry(t.allocator, "C:\\a", "c");
    defer t.allocator.free(np);
    try t.expect(fake.exists("C:\\c\\x.txt"));
    const fs = try b.startFolderSize(&.{"C:\\b"});
    const poll = (try b.pollFolderSize(arena.allocator(), fs)).?;
    try t.expectEqual(@as(u64, 20), poll.newly_completed[0].bytes);
    try b.deleteEntries(&.{"C:\\b"});
    try t.expect(!fake.exists("C:\\b\\x.txt"));
}
