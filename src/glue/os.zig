//! What the explorer asks of the operating system's shell (core/shell),
//! behind a table of functions: the real one calls core/shell, tests give
//! a fake (`os_fake.zig`) so that nothing touches the user's Recycle Bin,
//! clipboard or shell. Calls marked "blocking" run in a job (`Task`);
//! the others are quick enough for the main thread.
const std = @import("std");
const builtin = @import("builtin");
const shell = @import("../core/shell/shell.zig");
const jobs = @import("../core/jobs.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Image = shell.Image;
pub const TrashItem = shell.TrashItem;
pub const TrashProgress = shell.TrashJobProgress;
pub const MenuItem = shell.ShellMenuItem;
pub const MenuResult = shell.ShellMenuResult;
pub const IconRequest = shell.SystemIconRequest;
pub const IconResult = shell.SystemIconResult;
pub const DriveInfo = shell.DriveInfo;
pub const CloudItem = shell.CloudDriveItem;
pub const WslItem = shell.WslDistroItem;
pub const DragResult = shell.ExternalDragResult;
pub const ClipboardFiles = shell.ClipboardFiles;
pub const R = shell.Result;
const Strings = []const []const u8;

/// The launch commands of the menus and the command bar.
pub const Launch = enum { open, open_with, terminal, vscode, run_as_admin, wallpaper, reveal, properties };

pub const Os = struct {
    ctx: ?*anyopaque = null,
    // Recycle Bin jobs (quick).
    startTrash: *const fn (ctx: ?*anyopaque, io: Io, paths: Strings) anyerror!u32,
    pollTrash: *const fn (ctx: ?*anyopaque, arena: Allocator, id: u32) anyerror!?TrashProgress,
    cancelTrash: *const fn (ctx: ?*anyopaque, id: u32) void,
    releaseTrash: *const fn (ctx: ?*anyopaque, id: u32) void,
    // The Recycle Bin's items (blocking).
    listTrash: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io) anyerror![]TrashItem,
    restoreTrash: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, ids: Strings) anyerror!R(u32),
    deleteTrash: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, ids: Strings) anyerror!R(u32),
    emptyTrash: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io) anyerror!R(void),
    // Drives, cloud folders, WSL (blocking).
    drives: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io) anyerror![]DriveInfo,
    cloudDrives: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io) anyerror![]CloudItem,
    wslDistros: *const fn (ctx: ?*anyopaque, arena: Allocator) anyerror![]WslItem,
    // Icons (blocking, except trim and the prewarm job's own call).
    icons: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, requests: []const IconRequest) anyerror![]IconResult,
    thumbnail: *const fn (ctx: ?*anyopaque, arena: Allocator, path: []const u8, size: u32) anyerror!?Image,
    prewarm: *const fn (ctx: ?*anyopaque, io: Io) void,
    trim: *const fn (ctx: ?*anyopaque) void,
    // Context menus (blocking, except release).
    queryMenu: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, paths: Strings, background: bool) anyerror!R(MenuResult),
    invokeMenu: *const fn (ctx: ?*anyopaque, arena: Allocator, session: u64, item: u32) anyerror!R([]const u8),
    releaseMenu: *const fn (ctx: ?*anyopaque, session: u64) void,
    showNativeMenu: *const fn (ctx: ?*anyopaque, arena: Allocator, paths: Strings, background: bool) anyerror!R([]const u8),
    // Launching (quick: they start a process or post to the shell thread).
    launch: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, what: Launch, path: []const u8) anyerror!R(void),
    resolveShortcut: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, path: []const u8) anyerror!?[]const u8,
    pickFolder: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, start: []const u8, title: []const u8) anyerror!R(?[]const u8),
    // Dragging out (blocking: the OLE loop until the drop).
    externalDrag: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, paths: Strings) anyerror!DragResult,
    // The clipboard's files (quick: a call on the shell thread).
    writeClipboard: *const fn (ctx: ?*anyopaque, arena: Allocator, paths: Strings, cut: bool) anyerror!R(void),
    readClipboard: *const fn (ctx: ?*anyopaque, arena: Allocator) anyerror!?ClipboardFiles,
    // Name order (in the listing job) and the caller's selection (blocking).
    nameSortRanks: ?*const fn (ctx: ?*anyopaque, arena: Allocator, names: Strings) anyerror![]u32,
    captureSelection: *const fn (ctx: ?*anyopaque, arena: Allocator, io: Io, folder: []const u8) anyerror!Strings,

    /// core/shell itself.
    pub const real: Os = .{
        .startTrash = Real.startTrash,
        .pollTrash = Real.pollTrash,
        .cancelTrash = Real.cancelTrash,
        .releaseTrash = Real.releaseTrash,
        .listTrash = Real.listTrash,
        .restoreTrash = Real.restoreTrash,
        .deleteTrash = Real.deleteTrash,
        .emptyTrash = Real.emptyTrash,
        .drives = Real.drives,
        .cloudDrives = Real.cloudDrives,
        .wslDistros = Real.wslDistros,
        .icons = Real.icons,
        .thumbnail = Real.thumbnail,
        .prewarm = Real.prewarm,
        .trim = Real.trim,
        .queryMenu = Real.queryMenu,
        .invokeMenu = Real.invokeMenu,
        .releaseMenu = Real.releaseMenu,
        .showNativeMenu = Real.showNativeMenu,
        .launch = Real.launch,
        .resolveShortcut = Real.resolveShortcut,
        .pickFolder = Real.pickFolder,
        .externalDrag = Real.externalDrag,
        .writeClipboard = Real.writeClipboard,
        .readClipboard = Real.readClipboard,
        // Windows collation (logical + Pinyin); natural order elsewhere.
        .nameSortRanks = if (builtin.os.tag == .windows) Real.nameSortRanks else null,
        .captureSelection = Real.captureSelection,
    };

    /// Nothing: no Recycle Bin, no menus, no icons (tests on a fake backend).
    pub const none: Os = .{
        .startTrash = None.startTrash,
        .pollTrash = None.pollTrash,
        .cancelTrash = None.idNoop,
        .releaseTrash = None.idNoop,
        .listTrash = None.listTrash,
        .restoreTrash = None.countIds,
        .deleteTrash = None.countIds,
        .emptyTrash = None.emptyTrash,
        .drives = None.drives,
        .cloudDrives = None.cloudDrives,
        .wslDistros = None.wslDistros,
        .icons = None.icons,
        .thumbnail = None.thumbnail,
        .prewarm = None.prewarm,
        .trim = None.trim,
        .queryMenu = None.queryMenu,
        .invokeMenu = None.invokeMenu,
        .releaseMenu = None.releaseMenu,
        .showNativeMenu = None.showNativeMenu,
        .launch = None.launch,
        .resolveShortcut = None.resolveShortcut,
        .pickFolder = None.pickFolder,
        .externalDrag = None.externalDrag,
        .writeClipboard = None.writeClipboard,
        .readClipboard = None.readClipboard,
        .nameSortRanks = null,
        .captureSelection = None.captureSelection,
    };
};

const Real = struct {
    fn startTrash(_: ?*anyopaque, io: Io, paths: Strings) anyerror!u32 {
        return shell.startTrashJob(io, paths);
    }
    fn pollTrash(_: ?*anyopaque, arena: Allocator, id: u32) anyerror!?TrashProgress {
        return shell.pollTrashJob(arena, id);
    }
    fn cancelTrash(_: ?*anyopaque, id: u32) void {
        shell.cancelTrashJob(id);
    }
    fn releaseTrash(_: ?*anyopaque, id: u32) void {
        shell.releaseTrashJob(id);
    }
    fn listTrash(_: ?*anyopaque, a: Allocator, io: Io) anyerror![]TrashItem {
        return shell.listTrash(a, io);
    }
    fn restoreTrash(_: ?*anyopaque, a: Allocator, io: Io, ids: Strings) anyerror!R(u32) {
        return shell.restoreTrashItems(a, io, ids);
    }
    fn deleteTrash(_: ?*anyopaque, a: Allocator, io: Io, ids: Strings) anyerror!R(u32) {
        return shell.deleteTrashItems(a, io, ids);
    }
    fn emptyTrash(_: ?*anyopaque, a: Allocator, io: Io) anyerror!R(void) {
        return shell.emptyTrash(a, io);
    }
    fn drives(_: ?*anyopaque, a: Allocator, io: Io) anyerror![]DriveInfo {
        return shell.drives(a, io);
    }
    fn cloudDrives(_: ?*anyopaque, a: Allocator, io: Io) anyerror![]CloudItem {
        return shell.cloudDrives(a, io);
    }
    fn wslDistros(_: ?*anyopaque, a: Allocator) anyerror![]WslItem {
        return shell.wslDistros(a);
    }
    fn icons(_: ?*anyopaque, a: Allocator, io: Io, requests: []const IconRequest) anyerror![]IconResult {
        return shell.systemIconsBatch(a, io, requests);
    }
    fn thumbnail(_: ?*anyopaque, a: Allocator, path: []const u8, size: u32) anyerror!?Image {
        return shell.thumbnail(a, path, size, true);
    }
    fn prewarm(_: ?*anyopaque, io: Io) void {
        shell.prewarmIcons(io);
    }
    fn trim(_: ?*anyopaque) void {
        shell.trimMemory();
    }
    fn queryMenu(_: ?*anyopaque, a: Allocator, io: Io, paths: Strings, background: bool) anyerror!R(MenuResult) {
        return shell.queryShellMenu(a, io, paths, background, false);
    }
    fn invokeMenu(_: ?*anyopaque, a: Allocator, session: u64, item: u32) anyerror!R([]const u8) {
        return shell.invokeShellMenuItem(a, session, item, 0, 0);
    }
    fn releaseMenu(_: ?*anyopaque, session: u64) void {
        shell.releaseShellMenu(session);
    }
    fn showNativeMenu(_: ?*anyopaque, a: Allocator, paths: Strings, background: bool) anyerror!R([]const u8) {
        return shell.showNativeContextMenu(a, paths, background, true, null);
    }
    fn launch(_: ?*anyopaque, a: Allocator, io: Io, what: Launch, path: []const u8) anyerror!R(void) {
        return switch (what) {
            .open => shell.openExternal(a, io, path),
            .open_with => shell.openWithDialog(a, io, path),
            .terminal => shell.openInTerminal(a, io, path),
            .vscode => shell.openInVsCode(a, io, path),
            .run_as_admin => shell.runAsAdministrator(a, io, path),
            .wallpaper => shell.setDesktopWallpaper(a, io, path),
            .reveal => shell.revealInFileExplorer(a, io, path),
            .properties => shell.showSystemProperties(a, io, path),
        };
    }
    fn resolveShortcut(_: ?*anyopaque, a: Allocator, io: Io, path: []const u8) anyerror!?[]const u8 {
        return shell.resolveShortcutTarget(a, io, path);
    }
    fn pickFolder(_: ?*anyopaque, a: Allocator, io: Io, start: []const u8, title: []const u8) anyerror!R(?[]const u8) {
        return shell.pickFolder(a, io, start, title);
    }
    fn externalDrag(_: ?*anyopaque, a: Allocator, io: Io, paths: Strings) anyerror!DragResult {
        return shell.startExternalFileDrag(a, io, paths);
    }
    fn writeClipboard(_: ?*anyopaque, a: Allocator, paths: Strings, cut: bool) anyerror!R(void) {
        return shell.writeClipboardFiles(a, paths, cut);
    }
    fn readClipboard(_: ?*anyopaque, a: Allocator) anyerror!?ClipboardFiles {
        return shell.readClipboardFiles(a);
    }
    fn nameSortRanks(_: ?*anyopaque, a: Allocator, names: Strings) anyerror![]u32 {
        return shell.nameSortRanks(a, names);
    }
    fn captureSelection(_: ?*anyopaque, a: Allocator, io: Io, folder: []const u8) anyerror!Strings {
        return shell.captureShellSelection(a, io, folder);
    }
};

const None = struct {
    fn startTrash(_: ?*anyopaque, _: Io, _: Strings) anyerror!u32 {
        return error.Unsupported;
    }
    fn pollTrash(_: ?*anyopaque, _: Allocator, _: u32) anyerror!?TrashProgress {
        return null;
    }
    fn idNoop(_: ?*anyopaque, _: u32) void {}
    fn listTrash(_: ?*anyopaque, _: Allocator, _: Io) anyerror![]TrashItem {
        return &.{};
    }
    fn countIds(_: ?*anyopaque, _: Allocator, _: Io, _: Strings) anyerror!R(u32) {
        return .{ .ok = 0 };
    }
    fn emptyTrash(_: ?*anyopaque, _: Allocator, _: Io) anyerror!R(void) {
        return .ok;
    }
    fn drives(_: ?*anyopaque, _: Allocator, _: Io) anyerror![]DriveInfo {
        return &.{};
    }
    fn cloudDrives(_: ?*anyopaque, _: Allocator, _: Io) anyerror![]CloudItem {
        return &.{};
    }
    fn wslDistros(_: ?*anyopaque, _: Allocator) anyerror![]WslItem {
        return &.{};
    }
    fn icons(_: ?*anyopaque, a: Allocator, _: Io, requests: []const IconRequest) anyerror![]IconResult {
        const out = try a.alloc(IconResult, requests.len);
        for (requests, out) |r, *o| o.* = .{ .key = r.key, .icon = null };
        return out;
    }
    fn thumbnail(_: ?*anyopaque, _: Allocator, _: []const u8, _: u32) anyerror!?Image {
        return null;
    }
    fn prewarm(_: ?*anyopaque, _: Io) void {}
    fn trim(_: ?*anyopaque) void {}
    fn queryMenu(_: ?*anyopaque, _: Allocator, _: Io, _: Strings, _: bool) anyerror!R(MenuResult) {
        return .{ .ok = .{ .session_id = 0, .items = &.{} } };
    }
    fn invokeMenu(_: ?*anyopaque, _: Allocator, _: u64, _: u32) anyerror!R([]const u8) {
        return .{ .ok = "dismissed" };
    }
    fn releaseMenu(_: ?*anyopaque, _: u64) void {}
    fn showNativeMenu(_: ?*anyopaque, _: Allocator, _: Strings, _: bool) anyerror!R([]const u8) {
        return .{ .ok = "dismissed" };
    }
    fn launch(_: ?*anyopaque, _: Allocator, _: Io, _: Launch, _: []const u8) anyerror!R(void) {
        return error.Unsupported;
    }
    fn resolveShortcut(_: ?*anyopaque, _: Allocator, _: Io, _: []const u8) anyerror!?[]const u8 {
        return null;
    }
    fn pickFolder(_: ?*anyopaque, _: Allocator, _: Io, _: []const u8, _: []const u8) anyerror!R(?[]const u8) {
        return .{ .ok = null };
    }
    fn externalDrag(_: ?*anyopaque, _: Allocator, _: Io, _: Strings) anyerror!DragResult {
        return .{};
    }
    fn writeClipboard(_: ?*anyopaque, _: Allocator, _: Strings, _: bool) anyerror!R(void) {
        return error.Unsupported;
    }
    fn readClipboard(_: ?*anyopaque, _: Allocator) anyerror!?ClipboardFiles {
        return null;
    }
    fn captureSelection(_: ?*anyopaque, _: Allocator, _: Io, _: []const u8) anyerror!Strings {
        return &.{};
    }
};

/// A blocking OS call on a worker, its answer handed to `finish` on the
/// main thread (with the job's arena, freed after). `Explorer.tasks_running`
/// counts them, so that shutdown can wait for their `finish`.
pub fn Task(comptime T: type, comptime Ex: type) type {
    return struct {
        const Self = @This();
        job: jobs.Job = .{ .run = runFn, .done = doneFn },
        ex: *Ex,
        arena: std.heap.ArenaAllocator,
        work: *const fn (t: *Self) anyerror!T,
        finish: *const fn (t: *Self, r: anyerror!T) void,
        result: anyerror!T = error.Cancelled,
        /// Payload: copied into the arena by `start`'s caller.
        serial: u32 = 0,
        seq: u64 = 0,
        flag: bool = false,
        path: []const u8 = "",
        paths: Strings = &.{},
        requests: []const IconRequest = &.{},

        /// A task in `ex.gpa`; fill the payload with `arena()`, then `submit`.
        pub fn create(ex: *Ex, work: *const fn (t: *Self) anyerror!T, finish: *const fn (t: *Self, r: anyerror!T) void) !*Self {
            const t = try ex.gpa.create(Self);
            t.* = .{ .ex = ex, .arena = .init(ex.gpa), .work = work, .finish = finish };
            return t;
        }

        pub fn a(t: *Self) Allocator {
            return t.arena.allocator();
        }

        /// Frees a task that was not submitted.
        pub fn discard(t: *Self) void {
            t.arena.deinit();
            t.ex.gpa.destroy(t);
        }

        pub fn submit(t: *Self) void {
            t.ex.tasks_running += 1;
            jobs.submit(&t.job);
        }

        fn runFn(j: *jobs.Job) void {
            const t: *Self = @fieldParentPtr("job", j);
            if (j.cancelled()) return;
            t.result = t.work(t);
        }

        fn doneFn(j: *jobs.Job) void {
            const t: *Self = @fieldParentPtr("job", j);
            const ex = t.ex;
            t.finish(t, t.result);
            ex.tasks_running -= 1;
            t.discard();
        }
    };
}

test "the empty os answers without touching anything" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = Os.none;
    try std.testing.expectError(error.Unsupported, o.startTrash(o.ctx, std.testing.io, &.{"x"}));
    try std.testing.expect((try o.pollTrash(o.ctx, a, 1)) == null);
    try std.testing.expectEqual(@as(usize, 0), (try o.listTrash(o.ctx, a, std.testing.io)).len);
    const icons = try o.icons(o.ctx, a, std.testing.io, &.{.{ .key = "k", .path = "p", .is_dir = false, .extension = "txt" }});
    try std.testing.expect(icons[0].icon == null);
    try std.testing.expectEqualStrings("dismissed", (try o.invokeMenu(o.ctx, a, 1, 1)).ok);
    try std.testing.expect((try o.readClipboard(o.ctx, a)) == null);
    try std.testing.expect(Os.real.nameSortRanks == null or builtin.os.tag == .windows);
}
