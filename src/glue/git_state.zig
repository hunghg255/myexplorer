//! Git for the file panes (VeloFiles' gitStatus.ts, gitWatch.ts): the
//! environment probe at startup, per-pane directory status jobs (polled by
//! the tick), the badge and repository summary caches the views read, and
//! live repository watching. Main thread only; core/git does the work.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const git = @import("../core/git/git.zig");
const jobs = @import("../core/jobs.zig");
const explorer_mod = @import("explorer.zig");
const Explorer = explorer_mod.Explorer;
const Win = explorer_mod.Win;
const Allocator = std.mem.Allocator;
const PaneId = app.pane.PaneId;

pub const StatusKind = git.StatusKind;

/// Most cached entry statuses; past it the cache starts over.
pub const max_entries = 4000;
/// Repository roots watched at most (core/git's own limit).
pub const max_watched = 16;
/// Child repositories watched per pane outside a repository.
pub const max_child_watched = 12;

pub const Entry = struct { kind: StatusKind, repo_root: bool };

/// A repository's branch and counts, for the status bar pill.
pub const Summary = struct {
    root: []u8,
    branch: []u8,
    detached: bool,
    ahead: u32,
    behind: u32,
    modified: u32,
    staged: u32,
    untracked: u32,
    conflicts: u32,
    clean: bool,

    fn free(s: Summary, gpa: Allocator) void {
        gpa.free(s.root);
        gpa.free(s.branch);
    }
};

const Query = struct { id: git.JobId, dir_key: []u8 };

/// The environment probe on a worker. The state waits for it before it
/// destroys `Git`; `done` frees it (or the state, once it is gone, does).
const Probe = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    gpa: Allocator,
    g: *git.Git,
    state: ?*GitState,
    custom_path: []u8,
    arena: std.heap.ArenaAllocator,
    env: ?git.Environment = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(j: *jobs.Job) void {
        const p: *Probe = @fieldParentPtr("job", j);
        const a = p.arena.allocator();
        p.env = (if (p.custom_path.len > 0)
            p.g.setExecutablePath(a, p.custom_path)
        else
            p.g.probeEnvironment(a, true)) catch null;
        p.finished.store(true, .release);
    }

    fn done(j: *jobs.Job) void {
        const p: *Probe = @fieldParentPtr("job", j);
        if (p.state) |s| s.probed(p);
        p.arena.deinit();
        p.gpa.free(p.custom_path);
        p.gpa.destroy(p);
    }
};

pub const GitState = struct {
    gpa: Allocator,
    g: ?*git.Git = null,
    ex: ?*Explorer = null,
    /// Null until the probe answers.
    available: ?bool = null,
    version_text: []u8 = &.{},
    exe_path: []u8 = &.{},
    probe: ?*Probe = null,
    statuses: std.StringHashMapUnmanaged(Entry) = .empty,
    /// Directory key -> its repository summary (null: not in a repository).
    summaries: std.StringHashMapUnmanaged(?Summary) = .empty,
    queries: std.ArrayList(Query) = .empty,
    /// Bumped when statuses change (views redraw, panes re-request).
    version: u32 = 0,
    /// Bumped to make every pane ask again (refresh, focus, dirty repos).
    seq: u32 = 0,
    watched_sig: u64 = 0,

    pub fn init(gpa: Allocator) GitState {
        return .{ .gpa = gpa };
    }

    /// Creates core/git and probes the environment (custom executable from the prefs).
    pub fn start(s: *GitState, ex: *Explorer) void {
        s.ex = ex;
        s.g = git.Git.create(s.gpa, ex.io) catch return;
        s.reprobe(ex.prefs.git_executable_path);
    }

    /// Probes again with `custom_path` ("" = find git on PATH).
    pub fn reprobe(s: *GitState, custom_path: []const u8) void {
        const g = s.g orelse return;
        if (s.probe != null) return;
        const p = s.gpa.create(Probe) catch return;
        const path = s.gpa.dupe(u8, custom_path) catch {
            s.gpa.destroy(p);
            return;
        };
        p.* = .{ .gpa = s.gpa, .g = g, .state = s, .custom_path = path, .arena = .init(s.gpa) };
        s.probe = p;
        jobs.submit(&p.job);
    }

    fn probed(s: *GitState, p: *Probe) void {
        s.probe = null;
        const e = p.env orelse git.Environment{ .available = false };
        s.available = e.available;
        replace(s.gpa, &s.version_text, e.version);
        replace(s.gpa, &s.exe_path, e.executable_path);
        s.clear();
        s.seq +%= 1;
        if (s.ex) |ex| {
            ex.ensureTick();
            ex.redraw();
        }
    }

    pub fn deinit(s: *GitState) void {
        if (s.probe) |p| {
            // Its worker uses `g`: wait for it before `g` goes.
            while (!p.finished.load(.acquire)) std.Thread.yield() catch {};
            p.state = null;
        }
        if (s.g) |g| {
            for (s.queries.items) |q| g.releaseJob(q.id);
            g.destroy();
        }
        for (s.queries.items) |q| s.gpa.free(q.dir_key);
        s.queries.deinit(s.gpa);
        s.clear();
        s.statuses.deinit(s.gpa);
        s.summaries.deinit(s.gpa);
        s.gpa.free(s.version_text);
        s.gpa.free(s.exe_path);
    }

    /// Whether badges and queries run (git found and the pref on).
    pub fn enabled(s: *const GitState, prefs: *const app.prefs.Prefs) bool {
        return prefs.git_status_enabled and s.available == true and s.g != null;
    }

    /// Drops every cached status and summary.
    pub fn clear(s: *GitState) void {
        var it = s.statuses.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        s.statuses.clearRetainingCapacity();
        var si = s.summaries.iterator();
        while (si.next()) |e| {
            s.gpa.free(e.key_ptr.*);
            if (e.value_ptr.*) |v| v.free(s.gpa);
        }
        s.summaries.clearRetainingCapacity();
        s.version +%= 1;
    }

    /// The badge `path` shows under the prefs (clean and ignored are optional).
    pub fn badgeFor(s: *const GitState, prefs: *const app.prefs.Prefs, path: []const u8) ?StatusKind {
        if (!s.enabled(prefs) or s.statuses.count() == 0) return null;
        var buf: [1024]u8 = undefined;
        const key = keyInto(&buf, path) orelse return null;
        const e = s.statuses.get(key) orelse return null;
        return switch (e.kind) {
            .none => null,
            .clean => if (prefs.git_show_clean_badge) .clean else null,
            .ignored => if (prefs.git_show_ignored_badge) .ignored else null,
            else => e.kind,
        };
    }

    /// The repository summary of the folder `dir`, once known.
    pub fn summaryFor(s: *const GitState, dir: []const u8) ?Summary {
        var buf: [1024]u8 = undefined;
        const key = keyInto(&buf, dir) orelse return null;
        return (s.summaries.get(key) orelse return null);
    }

    /// Forgets what is cached under (or over) `path`, here and in core/git.
    pub fn invalidate(s: *GitState, path: []const u8) void {
        if (s.g) |g| g.invalidatePath(path);
        var buf: [1024]u8 = undefined;
        const key = keyInto(&buf, path) orelse return;
        dropUnder(s.gpa, Entry, &s.statuses, key);
        var drop: std.ArrayList([]const u8) = .empty;
        defer drop.deinit(s.gpa);
        var it = s.summaries.iterator();
        while (it.next()) |e| if (overlaps(e.key_ptr.*, key)) drop.append(s.gpa, e.key_ptr.*) catch {};
        for (drop.items) |k| if (s.summaries.fetchRemove(k)) |kv| {
            if (kv.value) |v| v.free(s.gpa);
            s.gpa.free(kv.key);
        };
        s.seq +%= 1;
        s.version +%= 1;
    }

    /// Before deleting `paths`: their watchers stop (Windows locks watched folders).
    pub fn unwatchUnder(s: *GitState, paths: []const []const u8) void {
        if (s.g) |g| g.unwatchUnder(paths);
        s.watched_sig = 0;
    }

    /// The status bar pill was clicked: `dir` is queried again from scratch.
    pub fn refresh(s: *GitState, dir: []const u8) void {
        s.invalidate(dir);
        if (s.ex) |ex| ex.ensureTick();
    }

    pub fn busy(s: *const GitState) bool {
        return s.queries.items.len > 0 or s.probe != null;
    }

    pub fn watching(s: *const GitState) bool {
        return s.watched_sig != 0 and s.watched_sig != 1;
    }

    // Pane queries.

    /// Before a frame: starts the status query of pane `id` when its folder,
    /// listing, prefs or the refresh sequence changed.
    pub fn syncPane(s: *GitState, w: *Win, id: PaneId) void {
        const ex = w.ex;
        const i = @backingInt(id);
        const path = w.tabs.paneState(id).path;
        const prefs = &ex.prefs;
        if (!s.enabled(prefs) or app.paths.isNonDirectoryPath(path)) {
            w.git_sig[i] = 0;
            return;
        }
        const v = w.pv(id);
        const listing = v.listing orelse return;
        if (v.state != .ready) return;
        var h = std.hash.Wyhash.init(7);
        h.update(path);
        h.update(std.mem.asBytes(&w.listing_gen[i]));
        h.update(std.mem.asBytes(&s.seq));
        const knobs = [_]u32{ @intFromBool(prefs.git_show_ignored_badge), @intFromBool(prefs.git_scan_child_repos), @intFromBool(prefs.git_local_drives_only), prefs.git_timeout_secs, prefs.git_max_child_repos, prefs.git_max_concurrency };
        h.update(std.mem.asBytes(&knobs));
        const sig = h.final() | 1;
        if (sig == w.git_sig[i]) return;
        const refreshed = w.git_tick[i] != w.tabs.refresh_tick[i];
        w.git_sig[i] = sig;
        w.git_tick[i] = w.tabs.refresh_tick[i];
        if (refreshed) s.invalidateKeepSeq(path);
        s.startQuery(path, listing.entries, prefs, refreshed);
    }

    fn invalidateKeepSeq(s: *GitState, path: []const u8) void {
        const seq = s.seq;
        s.invalidate(path);
        s.seq = seq;
    }

    fn startQuery(s: *GitState, dir: []const u8, entries: []const fs.FileEntry, prefs: *const app.prefs.Prefs, force: bool) void {
        const g = s.g orelse return;
        const gpa = s.gpa;
        const key = keyAlloc(gpa, dir) catch return;
        // One query per folder: a newer one replaces it.
        var i: usize = 0;
        while (i < s.queries.items.len) {
            if (std.mem.eql(u8, s.queries.items[i].dir_key, key)) {
                const q = s.queries.orderedRemove(i);
                g.releaseJob(q.id);
                gpa.free(q.dir_key);
            } else i += 1;
        }
        const kids = gpa.alloc(git.Child, entries.len) catch return gpa.free(key);
        defer gpa.free(kids);
        for (entries, kids) |e, *k| k.* = .{ .path = e.path, .is_dir = e.is_dir };
        const id = g.startDirQuery(dir, kids, .{
            .include_ignored = prefs.git_show_ignored_badge,
            .scan_child_repos = prefs.git_scan_child_repos,
            .local_drives_only = prefs.git_local_drives_only,
            .timeout_secs = prefs.git_timeout_secs,
            .max_child_repos = prefs.git_max_child_repos,
            .max_concurrency = prefs.git_max_concurrency,
            .force = force,
        }) catch return gpa.free(key);
        s.queries.append(gpa, .{ .id = id, .dir_key = key }) catch {
            g.releaseJob(id);
            gpa.free(key);
            return;
        };
        if (s.ex) |ex| ex.ensureTick();
    }

    /// The tick: drains the queries; true when statuses changed.
    pub fn poll(s: *GitState) bool {
        const g = s.g orelse return false;
        var changed = false;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        var i: usize = 0;
        while (i < s.queries.items.len) {
            const q = s.queries.items[i];
            const snap = (g.pollJob(arena.allocator(), q.id) catch null) orelse {
                s.gpa.free(s.queries.orderedRemove(i).dir_key);
                continue;
            };
            if (snap.updates.len > 0 or snap.repo_summary != null) changed = true;
            if (s.statuses.count() + snap.updates.len > max_entries) s.dropStatuses();
            for (snap.updates) |u| s.putStatus(u.path, .{ .kind = u.status, .repo_root = u.is_repo_root });
            if (snap.repo_summary) |rs| s.putSummary(q.dir_key, rs);
            if (snap.done) {
                if (snap.repo_summary == null and !s.summaries.contains(q.dir_key)) s.putNoRepo(q.dir_key);
                g.releaseJob(q.id);
                s.gpa.free(s.queries.orderedRemove(i).dir_key);
                changed = true;
                continue;
            }
            i += 1;
        }
        if (changed) s.version +%= 1;
        return changed;
    }

    fn dropStatuses(s: *GitState) void {
        var it = s.statuses.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        s.statuses.clearRetainingCapacity();
    }

    fn putStatus(s: *GitState, path: []const u8, e: Entry) void {
        const key = keyAlloc(s.gpa, path) catch return;
        const gop = s.statuses.getOrPut(s.gpa, key) catch return s.gpa.free(key);
        if (gop.found_existing) s.gpa.free(key);
        gop.value_ptr.* = e;
    }

    fn putSummary(s: *GitState, dir_key: []const u8, rs: git.RepoSummary) void {
        const gpa = s.gpa;
        const root = gpa.dupe(u8, rs.repo_root) catch return;
        const branch = gpa.dupe(u8, rs.branch) catch return gpa.free(root);
        const v: Summary = .{ .root = root, .branch = branch, .detached = rs.detached, .ahead = rs.ahead, .behind = rs.behind, .modified = rs.modified_count, .staged = rs.staged_count, .untracked = rs.untracked_count, .conflicts = rs.conflict_count, .clean = rs.is_clean };
        s.setSummary(dir_key, v);
    }

    fn putNoRepo(s: *GitState, dir_key: []const u8) void {
        s.setSummary(dir_key, null);
    }

    fn setSummary(s: *GitState, dir_key: []const u8, v: ?Summary) void {
        const gpa = s.gpa;
        if (s.summaries.getPtr(dir_key)) |old| {
            if (old.*) |o| o.free(gpa);
            old.* = v;
            return;
        }
        const key = gpa.dupe(u8, dir_key) catch {
            if (v) |x| x.free(gpa);
            return;
        };
        s.summaries.put(gpa, key, v) catch {
            gpa.free(key);
            if (v) |x| x.free(gpa);
        };
    }

    // Watching.

    /// Watches the repositories the panes show (their own, else child
    /// repositories); changes settle into `takeDirty` on the tick.
    pub fn syncWatch(s: *GitState, ex: *Explorer) void {
        const g = s.g orelse return;
        const gpa = s.gpa;
        var roots: std.ArrayList([]const u8) = .empty;
        defer roots.deinit(gpa);
        if (s.enabled(&ex.prefs) and ex.prefs.git_live_watch_enabled) {
            for (ex.wins.items) |w| for (w.shownPanes()) |id| {
                const path = w.tabs.paneState(id).path;
                if (app.paths.isNonDirectoryPath(path)) continue;
                if (s.summaryFor(path)) |sum| {
                    addRoot(gpa, &roots, sum.root);
                    continue;
                }
                var n: usize = 0;
                for (w.tabs.visibleEntries(id)) |e| {
                    if (n >= max_child_watched) break;
                    var buf: [1024]u8 = undefined;
                    const k = keyInto(&buf, e.path) orelse continue;
                    const st = s.statuses.get(k) orelse continue;
                    if (!st.repo_root) continue;
                    addRoot(gpa, &roots, e.path);
                    n += 1;
                }
            };
        }
        if (roots.items.len > max_watched) roots.shrinkRetainingCapacity(max_watched);
        var h = std.hash.Wyhash.init(3);
        for (roots.items) |r| h.update(r);
        const sig: u64 = if (roots.items.len == 0) 1 else h.final() | 2;
        if (sig == s.watched_sig) return;
        s.watched_sig = sig;
        g.setWatchedRepos(roots.items) catch {};
    }

    /// The tick: repositories that changed are queried again.
    pub fn takeDirty(s: *GitState) bool {
        const g = s.g orelse return false;
        if (g.watchedRepoCount() == 0) return false;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const roots = g.takeDirtyRepos(arena.allocator()) catch return false;
        if (roots.len == 0) return false;
        for (roots) |r| {
            var buf: [1024]u8 = undefined;
            const key = keyInto(&buf, r) orelse continue;
            dropUnder(s.gpa, Entry, &s.statuses, key);
        }
        s.seq +%= 1;
        s.version +%= 1;
        return true;
    }
};

fn addRoot(gpa: Allocator, roots: *std.ArrayList([]const u8), root: []const u8) void {
    for (roots.items) |r| if (app.paths.pathsEqual(r, root)) return;
    roots.append(gpa, root) catch {};
}

fn replace(gpa: Allocator, slot: *[]u8, text: []const u8) void {
    const copy = gpa.dupe(u8, text) catch return;
    gpa.free(slot.*);
    slot.* = copy;
}

/// Path key: `/` as `\`, lowercase, no trailing separator (in `buf`).
pub fn keyInto(buf: []u8, path: []const u8) ?[]const u8 {
    const t = std.mem.trimEnd(u8, std.mem.trim(u8, path, " \t\r\n"), "\\/");
    if (t.len == 0 or t.len > buf.len) return null;
    for (t, buf[0..t.len]) |c, *o| o.* = if (c == '/') '\\' else std.ascii.toLower(c);
    return buf[0..t.len];
}

fn keyAlloc(gpa: Allocator, path: []const u8) ![]u8 {
    var buf: [1024]u8 = undefined;
    const k = keyInto(&buf, path) orelse return error.NameTooLong;
    return gpa.dupe(u8, k);
}

/// `a` is `b`, inside it, or holds it.
fn overlaps(a: []const u8, b: []const u8) bool {
    return under(a, b) or under(b, a);
}

fn under(child: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, child, parent)) return false;
    return child.len == parent.len or child[parent.len] == '\\';
}

fn dropUnder(gpa: Allocator, comptime V: type, map: *std.StringHashMapUnmanaged(V), key: []const u8) void {
    var drop: std.ArrayList([]const u8) = .empty;
    defer drop.deinit(gpa);
    var it = map.keyIterator();
    while (it.next()) |k| if (under(k.*, key)) drop.append(gpa, k.*) catch {};
    for (drop.items) |k| if (map.fetchRemove(k)) |kv| gpa.free(kv.key);
}

test "path keys fold case and separators" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("c:\\a\\b", keyInto(&buf, "C:/A/b\\").?);
    try std.testing.expect(under("c:\\a\\b", "c:\\a"));
    try std.testing.expect(!under("c:\\ab", "c:\\a"));
    try std.testing.expect(overlaps("c:\\a", "c:\\a\\b"));
}
