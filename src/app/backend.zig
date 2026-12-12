//! What the app state needs from the OS, as an interface: the real one
//! wraps core/fs (wired in main.zig), tests use `FakeBackend`.
//!
//! Calls marked "quick" are stat-sized and may run on the main thread.
//! Calls marked "blocking" do real I/O: call them from a `jobs` worker.
//! `start*`/`poll*`/`cancel*`/`release*` drive background jobs and return at once.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const Allocator = std.mem.Allocator;

pub const JobId = u64;

pub const Backend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        // quick
        homeDir: *const fn (ctx: *anyopaque) []const u8,
        currentDir: *const fn (ctx: *anyopaque) []const u8,
        quickAccess: *const fn (ctx: *anyopaque) []const types.QuickAccessItem,
        // blocking
        listDir: *const fn (ctx: *anyopaque, gpa: Allocator, path: []const u8, show_hidden: bool) anyerror!types.Listing,
        statEntries: *const fn (ctx: *anyopaque, gpa: Allocator, paths: []const []const u8) anyerror!types.Listing,
        renameEntry: *const fn (ctx: *anyopaque, gpa: Allocator, path: []const u8, new_name: []const u8) anyerror![]u8,
        createEntry: *const fn (ctx: *anyopaque, gpa: Allocator, dir: []const u8, name: []const u8, folder: bool) anyerror![]u8,
        moveExact: *const fn (ctx: *anyopaque, from: []const u8, to: []const u8) anyerror!void,
        copyInto: *const fn (ctx: *anyopaque, gpa: Allocator, from: []const u8, dest_dir: []const u8) anyerror![]u8,
        deleteEntries: *const fn (ctx: *anyopaque, paths: []const []const u8) anyerror!void,
        // jobs
        startTransfer: *const fn (ctx: *anyopaque, plan: []const types.TransferPlanItem, dest_dir: []const u8, kind: types.TransferKind) anyerror!JobId,
        /// Null once the job is unknown (released). Strings and slices go in `arena`.
        pollTransfer: *const fn (ctx: *anyopaque, arena: Allocator, id: JobId) anyerror!?types.TransferProgress,
        pauseTransfer: *const fn (ctx: *anyopaque, id: JobId, paused: bool) void,
        cancelTransfer: *const fn (ctx: *anyopaque, id: JobId) void,
        releaseTransfer: *const fn (ctx: *anyopaque, id: JobId) void,
        startDelete: *const fn (ctx: *anyopaque, paths: []const []const u8) anyerror!JobId,
        pollDelete: *const fn (ctx: *anyopaque, arena: Allocator, id: JobId) anyerror!?types.DeleteProgress,
        cancelDelete: *const fn (ctx: *anyopaque, id: JobId) void,
        releaseDelete: *const fn (ctx: *anyopaque, id: JobId) void,
        startFolderSize: *const fn (ctx: *anyopaque, paths: []const []const u8) anyerror!JobId,
        /// `newly_completed` is drained by each poll; strings go in `arena`.
        pollFolderSize: *const fn (ctx: *anyopaque, arena: Allocator, id: JobId) anyerror!?types.FolderSizeProgress,
        cancelFolderSize: *const fn (ctx: *anyopaque, id: JobId) void,
        releaseFolderSize: *const fn (ctx: *anyopaque, id: JobId) void,
        // watch
        setWatchedDirs: *const fn (ctx: *anyopaque, paths: []const []const u8) void,
        takeDirChanges: *const fn (ctx: *anyopaque, gpa: Allocator) anyerror![][]u8,
    };

    pub fn homeDir(b: Backend) []const u8 {
        return b.vtable.homeDir(b.ctx);
    }
    pub fn currentDir(b: Backend) []const u8 {
        return b.vtable.currentDir(b.ctx);
    }
    pub fn quickAccess(b: Backend) []const types.QuickAccessItem {
        return b.vtable.quickAccess(b.ctx);
    }
    pub fn listDir(b: Backend, gpa: Allocator, path: []const u8, show_hidden: bool) !types.Listing {
        return b.vtable.listDir(b.ctx, gpa, path, show_hidden);
    }
    pub fn statEntries(b: Backend, gpa: Allocator, paths: []const []const u8) !types.Listing {
        return b.vtable.statEntries(b.ctx, gpa, paths);
    }
    pub fn renameEntry(b: Backend, gpa: Allocator, path: []const u8, new_name: []const u8) ![]u8 {
        return b.vtable.renameEntry(b.ctx, gpa, path, new_name);
    }
    pub fn createEntry(b: Backend, gpa: Allocator, dir: []const u8, name: []const u8, folder: bool) ![]u8 {
        return b.vtable.createEntry(b.ctx, gpa, dir, name, folder);
    }
    pub fn moveExact(b: Backend, from: []const u8, to: []const u8) !void {
        return b.vtable.moveExact(b.ctx, from, to);
    }
    pub fn copyInto(b: Backend, gpa: Allocator, from: []const u8, dest_dir: []const u8) ![]u8 {
        return b.vtable.copyInto(b.ctx, gpa, from, dest_dir);
    }
    pub fn deleteEntries(b: Backend, paths: []const []const u8) !void {
        return b.vtable.deleteEntries(b.ctx, paths);
    }
    pub fn startTransfer(b: Backend, plan: []const types.TransferPlanItem, dest: []const u8, kind: types.TransferKind) !JobId {
        return b.vtable.startTransfer(b.ctx, plan, dest, kind);
    }
    pub fn pollTransfer(b: Backend, arena: Allocator, id: JobId) !?types.TransferProgress {
        return b.vtable.pollTransfer(b.ctx, arena, id);
    }
    pub fn pauseTransfer(b: Backend, id: JobId, paused: bool) void {
        b.vtable.pauseTransfer(b.ctx, id, paused);
    }
    pub fn cancelTransfer(b: Backend, id: JobId) void {
        b.vtable.cancelTransfer(b.ctx, id);
    }
    pub fn releaseTransfer(b: Backend, id: JobId) void {
        b.vtable.releaseTransfer(b.ctx, id);
    }
    pub fn startDelete(b: Backend, paths: []const []const u8) !JobId {
        return b.vtable.startDelete(b.ctx, paths);
    }
    pub fn pollDelete(b: Backend, arena: Allocator, id: JobId) !?types.DeleteProgress {
        return b.vtable.pollDelete(b.ctx, arena, id);
    }
    pub fn cancelDelete(b: Backend, id: JobId) void {
        b.vtable.cancelDelete(b.ctx, id);
    }
    pub fn releaseDelete(b: Backend, id: JobId) void {
        b.vtable.releaseDelete(b.ctx, id);
    }
    pub fn startFolderSize(b: Backend, paths: []const []const u8) !JobId {
        return b.vtable.startFolderSize(b.ctx, paths);
    }
    pub fn pollFolderSize(b: Backend, arena: Allocator, id: JobId) !?types.FolderSizeProgress {
        return b.vtable.pollFolderSize(b.ctx, arena, id);
    }
    pub fn cancelFolderSize(b: Backend, id: JobId) void {
        b.vtable.cancelFolderSize(b.ctx, id);
    }
    pub fn releaseFolderSize(b: Backend, id: JobId) void {
        b.vtable.releaseFolderSize(b.ctx, id);
    }
    pub fn setWatchedDirs(b: Backend, paths: []const []const u8) void {
        b.vtable.setWatchedDirs(b.ctx, paths);
    }
    pub fn takeDirChanges(b: Backend, gpa: Allocator) ![][]u8 {
        return b.vtable.takeDirChanges(b.ctx, gpa);
    }
};

test {
    _ = @import("fake_backend.zig");
}
