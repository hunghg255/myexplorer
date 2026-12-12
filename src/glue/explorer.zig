//! The Explorer model: the app-wide stores (prefs, layouts, tags, shelf,
//! undo history, folder sizes, transfers, clipboard, drives, windows
//! registry) and the open windows (`Win`). Views read these directly on the
//! main thread; work goes through the `Backend` and core/jobs. The
//! platform reaches back through `Hooks` (redraw, timer, native windows,
//! opening files), so tests run the same model without a window.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const tz = @import("../platform/win32/tz.zig");
const jobs = @import("../core/jobs.zig");
const archive = @import("../core/archive/archive.zig");
const disktree = @import("../core/disktree/disktree.zig");
const git_state = @import("git_state.zig");
const archive_ops = @import("archive_ops.zig");
const FsBackend = @import("backend_fs.zig").FsBackend;
const window = @import("window.zig");
const persistence = @import("persistence.zig");
const tick_mod = @import("tick.zig");
const os_mod = @import("os.zig");
const trash_ops = @import("trash_ops.zig");
const trash_bin = @import("trash_bin.zig");
const sys_icons = @import("sys_icons.zig");
const os_lists = @import("os_lists.zig");
const shell_actions = @import("shell_actions.zig");
const native_errors = @import("native_errors.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Win = window.Win;

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// Draws every window again.
    redraw: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Calls `Explorer.tick` after `ms` (one shot).
    arm_timer: ?*const fn (ctx: ?*anyopaque, ms: u64) void = null,
    /// Makes a native window for the registry spec `id` (then `attachWindow`).
    open_window: ?*const fn (ctx: ?*anyopaque, id: []const u8) void = null,
    /// Closes `w`'s native window (it then calls `closeWindow`).
    close_window: ?*const fn (ctx: ?*anyopaque, w: *Win) void = null,
    /// Opens a file in its default app; false when it could not.
    open_path: ?*const fn (ctx: ?*anyopaque, path: []const u8) bool = null,
    /// Writes text to the system clipboard.
    copy_text: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    /// Quits the app (Ctrl+W on the last tab of the last window does not).
    quit: ?*const fn (ctx: ?*anyopaque) void = null,
    /// Opens the system's own properties sheet of `path` (Windows); false
    /// when there is none (the "more…" button of the Properties dialog).
    show_system_properties: ?*const fn (ctx: ?*anyopaque, path: []const u8) bool = null,
    /// Asks for a folder (a native folder picker), starting at `start`;
    /// the answer owned by `gpa`, null when cancelled or unavailable.
    pick_folder: ?*const fn (ctx: ?*anyopaque, gpa: Allocator, start: []const u8, title: []const u8) ?[]u8 = null,
};

pub const Options = struct {
    /// Null: the real core/fs backend.
    backend: ?app.Backend = null,
    /// Where settings are saved; null keeps nothing (tests).
    config_dir: ?[]const u8 = null,
    hooks: Hooks = .{},
    /// The OS shell; null: the real one with the real backend, none with a
    /// fake backend (tests never reach the user's shell by accident).
    os: ?os_mod.Os = null,
    /// Prewarm the shell's icons (a job) at start.
    prewarm_icons: bool = false,
    /// Probe git at startup (tests that do not want a `git` process: false).
    git: bool = true,
};

/// A transfer job and the window that started it.
pub const TaskSlot = struct { task: app.transfer_flow.Task, win_serial: u32, window_id: []u8, dest: []u8 };

/// A delete job (permanent delete).
pub const DeleteSlot = struct { job: app.backend.JobId, win_serial: u32, paths: [][]const u8, key: [32]u8, key_len: usize };

pub const Explorer = struct {
    gpa: Allocator,
    io: Io,
    backend: app.Backend,
    owned_backend: ?*FsBackend = null,
    prefs: app.prefs.Prefs,
    layouts: app.folder_layouts.FolderLayouts,
    shared: app.shared.Shared,
    tags: app.tags.Tags,
    shelf: app.shelf.Shelf,
    history: app.history.History,
    sizes: app.folder_sizes.FolderSizes,
    transfers: app.transfers.Transfers,
    clipboard: app.transfers.Clipboard,
    registry: app.windows.Registry,
    recent_external: app.drag_drop.RecentExternal,
    /// Archive browsing (index cache) and compress / extract jobs.
    archives: archive.Archives,
    passwords: app.archive_passwords.ArchivePasswords,
    archive_tasks: std.ArrayList(archive_ops.Task) = .empty,
    /// Git badges, branch pills and repository watching (git_state.zig).
    git: git_state.GitState,
    /// DiskTree scans (one per disktree:// tab session).
    disktree: disktree.DiskTree,
    config_dir: ?Io.Dir = null,
    wins: std.ArrayList(*Win) = .empty,
    tasks: std.ArrayList(TaskSlot) = .empty,
    deletes: std.ArrayList(DeleteSlot) = .empty,
    /// Recycle jobs (trash_ops.zig).
    trash_jobs: std.ArrayList(trash_ops.Slot) = .empty,
    /// The Recycle Bin's items (trash_bin.zig).
    bin: trash_bin.Bin,
    /// System icons and thumbnails (sys_icons.zig).
    icons: sys_icons.Cache,
    /// The OS shell (os.zig).
    os: os_mod.Os,
    /// OS jobs (`os.Task`) whose `finish` has not run yet.
    tasks_running: u32 = 0,
    /// The OS clipboard's files were cut (pasted as a move).
    sys_clip_cut: bool = false,
    /// When to trim memory, after every window went to the background.
    idle_trim_at: ?i64 = null,
    hooks: Hooks,
    /// Tests set the clock.
    now_override: ?i64 = null,
    tz_min: i32 = 0,
    next_serial: u32 = 1,
    timer_due: ?i64 = null,
    drives_loading: bool = false,
    session_text: ?[]u8 = null,
    version: u32 = 0,
    /// The system appearance (`myzig.isDark()`), set by main.
    system_dark: bool = false,
    /// Quick search, Settings effects, updates, tray (made by main).
    services: ?*@import("services.zig").Services = null,

    pub fn create(gpa: Allocator, io: Io, o: Options) !*Explorer {
        const ex = try gpa.create(Explorer);
        errdefer gpa.destroy(ex);
        var owned: ?*FsBackend = null;
        const be = o.backend orelse blk: {
            owned = try FsBackend.create(gpa, io);
            break :blk owned.?.iface();
        };
        errdefer if (owned) |b| b.destroy();
        const downloads = for (be.quickAccess()) |q| {
            if (q.id == .downloads) break q.path;
        } else "";
        ex.* = .{
            .gpa = gpa,
            .io = io,
            .backend = be,
            .owned_backend = owned,
            .prefs = try .init(gpa, be.quickAccess()),
            .layouts = try .init(gpa, downloads),
            .shared = .init(gpa),
            .tags = .init(gpa),
            .shelf = .init(gpa),
            .history = .init(gpa),
            .sizes = .init(gpa),
            .transfers = .init(gpa),
            .clipboard = .init(gpa),
            .registry = try .init(gpa),
            .recent_external = .init(gpa),
            .archives = .init(gpa, io),
            .passwords = .init(gpa),
            .git = .init(gpa),
            .disktree = try .init(gpa, io),
            .bin = .init(gpa),
            .icons = .init(gpa),
            .os = o.os orelse if (owned != null) os_mod.Os.real else os_mod.Os.none,
            .hooks = o.hooks,
            .tz_min = tz.offsetMinutes(),
        };
        if (o.config_dir) |d| ex.config_dir = Io.Dir.cwd().openDir(io, d, .{}) catch null;
        persistence.load(ex);
        if (o.git) ex.git.start(ex);
        if (o.prewarm_icons) sys_icons.prewarm(ex);
        return ex;
    }

    /// The app quits: asks every long-lived worker to stop (folder and
    /// git watchers, git queries, DiskTree scans, transfers, deletes,
    /// folder sizes, recycle and archive jobs) without freeing anything,
    /// so that `jobs.deinit` returns promptly. Call after the windows
    /// closed and before `jobs.deinit`; `destroy` frees afterwards.
    pub fn stopWorkers(ex: *Explorer) void {
        ex.backend.setWatchedDirs(&.{});
        if (ex.git.g) |g| {
            g.stopAllWatchers();
            g.cancelAllJobs();
        }
        ex.disktree.cancelAll();
        for (ex.tasks.items) |t| ex.backend.cancelTransfer(t.task.job);
        for (ex.deletes.items) |d| ex.backend.cancelDelete(d.job);
        ex.sizes.cancelAll(ex.backend);
        for (ex.trash_jobs.items) |t| ex.os.cancelTrash(ex.os.ctx, t.id);
        ex.archives.cancelAll();
    }

    pub fn destroy(ex: *Explorer) void {
        const gpa = ex.gpa;
        persistence.save(ex);
        while (ex.wins.items.len > 0) ex.destroyWin(ex.wins.items[ex.wins.items.len - 1]);
        ex.wins.deinit(gpa);
        for (ex.tasks.items) |t| {
            ex.backend.cancelTransfer(t.task.job);
            ex.backend.releaseTransfer(t.task.job);
            gpa.free(t.window_id);
            gpa.free(t.dest);
        }
        ex.tasks.deinit(gpa);
        for (ex.deletes.items) |d| {
            ex.backend.releaseDelete(d.job);
            app.strings.freeSlices(gpa, d.paths);
        }
        ex.deletes.deinit(gpa);
        trash_ops.deinit(ex);
        ex.bin.deinit();
        ex.icons.deinit();
        archive_ops.deinitTasks(ex);
        ex.archives.deinit();
        ex.passwords.deinit();
        ex.git.deinit();
        ex.disktree.deinit();
        ex.sizes.deinit(ex.backend);
        ex.prefs.deinit();
        ex.layouts.deinit();
        ex.shared.deinit();
        ex.tags.deinit();
        ex.shelf.deinit();
        ex.history.deinit();
        ex.transfers.deinit();
        ex.clipboard.deinit();
        ex.registry.deinit();
        ex.recent_external.deinit();
        if (ex.session_text) |s| gpa.free(s);
        if (ex.config_dir) |*d| d.close(ex.io);
        if (ex.owned_backend) |b| b.destroy();
        gpa.destroy(ex);
    }

    pub fn now(ex: *const Explorer) i64 {
        if (ex.now_override) |n| return n;
        const ns = Io.Timestamp.now(ex.io, .real).nanoseconds;
        return @intCast(@divFloor(ns, std.time.ns_per_ms));
    }

    pub fn env(ex: *Explorer) app.tabs.Env {
        return .{ .gpa = ex.gpa, .backend = ex.backend, .prefs = &ex.prefs, .layouts = &ex.layouts, .shared = &ex.shared };
    }

    pub fn redraw(ex: *Explorer) void {
        ex.version +%= 1;
        if (ex.hooks.redraw) |r| r(ex.hooks.ctx);
    }

    // Windows.

    /// Makes the model of registry window `id` (the native window is the caller's).
    pub fn attachWindow(ex: *Explorer, id: []const u8) !*Win {
        const spec = ex.registry.find(id) orelse return error.UnknownWindow;
        const w = try ex.gpa.create(Win);
        errdefer ex.gpa.destroy(w);
        try w.init(ex, spec);
        errdefer w.deinit();
        try ex.wins.append(ex.gpa, w);
        if (spec.is_primary and !spec.skip_session_restore and ex.prefs.restore_tabs_on_startup) {
            if (ex.session_text) |text| {
                _ = app.session.restoreBlocking(&w.tabs, text) catch false;
                ex.gpa.free(text);
                ex.session_text = null;
            }
        }
        ex.refreshDrives();
        return w;
    }

    /// Opens a new window (Ctrl+N), its tab at `path` or the default location.
    pub fn openWindow(ex: *Explorer, o: app.windows.OpenOptions) !void {
        const id = try ex.registry.open(o);
        if (ex.hooks.open_window) |f| f(ex.hooks.ctx, id) else _ = try ex.attachWindow(id);
    }

    /// The native window closed: saves its session and forgets it.
    pub fn closeWindow(ex: *Explorer, w: *Win) void {
        if (std.mem.indexOfScalar(*Win, ex.wins.items, w) == null) return;
        persistence.flushSession(ex, w);
        ex.shelf.cleanupWindow(w.id);
        ex.registry.remove(w.id);
        ex.destroyWin(w);
        persistence.save(ex);
    }

    fn destroyWin(ex: *Explorer, w: *Win) void {
        if (std.mem.indexOfScalar(*Win, ex.wins.items, w)) |i| _ = ex.wins.orderedRemove(i);
        w.deinit();
        ex.gpa.destroy(w);
    }

    pub fn winBySerial(ex: *Explorer, serial: u32) ?*Win {
        for (ex.wins.items) |w| if (w.serial == serial) return w;
        return null;
    }

    pub fn winById(ex: *Explorer, id: []const u8) ?*Win {
        for (ex.wins.items) |w| if (std.mem.eql(u8, w.id, id)) return w;
        return null;
    }

    /// Asks `w`'s native window to close (tests: closes the model).
    pub fn requestClose(ex: *Explorer, w: *Win) void {
        if (ex.hooks.close_window) |f| f(ex.hooks.ctx, w) else ex.closeWindow(w);
    }

    /// Reloads every pane of every window (after transfers, deletes).
    pub fn refreshAll(ex: *Explorer) void {
        for (ex.wins.items) |w| w.tabs.bumpRefreshTick(null);
        ex.redraw();
    }

    // Drives, cloud folders, WSL (os_lists.zig).

    /// Lists them on a worker (at most every 2 s).
    pub fn refreshDrives(ex: *Explorer) void {
        os_lists.refresh(ex, 2000);
    }

    /// A window came forward (`active`) or went back: drives and the OS
    /// clipboard are read again; memory is trimmed after 5 s in the background.
    pub fn onFocus(ex: *Explorer, active: bool) void {
        if (active) {
            ex.idle_trim_at = null;
            ex.refreshDrives();
            shell_actions.refreshClipboard(ex);
            ex.redraw();
        } else {
            ex.idle_trim_at = ex.now() + 5000;
            ex.ensureTick();
        }
    }

    // The tick (tick.zig).

    pub const tick = tick_mod.tick;
    pub const ensureTick = tick_mod.ensureTick;

    /// Saves what changed (prefs, layouts, tags) now.
    pub fn saveNow(ex: *Explorer) void {
        persistence.save(ex);
    }

    /// Toast in window `w`.
    pub fn toast(ex: *Explorer, w: *Win, message: []const u8, tone: app.toasts.Tone) void {
        // Core speaks English and sometimes bare error names: localize.
        const text = native_errors.localize(ex.gpa, message) catch null;
        defer if (text) |t| ex.gpa.free(t);
        _ = w.ui.toasts.show(text orelse message, ex.now(), .{ .tone = tone }) catch {};
        ex.ensureTick();
        ex.redraw();
    }

    pub fn copyText(ex: *Explorer, text: []const u8) void {
        if (ex.hooks.copy_text) |f| f(ex.hooks.ctx, text);
    }

    pub fn openPath(ex: *Explorer, path: []const u8) bool {
        if (ex.hooks.open_path) |f| return f(ex.hooks.ctx, path);
        return false;
    }
};

test {
    _ = @import("backend_fs.zig");
    _ = @import("explorer_test.zig");
}
