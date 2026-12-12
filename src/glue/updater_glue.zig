//! Software updates (VeloFiles updater.ts runtime part): drives the
//! app/updater.zig state machine with a `Source` that checks, downloads
//! and installs releases (updater_net.zig: myzig's updater plugin against
//! GitHub Releases), on core/jobs workers. Also the post-update "What's
//! new" (last seen version, pending notes) and the release notes modal.
const std = @import("std");
const app = @import("../app/app.zig");
const jobs = @import("../core/jobs.zig");
const Explorer = @import("explorer.zig").Explorer;
const U = app.updater;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.updater);

/// The repository whose releases hold the updates.
pub const github_repo = "hunghg255/myexplorer";
pub const repo_url = "https://github.com/" ++ github_repo;
pub const progress_poll_ms = 250;

/// A newer release: strings in the arena the source was given.
pub const Found = struct {
    version: []const u8,
    notes: []const u8 = "",
    date: ?[]const u8 = null,
    /// Can install itself (else: open the download page).
    can_install: bool = true,
};

/// Download progress, written by the worker, read by the main thread.
pub const Progress = struct {
    received: std.atomic.Value(u64) = .init(0),
    /// 0: unknown.
    total: std.atomic.Value(u64) = .init(0),
};

/// The network part. `check` and `download` run on a worker.
pub const Source = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque, arena: Allocator) anyerror!?Found,
    /// Downloads what the last `check` found; returns the staged file.
    download: *const fn (ctx: *anyopaque, arena: Allocator, progress: *Progress) anyerror![]const u8,
    install: *const fn (ctx: *anyopaque, staged: []const u8) anyerror!void,
    relaunch: *const fn (ctx: *anyopaque) anyerror!void,
};

pub const Options = struct {
    /// The running version ("0.5.0").
    current: []const u8,
    /// A release build that may update itself (dev builds: `dev`).
    packaged: bool = false,
    source: ?Source = null,
};

/// `https://github.com/<repo>/releases/tag/v1.2.3`, or the releases page.
pub fn releaseUrl(buf: []u8, version: []const u8) []const u8 {
    var v = std.mem.trim(u8, version, " \t\r\n");
    if (v.len > 0 and (v[0] == 'v' or v[0] == 'V')) v = v[1..];
    if (v.len == 0) return std.fmt.bufPrint(buf, "{s}/releases", .{repo_url}) catch buf[0..0];
    return std.fmt.bufPrint(buf, "{s}/releases/tag/v{s}", .{ repo_url, v }) catch buf[0..0];
}

pub const Updates = struct {
    gpa: Allocator,
    ex: *Explorer,
    u: U.Updater,
    current: []const u8,
    packaged: bool,
    source: ?Source,
    progress: Progress = .{},
    cancel: std.atomic.Value(bool) = .init(false),
    busy: bool = false,
    /// The downloaded file, ready to install.
    staged: ?[]u8 = null,
    /// The release notes modal: its entry (strings in `notes_arena`).
    notes: ?U.NotesEntry = null,
    notes_open: bool = false,
    /// The modal's overlay (ui/banners/banners.zig draws it).
    notes_dialog: @import("myzig").ui.OverlayState = .{},
    notes_arena: std.heap.ArenaAllocator,
    /// The app should quit (install & restart).
    quit_requested: bool = false,
    version: u32 = 0,

    pub fn init(s: *Updates, ex: *Explorer, o: Options) void {
        s.* = .{ .gpa = ex.gpa, .ex = ex, .u = .init(ex.gpa), .current = o.current, .packaged = o.packaged and o.source != null, .source = o.source, .notes_arena = .init(ex.gpa) };
    }

    pub fn deinit(s: *Updates) void {
        s.cancel.store(true, .release);
        if (s.staged) |p| s.gpa.free(p);
        s.notes_arena.deinit();
        s.u.deinit();
    }

    fn changed(s: *Updates) void {
        s.version +%= 1;
        s.ex.redraw();
    }

    /// At startup: schedules the checks and shows "What's new" once after
    /// an update.
    pub fn start(s: *Updates) void {
        s.u.schedule(s.ex.now(), s.packaged);
        s.postUpdate();
        s.ex.ensureTick();
    }

    fn store(s: *Updates) ?app.persist.Store {
        const d = s.ex.config_dir orelse return null;
        return .{ .io = s.ex.io, .dir = d };
    }

    fn postUpdate(s: *Updates) void {
        const st = s.store() orelse return;
        const last = st.read(s.gpa, app.persist.keys.last_seen_version) catch null;
        defer if (last) |t| s.gpa.free(t);
        const pending = st.read(s.gpa, app.persist.keys.pending_release_notes) catch null;
        defer if (pending) |t| s.gpa.free(t);
        const a = s.notes_arena.allocator();
        const r = U.postUpdate(a, last, s.current, pending, null, false) catch return;
        if (r.write_last_seen) st.write(app.persist.keys.last_seen_version, s.current) catch {};
        if (r.remove_pending) st.remove(app.persist.keys.pending_release_notes) catch {};
        if (r.show) |e| {
            s.notes = e;
            s.notes_open = true;
            s.changed();
        }
    }

    // Checks --------------------------------------------------------------------

    /// "Check for updates" (Settings, tray).
    pub fn checkNow(s: *Updates) void {
        if (!s.u.beginManual(s.packaged)) return s.changed();
        s.startCheck(false);
        s.changed();
    }

    fn startCheck(s: *Updates, silent: bool) void {
        const src = s.source orelse return;
        const j = s.gpa.create(CheckJob) catch return;
        j.* = .{ .s = s, .src = src, .silent = silent, .arena = .init(s.gpa) };
        s.busy = true;
        jobs.submit(&j.job);
    }

    const CheckJob = struct {
        job: jobs.Job = .{ .run = work, .done = done },
        s: *Updates,
        src: Source,
        silent: bool,
        arena: std.heap.ArenaAllocator,
        result: anyerror!?Found = null,

        fn work(jb: *jobs.Job) void {
            const j: *CheckJob = @fieldParentPtr("job", jb);
            j.result = j.src.check(j.src.ctx, j.arena.allocator());
        }

        fn done(jb: *jobs.Job) void {
            const j: *CheckJob = @fieldParentPtr("job", jb);
            defer {
                j.arena.deinit();
                j.s.gpa.destroy(j);
            }
            j.s.checked(j.silent, j.result);
        }
    };

    fn checked(s: *Updates, silent: bool, result: anyerror!?Found) void {
        s.busy = false;
        var url_buf: [256]u8 = undefined;
        const auto = s.ex.prefs.auto_download_updates;
        const found: ?U.Update = if (result) |f| (if (f) |x| .{ .version = x.version, .notes = x.notes, .url = releaseUrl(&url_buf, x.version), .can_install = x.can_install } else null) else |_| null;
        const want_download = if (silent)
            s.u.silentResult(found, if (result) |_| false else |_| true, s.ex.now(), auto) catch false
        else if (result) |_|
            s.u.manualResult(.{ .found = found }, auto) catch false
        else |e|
            s.u.manualResult(.{ .failed = @errorName(e) }, auto) catch false;
        if (want_download) s.download(.{ .auto_queue_on_quit = true, .quiet = silent });
        s.changed();
    }

    // Downloads ------------------------------------------------------------------

    pub fn download(s: *Updates, o: U.DownloadOptions) void {
        const src = s.source orelse return;
        if (!s.u.beginDownload(o)) return;
        s.progress.received.store(0, .release);
        s.progress.total.store(0, .release);
        s.cancel.store(false, .release);
        const j = s.gpa.create(DownloadJob) catch return;
        j.* = .{ .s = s, .src = src, .arena = .init(s.gpa) };
        s.busy = true;
        jobs.submit(&j.job);
        s.ex.ensureTick();
        s.changed();
    }

    /// The "Download update" button: downloads, or opens the release page
    /// when the build cannot install itself.
    pub fn downloadOrOpen(s: *Updates) void {
        const a = s.u.available orelse return;
        if (a.can_install and s.packaged) s.download(.{}) else s.openDownloadPage();
    }

    pub fn cancelDownload(s: *Updates) void {
        if (s.u.cancelDownload()) s.cancel.store(true, .release);
        s.changed();
    }

    const DownloadJob = struct {
        job: jobs.Job = .{ .run = work, .done = done },
        s: *Updates,
        src: Source,
        arena: std.heap.ArenaAllocator,
        result: anyerror![]const u8 = error.Cancelled,

        fn work(jb: *jobs.Job) void {
            const j: *DownloadJob = @fieldParentPtr("job", jb);
            j.result = j.src.download(j.src.ctx, j.arena.allocator(), &j.s.progress);
        }

        fn done(jb: *jobs.Job) void {
            const j: *DownloadJob = @fieldParentPtr("job", jb);
            defer {
                j.arena.deinit();
                j.s.gpa.destroy(j);
            }
            j.s.downloaded(j.result);
        }
    };

    fn downloaded(s: *Updates, result: anyerror![]const u8) void {
        s.busy = false;
        s.pollProgress();
        const aborted = s.cancel.load(.acquire);
        if (result) |path| {
            if (aborted) {
                std.Io.Dir.cwd().deleteFile(s.ex.io, path) catch {};
            } else {
                if (s.staged) |p| s.gpa.free(p);
                s.staged = s.gpa.dupe(u8, path) catch null;
            }
        } else |_| {}
        const end: U.DownloadEnd = if (aborted) .aborted else if (result) |_| .ok else |e| .{ .failed = @errorName(e) };
        const queue = s.u.downloadFinished(end) catch false;
        if (queue) s.u.installQueued();
        s.changed();
    }

    fn pollProgress(s: *Updates) void {
        if (s.u.status != .downloading) return;
        const total = s.progress.total.load(.acquire);
        s.u.downloadProgress(.{ .received = s.progress.received.load(.acquire), .total = if (total == 0) null else total });
    }

    // Installing --------------------------------------------------------------------

    /// "Install & restart": installs the staged update, starts it, quits.
    pub fn installNow(s: *Updates) void {
        const src = s.source orelse return;
        const staged = s.staged orelse return;
        s.savePendingNotes();
        src.install(src.ctx, staged) catch |e| {
            s.u.installFailed(@errorName(e)) catch {};
            return s.changed();
        };
        s.gpa.free(staged);
        s.staged = null;
        src.relaunch(src.ctx) catch |e| log.warn("relaunch: {s}", .{@errorName(e)});
        s.quit_requested = true;
        if (s.ex.hooks.quit) |q| q(s.ex.hooks.ctx);
    }

    /// "Install on quit".
    pub fn installOnQuit(s: *Updates) void {
        if (s.u.status != .ready) return;
        s.u.installQueued();
        s.changed();
    }

    /// The app quits: a queued update goes in place (it runs next launch).
    pub fn onQuit(s: *Updates) void {
        s.cancel.store(true, .release);
        if (!s.u.install_queued_on_quit or s.u.status != .ready) return;
        const src = s.source orelse return;
        const staged = s.staged orelse return;
        s.savePendingNotes();
        src.install(src.ctx, staged) catch |e| log.warn("install on quit: {s}", .{@errorName(e)});
    }

    fn savePendingNotes(s: *Updates) void {
        const a = s.u.available orelse return;
        const st = s.store() orelse return;
        const text = U.pendingNotesJson(s.gpa, .{ .version = a.version, .notes = a.notes, .url = a.url, .source = .post_update }) catch return;
        defer s.gpa.free(text);
        st.write(app.persist.keys.pending_release_notes, text) catch {};
    }

    pub fn openDownloadPage(s: *Updates) void {
        var buf: [256]u8 = undefined;
        const v = if (s.u.available) |a| a.version else "";
        _ = s.ex.openPath(releaseUrl(&buf, v));
    }

    // Release notes -------------------------------------------------------------------

    /// "What's new": the available update's notes, else this version's.
    pub fn openReleaseNotes(s: *Updates) void {
        _ = s.notes_arena.reset(.retain_capacity);
        const a = s.notes_arena.allocator();
        var buf: [256]u8 = undefined;
        if (s.u.available) |up| {
            s.notes = .{ .version = a.dupe(u8, up.version) catch return, .notes = a.dupe(u8, up.notes) catch return, .url = a.dupe(u8, up.url) catch return, .source = .available };
        } else {
            s.notes = .{ .version = s.current, .notes = "", .url = a.dupe(u8, releaseUrl(&buf, s.current)) catch return, .source = .current };
        }
        s.notes_open = true;
        s.changed();
    }

    pub fn closeReleaseNotes(s: *Updates) void {
        s.notes_open = false;
        s.changed();
    }

    // The tray and the timer ----------------------------------------------------------

    pub fn tray(s: *const Updates) U.Tray {
        const v = if (s.u.available) |a| a.version else "";
        return U.describeTray(s.u.status, v, s.u.progressPercent());
    }

    pub fn nextDelay(s: *const Updates, now: i64) ?u64 {
        if (s.u.status == .downloading) return progress_poll_ms;
        var best: ?i64 = null;
        for ([_]?i64{ s.u.next_startup_ms, s.u.next_periodic_ms }) |d| {
            const v = d orelse continue;
            if (best == null or v < best.?) best = v;
        }
        const b = best orelse return null;
        // Far timers are re-armed on later ticks.
        return @intCast(std.math.clamp(b - now, 0, 60_000));
    }

    pub fn tick(s: *Updates, now: i64) bool {
        const v = s.version;
        if (s.u.silentCheckDue(now)) s.startCheck(true);
        const before = s.u.version;
        s.pollProgress();
        if (s.u.version != before) s.version +%= 1;
        return s.version != v;
    }
};

test {
    _ = @import("updater_glue_test.zig");
}
