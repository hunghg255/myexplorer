//! Updater state machine (VeloFiles `updater.ts`) without the network part:
//! the backend that fetches `latest.json` and downloads is not ported yet,
//! so callers report results here (`silentResult`, `manualResult`,
//! `downloadProgress`, `downloadFinished`). Time is passed in.
//! Persisted keys: last seen version (plain string) and pending release notes.
const std = @import("std");
const persist = @import("persist.zig");
const Allocator = std.mem.Allocator;

pub const repo_url = "https://github.com/shixiaozhong/VeloFiles";
pub const startup_delay_ms = 4_000;
pub const startup_retry_delays_ms = [_]i64{ 30_000, 120_000 };
pub const periodic_interval_ms: i64 = 6 * 60 * 60 * 1000;

pub const Status = enum { idle, checking, available, downloading, ready, up_to_date, dev, @"error" };

pub const Update = struct { version: []const u8, notes: []const u8, url: []const u8, can_install: bool };

pub const NotesSource = enum { post_update, current, available };

pub const NotesEntry = struct {
    version: []const u8,
    date: ?[]const u8 = null,
    notes: []const u8,
    url: []const u8,
    source: NotesSource,
};

pub const Progress = struct { received: u64, total: ?u64 };

/// `https://github.com/.../releases/tag/v1.2.3` (a leading `v` is dropped first).
pub fn releaseUrl(buf: []u8, version: []const u8) []const u8 {
    var v = std.mem.trim(u8, version, " \t\r\n");
    if (v.len > 0 and (v[0] == 'v' or v[0] == 'V')) v = v[1..];
    if (v.len == 0) return std.fmt.bufPrint(buf, "{s}/releases", .{repo_url}) catch buf[0..0];
    return std.fmt.bufPrint(buf, "{s}/releases/tag/v{s}", .{ repo_url, v }) catch buf[0..0];
}

pub const TrayAction = enum { check, open_about, install };

/// Tray tooltip/menu for the update state (the UI words it: `tray.*`).
pub const Tray = struct {
    badge: bool,
    which: enum { idle, ready, available, downloading, downloading_pct },
    action: TrayAction,
    pct: ?u8 = null,
};

pub fn describeTray(status: Status, version: []const u8, pct: ?u8) Tray {
    if (version.len > 0) switch (status) {
        .ready => return .{ .badge = true, .which = .ready, .action = .install },
        .available => return .{ .badge = true, .which = .available, .action = .open_about },
        .downloading => return .{ .badge = false, .which = if (pct != null) .downloading_pct else .downloading, .action = .open_about, .pct = pct },
        else => {},
    };
    return .{ .badge = false, .which = .idle, .action = .check };
}

pub const DownloadOptions = struct { auto_queue_on_quit: bool = false, quiet: bool = false };
pub const DownloadEnd = union(enum) { ok, aborted, failed: []const u8 };

pub const Updater = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    status: Status = .idle,
    available: ?Update = null,
    progress: ?Progress = null,
    error_message: ?[]const u8 = null,
    install_queued_on_quit: bool = false,
    cancelling: bool = false,
    download_opts: DownloadOptions = .{},
    // Schedule.
    scheduled: bool = false,
    next_startup_ms: ?i64 = null,
    retry_index: usize = 0,
    next_periodic_ms: ?i64 = null,
    check_in_flight: bool = false,
    /// The running silent check is a startup attempt (failures retry).
    startup_attempt: bool = false,
    version: u32 = 0,

    pub fn init(gpa: Allocator) Updater {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(u: *Updater) void {
        u.arena.deinit();
    }

    fn changed(u: *Updater) void {
        u.version +%= 1;
    }

    pub fn progressPercent(u: *const Updater) ?u8 {
        const p = u.progress orelse return null;
        const total = p.total orelse return null;
        if (total == 0) return null;
        const r = @round(@as(f64, @floatFromInt(p.received)) * 100 / @as(f64, @floatFromInt(total)));
        return @intFromFloat(std.math.clamp(r, 0, 100));
    }

    fn setAvailable(u: *Updater, found: Update) !void {
        const a = u.arena.allocator();
        u.available = .{ .version = try a.dupe(u8, found.version), .notes = try a.dupe(u8, found.notes), .url = try a.dupe(u8, found.url), .can_install = found.can_install };
    }

    fn setError(u: *Updater, msg: []const u8) !void {
        u.error_message = try u.arena.allocator().dupe(u8, msg);
        u.status = .@"error";
    }

    // Schedule: startup check 4 s after start, retries at +30 s and +120 s on
    // failure, then every 6 h. Only in packaged builds.

    pub fn schedule(u: *Updater, now_ms: i64, packaged: bool) void {
        if (u.scheduled) return;
        u.scheduled = true;
        if (!packaged) return;
        u.next_startup_ms = now_ms + startup_delay_ms;
        u.next_periodic_ms = now_ms + periodic_interval_ms;
    }

    pub fn cancelSchedule(u: *Updater) void {
        u.scheduled = false;
        u.next_startup_ms = null;
        u.next_periodic_ms = null;
        u.retry_index = 0;
    }

    /// Call each frame (or on a timer): true when a silent check should start now.
    pub fn silentCheckDue(u: *Updater, now_ms: i64) bool {
        if (u.next_startup_ms) |at| if (now_ms >= at) {
            u.next_startup_ms = null;
            switch (u.status) {
                .available, .downloading, .ready, .up_to_date => return false,
                else => {},
            }
            const go = u.beginSilent();
            u.startup_attempt = go;
            return go;
        };
        if (u.next_periodic_ms) |at| if (now_ms >= at) {
            u.next_periodic_ms = at + periodic_interval_ms;
            const go = u.beginSilent();
            if (go) u.startup_attempt = false;
            return go;
        };
        return false;
    }

    fn beginSilent(u: *Updater) bool {
        if (u.check_in_flight) return false;
        switch (u.status) {
            .checking, .downloading, .ready => return false,
            else => {},
        }
        u.check_in_flight = true;
        return true;
    }

    /// A silent check ended (`found` = newer version, `failed` = error, never
    /// shown). True when the caller should start a quiet download.
    pub fn silentResult(u: *Updater, found: ?Update, failed: bool, now_ms: i64, auto_download: bool) !bool {
        u.check_in_flight = false;
        defer u.startup_attempt = false;
        if (failed) {
            if (u.startup_attempt and u.scheduled and u.retry_index < startup_retry_delays_ms.len) {
                u.next_startup_ms = now_ms + startup_retry_delays_ms[u.retry_index];
                u.retry_index += 1;
            }
            return false;
        }
        u.next_startup_ms = null;
        if (u.status == .downloading or u.status == .ready) return false;
        const f = found orelse return false;
        try u.setAvailable(f);
        u.install_queued_on_quit = false;
        u.error_message = null;
        u.status = .available;
        u.changed();
        return f.can_install and auto_download;
    }

    /// "Check for updates" in Settings. False when nothing should be fetched
    /// (busy, or `dev` for an unpackaged build).
    pub fn beginManual(u: *Updater, packaged: bool) bool {
        switch (u.status) {
            .checking, .downloading, .ready => return false,
            else => {},
        }
        if (u.check_in_flight) return false;
        if (!packaged) {
            u.status = .dev;
            u.available = null;
            u.progress = null;
            u.error_message = null;
            u.install_queued_on_quit = false;
            u.changed();
            return false;
        }
        u.status = .checking;
        u.error_message = null;
        u.progress = null;
        u.check_in_flight = true;
        u.changed();
        return true;
    }

    pub const ManualResult = union(enum) { found: ?Update, failed: []const u8 };

    /// True when the caller should start a (non-quiet) download.
    pub fn manualResult(u: *Updater, r: ManualResult, auto_download: bool) !bool {
        u.check_in_flight = false;
        u.next_startup_ms = null;
        u.changed();
        switch (r) {
            .failed => |m| {
                try u.setError(m);
                return false;
            },
            .found => |f| {
                u.install_queued_on_quit = false;
                if (f) |x| {
                    try u.setAvailable(x);
                    u.status = .available;
                    return x.can_install and auto_download;
                }
                u.available = null;
                u.status = .up_to_date;
                return false;
            },
        }
    }

    /// Starts a download of the available update. False when there is none
    /// (or it cannot self-install) or one is already running/finished.
    pub fn beginDownload(u: *Updater, o: DownloadOptions) bool {
        const f = u.available orelse return false;
        if (!f.can_install or u.status == .downloading or u.status == .ready) return false;
        u.status = .downloading;
        u.progress = .{ .received = 0, .total = null };
        u.error_message = null;
        u.cancelling = false;
        u.download_opts = o;
        u.changed();
        return true;
    }

    pub fn downloadProgress(u: *Updater, p: Progress) void {
        if (u.status != .downloading or u.cancelling) return;
        u.progress = p;
        u.changed();
    }

    /// True when the caller should abort the running download.
    pub fn cancelDownload(u: *Updater) bool {
        if (u.status != .downloading) return false;
        u.cancelling = true;
        u.changed();
        return true;
    }

    /// The download ended. Aborted and quiet failures go back to `available`.
    /// Returns true when the caller should stage install-on-quit.
    pub fn downloadFinished(u: *Updater, end: DownloadEnd) !bool {
        defer u.cancelling = false;
        u.changed();
        const back = end == .aborted or u.cancelling or (end == .failed and u.download_opts.quiet);
        if (back) {
            u.progress = null;
            u.error_message = null;
            u.status = .available;
            return false;
        }
        switch (end) {
            .ok => {
                if (u.progress) |*p| if (p.total) |t| {
                    p.received = t;
                };
                u.status = .ready;
                return u.download_opts.auto_queue_on_quit;
            },
            .failed => |m| try u.setError(m),
            .aborted => unreachable,
        }
        return false;
    }

    pub fn installQueued(u: *Updater) void {
        u.install_queued_on_quit = true;
        u.changed();
    }

    pub fn installFailed(u: *Updater, msg: []const u8) !void {
        try u.setError(msg);
        u.changed();
    }
};

/// After start: what to do with the stored last-seen version and pending notes.
pub const PostUpdate = struct {
    /// Store `current` as last seen.
    write_last_seen: bool,
    /// Delete the pending notes key.
    remove_pending: bool,
    /// Show "What's new" with these (strings borrowed from the inputs/arena).
    show: ?NotesEntry,
};

/// First run records the version silently; a changed version shows the notes
/// once (pending ones saved before the install win over bundled ones, unless
/// `prefer_bundled`: pending notes in another language than the UI).
pub fn postUpdate(arena: Allocator, last_seen: ?[]const u8, current: []const u8, pending_text: ?[]const u8, bundled: ?NotesEntry, prefer_bundled: bool) !PostUpdate {
    const seen = if (last_seen) |s| std.mem.trim(u8, s, " \t\r\n\"") else "";
    if (seen.len == 0) return .{ .write_last_seen = true, .remove_pending = false, .show = null };
    if (std.mem.eql(u8, seen, current)) return .{ .write_last_seen = false, .remove_pending = false, .show = null };
    var pending: ?NotesEntry = null;
    if (pending_text) |txt| if (persist.parse(arena, txt)) |root| {
        if (std.mem.eql(u8, persist.asStr(persist.field(root, "version")) orelse "", current)) pending = .{
            .version = current,
            .date = persist.asStr(persist.field(root, "date")),
            .notes = persist.asStr(persist.field(root, "notes")) orelse "",
            .url = persist.asStr(persist.field(root, "url")) orelse "",
            .source = .post_update,
        };
    };
    const pending_notes = if (pending) |p| std.mem.trim(u8, p.notes, " \t\r\n") else "";
    const bundled_notes = if (bundled) |b| b.notes else "";
    const notes = if (prefer_bundled and bundled_notes.len > 0 and pending_notes.len > 0) bundled_notes else if (pending_notes.len > 0) pending_notes else bundled_notes;
    var out: PostUpdate = .{ .write_last_seen = true, .remove_pending = pending_text != null, .show = null };
    if (notes.len > 0 or pending != null) {
        var url_buf: [256]u8 = undefined;
        const url = if (pending) |p| (if (p.url.len > 0) p.url else try arena.dupe(u8, releaseUrl(&url_buf, current))) else try arena.dupe(u8, releaseUrl(&url_buf, current));
        out.show = .{ .version = current, .date = if (pending) |p| p.date orelse (if (bundled) |b| b.date else null) else if (bundled) |b| b.date else null, .notes = notes, .url = url, .source = .post_update };
    }
    return out;
}

/// The pending-notes JSON saved before installing.
pub fn pendingNotesJson(gpa: Allocator, e: NotesEntry) ![]u8 {
    var o: persist.Out = undefined;
    o.init(gpa);
    defer o.deinit();
    try o.w.beginObject();
    try o.kv("version", e.version);
    if (e.date) |d| try o.kv("date", d);
    try o.kv("notes", e.notes);
    try o.kv("url", e.url);
    try o.kv("source", @tagName(e.source));
    try o.w.endObject();
    return o.finish();
}

test {
    _ = @import("updater_test.zig");
}
