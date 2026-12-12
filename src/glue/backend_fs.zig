//! The real `app.Backend`: core/fs behind the vtable the app state uses.
//! Adapters: `statEntries` returns a `Listing`, `pauseTransfer` is
//! pause/resume, `createEntry` is createDir/createFile, `copyInto` is one
//! keep-both copy. Jobs (`Transfers`, `Deletes`, `FolderSizes`) run on
//! core/jobs workers; the watcher reports changed folders (Windows).
const std = @import("std");
const fs = @import("../core/fs/fs.zig");
const app = @import("../app/app.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Backend = app.Backend;
const JobId = app.backend.JobId;

pub const FsBackend = struct {
    gpa: Allocator,
    io: Io,
    home: []u8,
    cwd: []u8,
    quick_arena: std.heap.ArenaAllocator,
    quick: []const fs.QuickAccessItem = &.{},
    watcher: *fs.Watcher,
    transfers: fs.Transfers,
    deletes: fs.Deletes,
    sizes: fs.FolderSizes,

    /// Heap-allocated: jobs and the watcher keep pointers into it.
    pub fn create(gpa: Allocator, io: Io) !*FsBackend {
        const b = try gpa.create(FsBackend);
        errdefer gpa.destroy(b);
        const watcher = try gpa.create(fs.Watcher);
        errdefer gpa.destroy(watcher);
        watcher.* = try fs.Watcher.init(gpa, io);
        errdefer watcher.deinit();
        const home = try fs.homeDir(gpa, io);
        errdefer gpa.free(home);
        const cwd = try fs.currentDir(gpa, io);
        errdefer gpa.free(cwd);
        b.* = .{
            .gpa = gpa,
            .io = io,
            .home = home,
            .cwd = cwd,
            .quick_arena = .init(gpa),
            .watcher = watcher,
            .transfers = .init(gpa, io),
            .deletes = .init(gpa, io, watcher),
            .sizes = .init(gpa, io),
        };
        b.quick = fs.quickAccess(b.quick_arena.allocator(), io) catch &.{};
        return b;
    }

    pub fn destroy(b: *FsBackend) void {
        const gpa = b.gpa;
        b.transfers.deinit();
        b.deletes.deinit();
        b.sizes.deinit();
        b.watcher.deinit();
        gpa.destroy(b.watcher);
        b.quick_arena.deinit();
        gpa.free(b.home);
        gpa.free(b.cwd);
        gpa.destroy(b);
    }

    pub fn iface(b: *FsBackend) Backend {
        return .{ .ctx = b, .vtable = &vtable };
    }

    /// Replaces the working folder (a launch's `[path]`, resolved).
    pub fn setCurrentDir(b: *FsBackend, path: []const u8) !void {
        const copy = try b.gpa.dupe(u8, path);
        b.gpa.free(b.cwd);
        b.cwd = copy;
    }

    fn self(ctx: *anyopaque) *FsBackend {
        return @ptrCast(@alignCast(ctx));
    }

    fn homeDir(ctx: *anyopaque) []const u8 {
        return self(ctx).home;
    }
    fn currentDir(ctx: *anyopaque) []const u8 {
        return self(ctx).cwd;
    }
    fn quickAccess(ctx: *anyopaque) []const fs.QuickAccessItem {
        return self(ctx).quick;
    }

    fn listDir(ctx: *anyopaque, gpa: Allocator, path: []const u8, show_hidden: bool) anyerror!fs.Listing {
        return fs.listDir(gpa, self(ctx).io, path, show_hidden);
    }

    fn statEntries(ctx: *anyopaque, gpa: Allocator, list: []const []const u8) anyerror!fs.Listing {
        var l: fs.Listing = .{ .arena = .init(gpa), .path = "", .entries = &.{} };
        errdefer l.arena.deinit();
        l.entries = try fs.statEntries(l.arena.allocator(), self(ctx).io, list);
        return l;
    }

    fn renameEntry(ctx: *anyopaque, gpa: Allocator, path: []const u8, new_name: []const u8) anyerror![]u8 {
        return fs.renameEntry(gpa, self(ctx).io, path, new_name);
    }

    fn createEntry(ctx: *anyopaque, gpa: Allocator, dir: []const u8, name: []const u8, folder: bool) anyerror![]u8 {
        const io = self(ctx).io;
        return if (folder) fs.createDir(gpa, io, dir, name) else fs.createFile(gpa, io, dir, name);
    }

    fn moveExact(ctx: *anyopaque, from: []const u8, to: []const u8) anyerror!void {
        const b = self(ctx);
        return fs.moveExact(b.gpa, b.io, from, to);
    }

    fn copyInto(ctx: *anyopaque, gpa: Allocator, from: []const u8, dest_dir: []const u8) anyerror![]u8 {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const pair = (try fs.transferEntryWithPolicy(arena.allocator(), gpa, self(ctx).io, from, dest_dir, .copy, .keep_both)) orelse return error.FileNotFound;
        return gpa.dupe(u8, pair.to);
    }

    fn deleteEntries(ctx: *anyopaque, list: []const []const u8) anyerror!void {
        const b = self(ctx);
        _ = try fs.deleteEntries(b.io, list, b.watcher);
    }

    fn startTransfer(ctx: *anyopaque, plan: []const fs.TransferPlanItem, dest_dir: []const u8, kind: fs.TransferKind) anyerror!JobId {
        return @as(JobId, try self(ctx).transfers.start(plan, dest_dir, kind, .{}));
    }
    fn pollTransfer(ctx: *anyopaque, arena: Allocator, id: JobId) anyerror!?fs.TransferProgress {
        return self(ctx).transfers.poll(core(id), arena);
    }
    fn pauseTransfer(ctx: *anyopaque, id: JobId, paused: bool) void {
        const t = &self(ctx).transfers;
        if (paused) t.pause(core(id)) else t.@"resume"(core(id));
    }
    fn cancelTransfer(ctx: *anyopaque, id: JobId) void {
        self(ctx).transfers.cancel(core(id));
    }
    fn releaseTransfer(ctx: *anyopaque, id: JobId) void {
        self(ctx).transfers.release(core(id));
    }

    fn startDelete(ctx: *anyopaque, list: []const []const u8) anyerror!JobId {
        return @as(JobId, try self(ctx).deletes.start(list));
    }
    fn pollDelete(ctx: *anyopaque, arena: Allocator, id: JobId) anyerror!?fs.DeleteProgress {
        return self(ctx).deletes.poll(core(id), arena);
    }
    fn cancelDelete(ctx: *anyopaque, id: JobId) void {
        self(ctx).deletes.cancel(core(id));
    }
    fn releaseDelete(ctx: *anyopaque, id: JobId) void {
        self(ctx).deletes.release(core(id));
    }

    fn startFolderSize(ctx: *anyopaque, list: []const []const u8) anyerror!JobId {
        return @as(JobId, try self(ctx).sizes.start(list));
    }
    fn pollFolderSize(ctx: *anyopaque, arena: Allocator, id: JobId) anyerror!?fs.FolderSizeProgress {
        return self(ctx).sizes.poll(core(id), arena);
    }
    fn cancelFolderSize(ctx: *anyopaque, id: JobId) void {
        self(ctx).sizes.cancel(core(id));
    }
    fn releaseFolderSize(ctx: *anyopaque, id: JobId) void {
        self(ctx).sizes.release(core(id));
    }

    /// Core's job ids are 32-bit; app's carry them in 64.
    fn core(id: JobId) u32 {
        return @intCast(id);
    }

    fn setWatchedDirs(ctx: *anyopaque, list: []const []const u8) void {
        self(ctx).watcher.setWatchedDirs(list) catch {};
    }

    fn takeDirChanges(ctx: *anyopaque, gpa: Allocator) anyerror![][]u8 {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const keys = try self(ctx).watcher.takeDirChanges(arena.allocator());
        const out = try gpa.alloc([]u8, keys.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |o| gpa.free(o);
            gpa.free(out);
        }
        for (keys) |k| {
            out[n] = try gpa.dupe(u8, k);
            n += 1;
        }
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
        .pauseTransfer = pauseTransfer,
        .cancelTransfer = cancelTransfer,
        .releaseTransfer = releaseTransfer,
        .startDelete = startDelete,
        .pollDelete = pollDelete,
        .cancelDelete = cancelDelete,
        .releaseDelete = releaseDelete,
        .startFolderSize = startFolderSize,
        .pollFolderSize = pollFolderSize,
        .cancelFolderSize = cancelFolderSize,
        .releaseFolderSize = releaseFolderSize,
        .setWatchedDirs = setWatchedDirs,
        .takeDirChanges = takeDirChanges,
    };
};

test "the real backend lists, creates, renames and copies in a temp dir" {
    const t = std.testing;
    const gpa = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const b = try FsBackend.create(gpa, io);
    defer b.destroy();
    const be = b.iface();
    const dir = try be.createEntry(gpa, root, "sub", true);
    defer gpa.free(dir);
    const file = try be.createEntry(gpa, root, "a.txt", false);
    defer gpa.free(file);
    var l = try be.listDir(gpa, root, false);
    defer l.deinit();
    try t.expectEqual(@as(usize, 2), l.entries.len);
    const renamed = try be.renameEntry(gpa, file, "b.txt");
    defer gpa.free(renamed);
    const copied = try be.copyInto(gpa, renamed, dir);
    defer gpa.free(copied);
    var st = try be.statEntries(gpa, &.{ renamed, copied, "/definitely/missing" });
    defer st.deinit();
    try t.expectEqual(@as(usize, 2), st.entries.len);
    try be.deleteEntries(&.{dir});
    try t.expect(!fs.exists(io, copied));
}
