//! core/shell: the operating system's shell (VeloFiles' os-shell,
//! docs/port/backend-os-shell.md). Drives, cloud folders, WSL, the
//! Recycle Bin, shell icons, opening and launching, native context menus,
//! Quick Access, drag-out, the clipboard, shell integration and the log.
//!
//! Conventions: results go into the caller's arena; OS failures that
//! VeloFiles reported as `Err(String)` come back as `Result(T).err`
//! (byte-exact where the UI matches: `RECYCLE_TOO_LARGE:<limit>`,
//! `RECYCLE_UNAVAILABLE:`, `UNAVAILABLE: packaged release build
//! required`). `...Async` runs the call on a core/jobs worker and hands
//! the result to `done` on the main thread (valid during the call only).
//! Windows does the work; elsewhere calls return empty results, portable
//! fallbacks (/proc/mounts, xdg-open, ~/.local/share/Trash, fc-list) or
//! error.Unsupported.
const std = @import("std");
const builtin = @import("builtin");
const tasks = @import("tasks.zig");
const drives_mod = @import("drives.zig");
const cloud = @import("cloud.zig");
const wsl = @import("wsl.zig");
const trash_list = @import("trash_list.zig");
const trash_job = @import("trash_job.zig");
const icons = @import("icons.zig");
const open = @import("open.zig");
const drag = @import("drag.zig");
const menu = @import("menu_win.zig");
const quick_access = @import("quick_access.zig");
const sort = @import("sort.zig");
const fonts = @import("fonts.zig");
const integration = @import("shell_integration.zig");
const selection = @import("selection.zig");
const os_info = @import("os_info.zig");
const logging = @import("logging.zig");
const clipboard = @import("clipboard.zig");
const api = @import("../../platform/win32/shell_api.zig");

pub const types = @import("types.zig");
pub const Result = types.Result;
pub const Done = types.Done;
pub const Image = types.Image;
pub const DriveKind = types.DriveKind;
pub const DriveInfo = types.DriveInfo;
pub const CloudDriveItem = types.CloudDriveItem;
pub const WslDistroItem = types.WslDistroItem;
pub const TrashItem = types.TrashItem;
pub const TrashJobState = types.TrashJobState;
pub const TrashJobProgress = types.TrashJobProgress;
pub const SystemIconRequest = types.SystemIconRequest;
pub const SystemIconResult = types.SystemIconResult;
pub const DropEffect = types.DropEffect;
pub const ExternalDragResult = types.ExternalDragResult;
pub const MenuSource = types.MenuSource;
pub const ShellMenuItem = types.ShellMenuItem;
pub const ShellMenuResult = types.ShellMenuResult;
pub const PinnedFolder = types.PinnedFolder;
pub const ShellIntegrationStatus = types.ShellIntegrationStatus;
pub const ClipboardFiles = clipboard.ClipboardFiles;
pub const Point = @import("../../platform/win32/win32.zig").POINT;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Strings = []const []const u8;

// Drives, cloud folders, WSL ---------------------------------------------

pub const drives = drives_mod.list;
pub fn drivesAsync(gpa: Allocator, io: Io, ctx: ?*anyopaque, done: Done([]DriveInfo)) !void {
    try tasks.spawn([]DriveInfo, gpa, drives_mod.list, .{io}, ctx, done);
}
pub const cloudDrives = cloud.list;
pub fn cloudDrivesAsync(gpa: Allocator, io: Io, ctx: ?*anyopaque, done: Done([]CloudDriveItem)) !void {
    try tasks.spawn([]CloudDriveItem, gpa, cloud.list, .{io}, ctx, done);
}
pub const wslDistros = wsl.list;
pub fn wslDistrosAsync(gpa: Allocator, ctx: ?*anyopaque, done: Done([]WslDistroItem)) !void {
    try tasks.spawn([]WslDistroItem, gpa, wsl.list, .{}, ctx, done);
}

// Recycle Bin -------------------------------------------------------------

/// Recycles the existing `paths` now; how many there were.
pub const trashEntries = trash_job.trashEntries;
pub fn trashEntriesAsync(gpa: Allocator, io: Io, paths: Strings, ctx: ?*anyopaque, done: Done(Result(u32))) !void {
    try tasks.spawn(Result(u32), gpa, trash_job.trashEntries, .{ io, paths }, ctx, done);
}
pub const startTrashJob = trash_job.start;
pub const pollTrashJob = trash_job.poll;
pub const cancelTrashJob = trash_job.cancel;
pub const releaseTrashJob = trash_job.release;
pub const cancelAllTrashJobs = trash_job.cancelAll;

pub const listTrash = trash_list.list;
pub fn listTrashAsync(gpa: Allocator, io: Io, ctx: ?*anyopaque, done: Done([]TrashItem)) !void {
    try tasks.spawn([]TrashItem, gpa, trash_list.list, .{io}, ctx, done);
}
pub const restoreTrashItems = trash_list.restore;
pub fn restoreTrashItemsAsync(gpa: Allocator, io: Io, ids: Strings, ctx: ?*anyopaque, done: Done(Result(u32))) !void {
    try tasks.spawn(Result(u32), gpa, trash_list.restore, .{ io, ids }, ctx, done);
}
pub const deleteTrashItems = trash_list.delete;
pub fn deleteTrashItemsAsync(gpa: Allocator, io: Io, ids: Strings, ctx: ?*anyopaque, done: Done(Result(u32))) !void {
    try tasks.spawn(Result(u32), gpa, trash_list.delete, .{ io, ids }, ctx, done);
}
pub const emptyTrash = trash_list.empty;
pub fn emptyTrashAsync(gpa: Allocator, io: Io, ctx: ?*anyopaque, done: Done(Result(void))) !void {
    try tasks.spawn(Result(void), gpa, trash_list.empty, .{io}, ctx, done);
}

// Icons ---------------------------------------------------------------------

pub const systemIcon = icons.systemIcon;
pub const systemIconsBatch = icons.systemIconsBatch;
pub fn systemIconsBatchAsync(gpa: Allocator, io: Io, requests: []const SystemIconRequest, ctx: ?*anyopaque, done: Done([]SystemIconResult)) !void {
    try tasks.spawn([]SystemIconResult, gpa, icons.systemIconsBatch, .{ io, requests }, ctx, done);
}
pub const thumbnail = icons.thumbnail;
pub const prewarmIcons = icons.prewarm;

// Opening and launching --------------------------------------------------

pub const openExternal = open.openExternal;
pub const openWithDialog = open.openWithDialog;
pub const openInTerminal = open.openInTerminal;
pub const openInVsCode = open.openInVsCode;
pub const resolveShortcutTarget = open.resolveShortcutTarget;
pub const runAsAdministrator = open.runAsAdministrator;
pub const setDesktopWallpaper = open.setDesktopWallpaper;
pub const revealInFileExplorer = open.revealInFileExplorer;
pub const showSystemProperties = open.showSystemProperties;
pub const pickFolder = open.pickFolder;
pub fn pickFolderAsync(gpa: Allocator, io: Io, initial_dir: []const u8, title: []const u8, ctx: ?*anyopaque, done: Done(Result(?[]const u8))) !void {
    try tasks.spawn(Result(?[]const u8), gpa, open.pickFolder, .{ io, initial_dir, title }, ctx, done);
}

pub const startExternalFileDrag = drag.startExternalFileDrag;
pub fn startExternalFileDragAsync(gpa: Allocator, io: Io, paths: Strings, ctx: ?*anyopaque, done: Done(ExternalDragResult)) !void {
    try tasks.spawn(ExternalDragResult, gpa, drag.startExternalFileDrag, .{ io, paths }, ctx, done);
}

// Context menus -------------------------------------------------------------

pub const queryShellMenu = menu.query;
pub fn queryShellMenuAsync(gpa: Allocator, io: Io, paths: Strings, background: bool, extended: bool, ctx: ?*anyopaque, done: Done(Result(ShellMenuResult))) !void {
    try tasks.spawn(Result(ShellMenuResult), gpa, menu.query, .{ io, paths, background, extended }, ctx, done);
}
pub const invokeShellMenuItem = menu.invoke;
pub fn invokeShellMenuItemAsync(gpa: Allocator, session_id: u64, item_id: u32, x: i32, y: i32, ctx: ?*anyopaque, done: Done(Result([]const u8))) !void {
    try tasks.spawn(Result([]const u8), gpa, menu.invoke, .{ session_id, item_id, x, y }, ctx, done);
}
pub const releaseShellMenu = menu.release;
pub const releaseAllShellMenus = menu.releaseAll;
pub const showNativeContextMenu = menu.showNative;
pub fn showNativeContextMenuAsync(gpa: Allocator, paths: Strings, background: bool, extended: bool, at: ?Point, ctx: ?*anyopaque, done: Done(Result([]const u8))) !void {
    try tasks.spawn(Result([]const u8), gpa, menu.showNative, .{ paths, background, extended, at }, ctx, done);
}

// Quick Access, sorting, fonts ------------------------------------------

pub const windowsQuickAccess = quick_access.windowsQuickAccess;
pub fn windowsQuickAccessAsync(gpa: Allocator, io: Io, ctx: ?*anyopaque, done: Done(Result([]PinnedFolder))) !void {
    try tasks.spawn(Result([]PinnedFolder), gpa, quick_access.windowsQuickAccess, .{io}, ctx, done);
}
pub const windowsQuickAccessMtime = quick_access.quickAccessMtimeMs;
pub const nameSortRanks = sort.nameSortRanks;
pub const systemFonts = fonts.systemFonts;
pub fn systemFontsAsync(gpa: Allocator, io: Io, ctx: ?*anyopaque, done: Done([]const []const u8)) !void {
    try tasks.spawn([]const []const u8, gpa, fonts.systemFonts, .{io}, ctx, done);
}

// Shell integration -----------------------------------------------------

pub const shellIntegrationStatus = integration.status;
pub const launchArgs = integration.launchArgs;
pub const setDefaultFolderHandler = integration.setDefaultFolderHandler;
pub const setWinEHandler = integration.setWinEHandler;
pub const launchAtLogin = integration.launchAtLogin;
pub const setLaunchAtLogin = integration.setLaunchAtLogin;
pub const captureShellSelection = selection.captureShellSelection;
pub fn captureShellSelectionAsync(gpa: Allocator, io: Io, folder: []const u8, ctx: ?*anyopaque, done: Done([]const []const u8)) !void {
    try tasks.spawn([]const []const u8, gpa, selection.captureShellSelection, .{ io, folder }, ctx, done);
}
pub const osVersionLabel = os_info.osVersionLabel;

// Clipboard -----------------------------------------------------------------

pub const readClipboardFiles = clipboard.readFiles;
pub const writeClipboardFiles = clipboard.writeFiles;

// Log and memory -----------------------------------------------------------

pub const writeLog = logging.writeLog;
pub const logDirPath = logging.logDirPath;
pub const recentLogs = logging.recentLogs;

/// Drops per-file icons and trims the working set.
pub fn trimMemory() void {
    icons.trim();
    if (builtin.os.tag == .windows) {
        const all: usize = std.math.maxInt(usize);
        _ = api.SetProcessWorkingSetSize(api.GetCurrentProcess(), all, all);
    }
}

test {
    const modules = .{
        @import("types.zig"),     tasks,                       drives_mod,                cloud,
        wsl,                      @import("trash_parse.zig"),  trash_list,                @import("recycle_win.zig"),
        trash_job,                icons,                       integration,               open,
        sort,                     os_info,                     fonts,                     logging,
        quick_access,             clipboard,                   drag,                      selection,
        @import("packaged.zig"),  @import("packaged_win.zig"), @import("menu_model.zig"), menu,
        @import("trash_xdg.zig"),
    };
    inline for (modules) |m| std.testing.refAllDecls(m);
    std.testing.refAllDecls(@This());
    // Windows-only platform files: type-checked when testing for Windows.
    const platform = .{
        @import("../../platform/win32/reg.zig"),           @import("../../platform/win32/sta.zig"),
        @import("../../platform/win32/gdi_image.zig"),     @import("../../platform/win32/ole_drag.zig"),
        @import("../../platform/win32/progress_sink.zig"), @import("../../platform/win32/selection_proxy.zig"),
        @import("../../platform/win32/shell_api.zig"),     @import("../../platform/win32/shell_guids.zig"),
    };
    inline for (platform) |m| {
        if (builtin.os.tag == .windows) std.testing.refAllDecls(m);
    }
}

test "async calls hand results to done" {
    const S = struct {
        var count: usize = 99;
        fn done(_: ?*anyopaque, r: anyerror![]const []const u8) void {
            const none: []const []const u8 = &.{};
            count = (r catch none).len;
        }
        fn trashed(_: ?*anyopaque, r: anyerror!Result(u32)) void {
            count = (r catch return).ok;
        }
    };
    try captureShellSelectionAsync(std.testing.allocator, std.testing.io, "/definitely/missing", null, S.done);
    try std.testing.expectEqual(@as(usize, 0), S.count);
    S.count = 99;
    try trashEntriesAsync(std.testing.allocator, std.testing.io, &.{"/definitely/missing"}, null, S.trashed);
    try std.testing.expectEqual(@as(usize, 0), S.count);
    trimMemory();
}
