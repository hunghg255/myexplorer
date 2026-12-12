//! Shell commands (VeloFiles' actionsShell.ts): open with, open in
//! Terminal / VS Code, run as administrator, desktop wallpaper, reveal in
//! the OS file manager, open a shortcut's location; the OS clipboard's
//! files (ui-state.md §3); dragging files out to other apps (§14); the
//! selection a launch with a folder hands over (AppRuntime).
const std = @import("std");
const app = @import("../app/app.zig");
const L = @import("../i18n/i18n.zig").L;
const os = @import("os.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
const actions = @import("actions.zig");
const Allocator = std.mem.Allocator;

pub const Launch = os.Launch;

const wallpaper_exts = [_][]const u8{ "jpg", "jpeg", "png", "bmp", "gif", "tif", "tiff", "webp", "jfif" };
const admin_exts = [_][]const u8{ "exe", "bat", "cmd", "ps1", "com" };

fn inList(list: []const []const u8, ext: []const u8) bool {
    for (list) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return true;
    return false;
}

pub fn isWallpaperExt(ext: []const u8) bool {
    return inList(&wallpaper_exts, ext);
}
pub fn isAdminRunnableExt(ext: []const u8) bool {
    return inList(&admin_exts, ext);
}
pub fn isShortcutExt(ext: []const u8) bool {
    return std.ascii.eqlIgnoreCase(ext, "lnk");
}

/// Runs a launch command on `path`; errors toast.
pub fn run(w: *Win, what: Launch, path: []const u8) void {
    const ex = w.ex;
    if (path.len == 0 or app.paths.isNonDirectoryPath(path)) return;
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    const r = ex.os.launch(ex.os.ctx, arena.allocator(), ex.io, what, path) catch |e| return ex.toast(w, @errorName(e), .@"error");
    switch (r) {
        .err => |m| ex.toast(w, m, .@"error"),
        .ok => if (what == .wallpaper) {
            const msg = L.actions.alloc(ex.gpa, .setWallpaperOk, .{ .name = app.paths.folderTitle(path) }) catch return;
            defer ex.gpa.free(msg);
            ex.toast(w, msg, .success);
        },
    }
}

/// Ctrl+`: the pane's folder in a terminal.
pub fn openInTerminal(w: *Win, path: ?[]const u8) void {
    run(w, .terminal, path orelse w.tabs.currentPath());
}

/// The selected entry (else the folder) in VS Code.
pub fn openInVsCode(w: *Win, path: ?[]const u8) void {
    const p = path orelse if (w.tabs.primarySelectedEntry()) |e| e.path else w.tabs.currentPath();
    run(w, .vscode, p);
}

/// A .lnk's target: its folder opens with the target selected.
pub fn openFileLocation(w: *Win, shortcut: []const u8) void {
    const ex = w.ex;
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    const target = (ex.os.resolveShortcut(ex.os.ctx, arena.allocator(), ex.io, shortcut) catch null) orelse
        return ex.toast(w, L.actions.text(.shortcutResolveFail), .@"error");
    if (app.paths.parentDir(target)) |parent| {
        w.tabs.navigate(parent, null, .{}) catch {};
        w.tabs.selectOnly(target, null) catch {};
        w.tabs.selection_scroll_seq +%= 1;
    } else w.tabs.navigate(target, null, .{}) catch {};
    ex.redraw();
}

/// A file found by a global search: its folder, with it selected.
pub fn openContainingFolder(w: *Win, path: []const u8) void {
    const parent = app.paths.parentDir(path) orelse return;
    w.tabs.navigate(parent, null, .{}) catch {};
    w.tabs.selectOnly(path, null) catch {};
    w.tabs.selection_scroll_seq +%= 1;
    w.ex.redraw();
}

/// The folder picker for `Hooks.pick_folder` (main.zig).
pub fn pickFolder(ex: *Explorer, gpa: Allocator, start: []const u8, title: []const u8) ?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = ex.os.pickFolder(ex.os.ctx, arena.allocator(), ex.io, start, title) catch return null;
    return switch (r) {
        .err => null,
        .ok => |p| if (p) |x| gpa.dupe(u8, x) catch null else null,
    };
}

/// The system Properties sheet for `Hooks.show_system_properties`.
pub fn systemProperties(ex: *Explorer, path: []const u8) bool {
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    const r = ex.os.launch(ex.os.ctx, arena.allocator(), ex.io, .properties, path) catch return false;
    return r == .ok;
}

// The OS clipboard.

/// Ctrl+C / Ctrl+X, before the internal clipboard takes `paths`: the same
/// files as CF_HDROP (cut marked), so other apps paste them too; recorded
/// as the OS list, so the internal copy made next is not seen as stale.
pub fn writeClipboard(ex: *Explorer, mode: app.transfers.ClipMode, paths: []const []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    var local: std.ArrayList([]const u8) = .empty;
    for (paths) |p| if (!app.paths.isArchiveView(p)) local.append(arena.allocator(), p) catch return;
    if (local.items.len == 0) return;
    const r = ex.os.writeClipboard(ex.os.ctx, arena.allocator(), local.items, mode == .cut) catch return;
    if (r != .ok) return;
    // The OS now holds our list: the internal copy is not stale.
    ex.clipboard.setSystemFiles(local.items) catch {};
    ex.sys_clip_cut = mode == .cut;
}

/// Reads the OS clipboard's files (window focus, before a paste); an
/// internal copy older than a new OS list is dropped.
pub fn refreshClipboard(ex: *Explorer) void {
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    const files = (ex.os.readClipboard(ex.os.ctx, arena.allocator()) catch return) orelse {
        ex.clipboard.setSystemFiles(&.{}) catch {};
        ex.sys_clip_cut = false;
        return;
    };
    ex.clipboard.setSystemFiles(files.paths) catch {};
    ex.sys_clip_cut = files.cut;
}

/// Ctrl+V into `dest`: the internal clipboard, else the OS clipboard's files.
pub fn pasteInto(w: *Win, dest: []const u8) void {
    const ex = w.ex;
    refreshClipboard(ex);
    const clip = &ex.clipboard;
    if (clip.hasInternal()) {
        const cut = clip.mode == .cut;
        return actions.startTransfer(w, if (cut) .move else .copy, clip.paths.items, dest, cut);
    }
    if (clip.system_files.items.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(ex.gpa);
    defer arena.deinit();
    const list = app.strings.dupeList(arena.allocator(), clip.system_files.items) catch return;
    actions.startTransfer(w, if (ex.sys_clip_cut) .move else .copy, list, dest, false);
}

// Dragging out.

const DragTask = os.Task(os.DragResult, Explorer);

/// The drag left the window: the OS takes it over (local items only).
/// Returns whether it did.
pub fn dragOut(w: *Win, paths: []const []const u8) bool {
    const ex = w.ex;
    const fd: app.drag_drop.FileDrag = .{ .paths = paths, .dir_paths = &.{} };
    const list = app.drag_drop.handoffPaths(ex.gpa, fd) catch return false;
    defer ex.gpa.free(list);
    if (list.len == 0 or ex.recent_external.in_flight) return false;
    ex.recent_external.begin(list) catch return false;
    const t = DragTask.create(ex, dragWork, dragDone) catch {
        ex.recent_external.finish(ex.now());
        return false;
    };
    t.serial = w.serial;
    t.paths = app.strings.dupeList(t.a(), list) catch {
        t.discard();
        ex.recent_external.finish(ex.now());
        return false;
    };
    t.submit();
    return true;
}

fn dragWork(t: *DragTask) anyerror!os.DragResult {
    const ex = t.ex;
    return ex.os.externalDrag(ex.os.ctx, t.a(), ex.io, t.paths);
}

fn dragDone(t: *DragTask, r: anyerror!os.DragResult) void {
    const ex = t.ex;
    ex.recent_external.finish(ex.now());
    const res = r catch return;
    if (!res.cancelled and res.effect != .none) {
        if (res.effect == .move) for (t.paths) |p| if (app.paths.parentDir(p)) |d| ex.sizes.invalidateDir(d);
        ex.refreshAll();
    }
}

/// Files dropped on the window from other apps (main.zig's on_drop):
/// copied into `dest` (moved with `move`), self-drops of a drag-out ignored.
pub fn importDropped(w: *Win, dropped: []const []const u8, dest: []const u8, move: bool) void {
    const ex = w.ex;
    const list = app.drag_drop.importPaths(ex.gpa, dropped, dest, &ex.recent_external, ex.now()) catch return;
    defer ex.gpa.free(list);
    if (list.len == 0) return;
    actions.dropInto(w, list, dest, !move);
}

// The selection of a launch.

/// A launch on a folder: the items its caller (Explorer's "Show in
/// folder") had selected are selected once the shell says which.
pub fn captureSelection(w: *Win, folder: []const u8) void {
    const T = os.Task([]const []const u8, Explorer);
    const t = T.create(w.ex, struct {
        fn work(x: *T) anyerror![]const []const u8 {
            const ex = x.ex;
            return ex.os.captureSelection(ex.os.ctx, x.a(), ex.io, x.path);
        }
    }.work, struct {
        fn done(x: *T, r: anyerror![]const []const u8) void {
            const items = r catch return;
            if (items.len == 0) return;
            const win = x.ex.winBySerial(x.serial) orelse return;
            if (!app.paths.pathsEqual(win.tabs.currentPath(), x.path)) return;
            win.tabs.setSelection(items, null, items[0], items[0]) catch return;
            win.tabs.selection_scroll_seq +%= 1;
            x.ex.redraw();
        }
    }.done) catch return;
    t.serial = w.serial;
    t.path = t.a().dupe(u8, folder) catch return t.discard();
    t.submit();
}

test "launch helpers" {
    const t = std.testing;
    try t.expect(isWallpaperExt("JPG"));
    try t.expect(!isWallpaperExt("txt"));
    try t.expect(isAdminRunnableExt("cmd"));
    try t.expect(isShortcutExt("LNK"));
}
