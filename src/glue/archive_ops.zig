//! Archive commands (VeloFiles' actionsArchive.ts): open an archive as a
//! folder, compress and extract dialogs, extract all / here / to a folder
//! with the conflict pre-inspection (conflict dialog, kind extract),
//! extract selected and drag-out, open an inner file (extracted to a temp
//! folder, then opened), and the password prompt loop. One prompt-driven
//! operation per window (`Win.archive_op`); blocking calls run as jobs.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const archive = @import("../core/archive/archive.zig");
const jobs = @import("../core/jobs.zig");
const L = @import("../i18n/i18n.zig").L;
const explorer_mod = @import("explorer.zig");
const tasks = @import("archive_tasks.zig");
const Explorer = explorer_mod.Explorer;
const Win = explorer_mod.Win;
const Allocator = std.mem.Allocator;
const PaneId = app.pane.PaneId;
const FileEntry = fs.FileEntry;

pub const Task = tasks.Task;
pub const deinitTasks = tasks.deinitTasks;
pub const ExtractRequest = tasks.ExtractRequest;
pub const startCompress = tasks.startCompress;
pub const formatLabel = tasks.formatLabel;

pub const OpKind = enum { unlock, extract, extract_selected, open_inner };

/// A prompt-driven archive operation of a window.
pub const Op = struct {
    serial: u32,
    kind: OpKind,
    arena: std.heap.ArenaAllocator,
    req: ExtractRequest,
    /// Inner paths (extract selected, open inner).
    inner: []const []const u8 = &.{},
    /// Conflict walk of an extract into an existing folder.
    conflicts: []const fs.types.ExtractConflictItem = &.{},
    at: usize = 0,
    rules: std.ArrayList(fs.types.ExtractConflictRule) = .empty,
    apply_all: ?fs.ConflictPolicy = null,
    waiting: enum { none, password, job, conflict, reload } = .none,

    pub fn deinit(o: *Op) void {
        o.arena.deinit();
    }
};

var next_serial: u32 = 1;

fn dropOp(w: *Win) void {
    if (w.archive_op) |*o| o.deinit();
    w.archive_op = null;
}

fn newOp(w: *Win, kind: OpKind, req: ExtractRequest, inner: []const []const u8) !*Op {
    if (w.archive_op != null) dropOp(w);
    var o: Op = .{ .serial = next_serial, .kind = kind, .arena = .init(w.ex.gpa), .req = undefined };
    next_serial +%= 1;
    errdefer o.arena.deinit();
    const a = o.arena.allocator();
    o.req = .{
        .archive = try a.dupe(u8, req.archive),
        .name = try a.dupe(u8, req.name),
        .dest_dir = try a.dupe(u8, req.dest_dir),
        .into_subfolder = req.into_subfolder,
        .show = req.show,
        .custom_dest = req.custom_dest,
        .pane = req.pane,
    };
    o.inner = try app.strings.dupeList(a, inner);
    w.archive_op = o;
    return &w.archive_op.?;
}

fn toast(w: *Win, msg: []const u8, tone: app.toasts.Tone) void {
    w.ex.toast(w, msg, tone);
}

// Opening.

/// Opens a browsable archive file as a folder (or in a new tab).
pub fn browse(w: *Win, archive_path: []const u8, new_tab: bool, pane: ?PaneId) void {
    if (!app.archive_path.isBrowsable(archive_path)) return;
    const gpa = w.ex.gpa;
    const view = app.archive_path.viewPath(gpa, archive_path, "") catch return;
    defer gpa.free(view);
    if (new_tab) w.tabs.openNewTab(view, null) catch {} else w.tabs.navigate(view, pane, .{}) catch {};
    w.ex.redraw();
}

/// An archive view's own archive file, if the pane shows one.
pub fn currentArchive(w: *Win, pane: ?PaneId, out: []u8) ?[]const u8 {
    const path = w.tabs.paneState(w.tabs.resolve(pane)).path;
    if (!app.paths.isArchiveView(path)) return null;
    const rest = path[app.archive_path.prefix.len..];
    const end = std.mem.findScalar(u8, rest, app.archive_path.sep) orelse rest.len;
    if (end == 0 or end > out.len) return null;
    @memcpy(out[0..end], rest[0..end]);
    return out[0..end];
}

/// The inner path of an `archive://a|inner` entry path.
pub fn innerOf(path: []const u8) ?[]const u8 {
    if (!app.paths.isArchiveView(path)) return null;
    const i = std.mem.findScalar(u8, path, app.archive_path.sep) orelse return null;
    const inner = path[i + 1 ..];
    return if (inner.len > 0) inner else null;
}

fn archiveOfEntry(path: []const u8) ?[]const u8 {
    if (!app.paths.isArchiveView(path)) return null;
    const rest = path[app.archive_path.prefix.len..];
    const end = std.mem.findScalar(u8, rest, app.archive_path.sep) orelse rest.len;
    return if (end > 0) rest[0..end] else null;
}

// Dialogs.

/// The compress dialog for `paths` (default: the selection).
pub fn openCompressDialog(w: *Win, paths: ?[]const []const u8, pane: ?PaneId) void {
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const targets = paths orelse (w.selectedPaths(arena.allocator()) catch return);
    if (targets.len == 0) return;
    const dest = w.tabs.paneState(w.tabs.resolve(pane)).path;
    if (app.paths.isNonDirectoryPath(dest)) return;
    var name: []const u8 = "Archive";
    if (targets.len == 1) {
        const base = app.paths.folderTitle(targets[0]);
        const dot = std.mem.findScalarLast(u8, base, '.');
        const stem = if (dot) |d| (if (d > 0) base[0..d] else base) else base;
        if (stem.len > 0) name = stem;
    }
    w.ui.openDialog(.{ .compress = .{ .paths = targets, .default_name = name, .pane = w.tabs.resolve(pane) } }) catch {};
    w.ex.redraw();
}

/// The extract dialog of an archive file, its destination beside it (or in the pane's folder).
pub fn openExtractDialog(w: *Win, e: FileEntry, pane: ?PaneId) void {
    const gpa = w.ex.gpa;
    const id = w.tabs.resolve(pane);
    const pane_path = w.tabs.paneState(id).path;
    const parent = app.paths.parentDir(e.path) orelse "";
    const base = if (app.paths.isNonDirectoryPath(pane_path)) parent else pane_path;
    const dest = fs.joinPath(gpa, base, app.archive_path.stemName(e.name)) catch return;
    defer gpa.free(dest);
    w.ui.openDialog(.{ .extract = .{ .entry = e, .default_dest_dir = dest, .pane = id } }) catch {};
    w.ex.redraw();
}

fn archiveEntry(path: []const u8) FileEntry {
    const name = app.paths.folderTitle(path);
    const dot = std.mem.findScalarLast(u8, name, '.');
    return .{ .name = name, .path = path, .is_dir = false, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = if (dot) |d| name[d + 1 ..] else "", .kind = .archive };
}

/// The extract dialog of the archive the pane browses.
pub fn openExtractCurrentDialog(w: *Win, pane: ?PaneId) void {
    var buf: [4096]u8 = undefined;
    const a = currentArchive(w, pane, &buf) orelse return;
    openExtractDialog(w, archiveEntry(a), pane);
}

// Extracting.

/// Extracts archive file `e` (into its own subfolder or straight into
/// `dest`, default: the pane's folder or the archive's).
pub fn extractEntry(w: *Win, e: FileEntry, into_subfolder: bool, pane: ?PaneId, dest_override: ?[]const u8, show: bool) void {
    const id = w.tabs.resolve(pane);
    if (w.ui.conflict != null or w.pending != null) return toast(w, L.actions.text(.finishConflictFirst), .warning);
    const pane_path = w.tabs.paneState(id).path;
    const parent = app.paths.parentDir(e.path) orelse "";
    const dest = dest_override orelse (if (app.paths.isNonDirectoryPath(pane_path)) parent else pane_path);
    if (dest.len == 0) return toast(w, L.actions.text(.noExtractDest), .@"error");
    const o = newOp(w, .extract, .{ .archive = e.path, .name = e.name, .dest_dir = dest, .into_subfolder = into_subfolder, .show = show, .custom_dest = dest_override != null, .pane = id }, &.{}) catch return;
    stepExtract(w, o);
}

/// "Extract all" in an archive view: into a subfolder beside the archive.
pub fn extractCurrentAll(w: *Win, pane: ?PaneId) void {
    var buf: [4096]u8 = undefined;
    const a = currentArchive(w, pane, &buf) orelse return;
    const host = app.paths.parentDir(a) orelse return;
    extractEntry(w, archiveEntry(a), true, pane, host, false);
}

/// Starts over after a password error of a running extraction.
pub fn retryExtract(w: *Win, r: ExtractRequest, invalid: bool) void {
    const o = newOp(w, .extract, r, &.{}) catch return;
    askPassword(w, o, invalid);
}

fn stepExtract(w: *Win, o: *Op) void {
    if (o.req.into_subfolder) {
        tasks.startExtract(w, o.req, &.{}, .overwrite);
        return dropOp(w);
    }
    o.waiting = .job;
    o.conflicts = &.{};
    o.at = 0;
    o.rules = .empty;
    o.apply_all = null;
    InspectJob.start(w, o) catch dropOp(w);
}

/// Extracts the selected archive items (or `paths`) into `dest`
/// (default: the folder holding the archive). Drag-out lands here too.
pub fn extractSelected(w: *Win, paths: ?[]const []const u8, dest: ?[]const u8, pane: ?PaneId) void {
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const id = w.tabs.resolve(pane);
    const sel = paths orelse w.tabs.paneState(id).selected.items;
    if (sel.len == 0) return toast(w, L.actions.text(.selectToExtract), .info);
    var buf: [4096]u8 = undefined;
    var archive_path: []const u8 = currentArchive(w, id, &buf) orelse "";
    var inner: std.ArrayList([]const u8) = .empty;
    for (sel) |p| if (innerOf(p)) |i| {
        if (archive_path.len == 0) archive_path = archiveOfEntry(p) orelse "";
        inner.append(a, i) catch return;
    };
    if (archive_path.len == 0 or inner.items.len == 0) return;
    const target = dest orelse (app.paths.parentDir(archive_path) orelse "");
    if (target.len == 0 or app.paths.isNonDirectoryPath(target)) return toast(w, L.actions.text(.noDestFolder), .@"error");
    const msg = (if (inner.items.len == 1)
        L.actions.alloc(w.ex.gpa, .extractingOne, .{ .name = app.paths.folderTitle(inner.items[0]) })
    else
        L.actions.alloc(w.ex.gpa, .extractingMany, .{ .count = a.print("{d}", .{inner.items.len}) catch "" })) catch null;
    if (msg) |m| {
        defer w.ex.gpa.free(m);
        toast(w, m, .info);
    }
    const o = newOp(w, .extract_selected, .{ .archive = archive_path, .name = app.paths.folderTitle(archive_path), .dest_dir = target, .into_subfolder = false, .pane = id }, inner.items) catch return;
    EntriesJob.start(w, o) catch dropOp(w);
}

/// Opens a file inside an archive: extracted to a temp folder, then opened.
pub fn openInner(w: *Win, entry_path: []const u8) void {
    const archive_path = archiveOfEntry(entry_path) orelse return;
    const inner = innerOf(entry_path) orelse return;
    const gpa = w.ex.gpa;
    const msg = L.actions.alloc(gpa, .openingInner, .{ .name = app.paths.folderTitle(inner) }) catch null;
    if (msg) |m| {
        defer gpa.free(m);
        toast(w, m, .info);
    }
    const tmp = tempDir(gpa, archive_path) catch return;
    defer gpa.free(tmp);
    const o = newOp(w, .open_inner, .{ .archive = archive_path, .name = app.paths.folderTitle(archive_path), .dest_dir = tmp, .into_subfolder = false }, &.{inner}) catch return;
    EntriesJob.start(w, o) catch dropOp(w);
}

/// `<temp>/myexplorer-archive/<hash of the archive path>`.
fn tempDir(gpa: Allocator, archive_path: []const u8) ![]u8 {
    const base = fs.getEnv(gpa, "TEMP") orelse fs.getEnv(gpa, "TMPDIR") orelse try gpa.dupe(u8, if (@import("builtin").os.tag == .windows) "C:\\Windows\\Temp" else "/tmp");
    defer gpa.free(base);
    var name: [48]u8 = undefined;
    const sub = std.fmt.bufPrint(&name, "myexplorer-archive-{x}", .{std.hash.Wyhash.hash(0, archive_path)}) catch unreachable;
    return fs.joinPath(gpa, base, sub);
}

// Unlock.

/// Asks for the password of `archive_path`, then reloads its views.
pub fn unlock(w: *Win, archive_path: []const u8, invalid: bool) void {
    if (invalid) w.ex.passwords.clear(archive_path);
    const o = newOp(w, .unlock, .{ .archive = archive_path, .name = app.paths.folderTitle(archive_path), .dest_dir = "", .into_subfolder = false }, &.{}) catch return;
    askPassword(w, o, invalid);
}

/// A listing of an archive view failed for want of a password: an unlock
/// waiting on that reload asks again (wrong password).
pub fn listingFailed(w: *Win, path: []const u8, err_name: []const u8) void {
    const o = &(w.archive_op orelse return);
    if (o.kind != .unlock or o.waiting != .reload) return;
    const a = archiveOfEntry(path) orelse return;
    if (!app.paths.pathsEqual(a, o.req.archive)) return;
    const pw = std.mem.eql(u8, err_name, "PasswordRequired") or std.mem.eql(u8, err_name, "InvalidPassword");
    if (!pw) return dropOp(w);
    w.ex.passwords.clear(o.req.archive);
    askPassword(w, o, true);
}

/// The archive view loaded: an unlock waiting on it is over.
pub fn listingLoaded(w: *Win, path: []const u8) void {
    const o = &(w.archive_op orelse return);
    if (o.kind != .unlock or o.waiting != .reload) return;
    const a = archiveOfEntry(path) orelse return;
    if (app.paths.pathsEqual(a, o.req.archive)) dropOp(w);
}

/// Whether a listing error is a password error.
pub fn isPasswordError(err_name: []const u8) bool {
    return std.mem.eql(u8, err_name, "PasswordRequired") or std.mem.eql(u8, err_name, "InvalidPassword");
}

// Password prompt.

fn askPassword(w: *Win, o: *Op, invalid: bool) void {
    o.waiting = .password;
    w.ui.askArchivePassword(o.req.archive, o.req.name, invalid) catch dropOp(w);
    w.ex.redraw();
}

/// The password dialog answered (null = cancelled).
pub fn answerPassword(w: *Win, password: ?[]const u8) void {
    w.ui.answerPassword(password) catch {};
    const ans = w.ui.takePasswordAnswer();
    defer if (ans) |x| if (x.password) |p| {
        std.crypto.secureZero(u8, p);
        w.ex.gpa.free(p);
    };
    const o = &(w.archive_op orelse return);
    if (o.waiting != .password) return;
    const pw = if (ans) |x| x.password else null;
    if (pw == null or pw.?.len == 0) {
        if (o.kind != .unlock) toast(w, L.actions.text(.extractionCancelled), .info);
        return dropOp(w);
    }
    w.ex.passwords.set(o.req.archive, pw.?) catch {};
    switch (o.kind) {
        .unlock => {
            o.waiting = .reload;
            w.ex.refreshAll();
        },
        .extract => stepExtract(w, o),
        .extract_selected, .open_inner => EntriesJob.start(w, o) catch dropOp(w),
    }
    w.ex.redraw();
}

fn passwordKind(err: anyerror) ?app.archive_passwords.ErrorKind {
    return switch (err) {
        error.PasswordRequired => .required,
        error.InvalidPassword => .invalid,
        else => null,
    };
}

fn onPasswordError(w: *Win, o: *Op, k: app.archive_passwords.ErrorKind) void {
    if (k == .invalid) w.ex.passwords.clear(o.req.archive);
    askPassword(w, o, k == .invalid);
}

// Conflicts (extract into an existing folder).

fn askNextConflict(w: *Win, o: *Op) void {
    while (o.at < o.conflicts.len) {
        const item = o.conflicts[o.at];
        if (o.apply_all) |p| {
            o.rules.append(o.arena.allocator(), .{ .relative_path = item.relative_path, .policy = p }) catch {};
            o.at += 1;
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const slash = std.mem.findScalarLast(u8, item.relative_path, '/');
        const inner_parent = if (slash) |s| item.relative_path[0..s] else "";
        const dest_title = app.paths.folderTitle(o.req.dest_dir);
        o.waiting = .conflict;
        w.ui.askConflict(.{
            .kind = .extract,
            .dest_dir = o.req.dest_dir,
            .source = item.source,
            .existing = item.existing,
            .source_folder_label = if (inner_parent.len > 0) a.print("{s}/{s}", .{ o.req.name, inner_parent }) catch null else o.req.name,
            .dest_folder_label = if (inner_parent.len > 0) a.print("{s}/{s}", .{ dest_title, inner_parent }) catch null else dest_title,
            .conflict_index = o.at,
            .total_conflicts = o.conflicts.len,
        }) catch return dropOp(w);
        w.ex.redraw();
        return;
    }
    tasks.startExtract(w, o.req, o.rules.items, o.apply_all orelse .overwrite);
    dropOp(w);
}

/// The conflict dialog answered for an archive extraction; false when
/// the conflict was not ours (a paste's).
pub fn answerConflict(w: *Win, ans: app.ui_state.ConflictAnswer) bool {
    const o = &(w.archive_op orelse return false);
    if (o.waiting != .conflict) return false;
    const policy: fs.ConflictPolicy = switch (ans.choice) {
        .cancel => {
            toast(w, L.actions.text(.extractionCancelled), .info);
            dropOp(w);
            return true;
        },
        .overwrite => .overwrite,
        .skip => .skip,
        .keep_both => .keep_both,
    };
    const item = o.conflicts[o.at];
    o.rules.append(o.arena.allocator(), .{ .relative_path = item.relative_path, .policy = policy }) catch {};
    if (ans.apply_all) o.apply_all = policy;
    o.at += 1;
    askNextConflict(w, o);
    return true;
}

// Jobs.

/// `inspectExtractConflicts` on a worker.
const InspectJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    ex: *Explorer,
    win: u32,
    op: u32,
    arena: std.heap.ArenaAllocator,
    archive: []const u8 = "",
    dest: []const u8 = "",
    password: ?[]const u8 = null,
    result: anyerror![]fs.types.ExtractConflictItem = error.Cancelled,

    fn start(w: *Win, o: *Op) !void {
        const ex = w.ex;
        const j = try ex.gpa.create(InspectJob);
        j.* = .{ .ex = ex, .win = w.serial, .op = o.serial, .arena = .init(ex.gpa) };
        const a = j.arena.allocator();
        j.archive = a.dupe(u8, o.req.archive) catch return j.free();
        j.dest = a.dupe(u8, o.req.dest_dir) catch return j.free();
        if (ex.passwords.get(o.req.archive)) |p| j.password = a.dupe(u8, p) catch return j.free();
        jobs.submit(&j.job);
    }

    fn free(j: *InspectJob) void {
        j.arena.deinit();
        j.ex.gpa.destroy(j);
    }

    fn run(jb: *jobs.Job) void {
        const j: *InspectJob = @fieldParentPtr("job", jb);
        j.result = j.ex.archives.inspectExtractConflicts(j.arena.allocator(), j.archive, j.dest, j.password);
    }

    fn done(jb: *jobs.Job) void {
        const j: *InspectJob = @fieldParentPtr("job", jb);
        defer j.free();
        const w = j.ex.winBySerial(j.win) orelse return;
        const o = &(w.archive_op orelse return);
        if (o.serial != j.op) return;
        const list = j.result catch |e| {
            if (passwordKind(e)) |k| return onPasswordError(w, o, k);
            tasks.toastArchiveErr(w, e, o.req.name);
            return dropOp(w);
        };
        if (list.len == 0) {
            tasks.startExtract(w, o.req, &.{}, .overwrite);
            return dropOp(w);
        }
        o.conflicts = cloneConflicts(o.arena.allocator(), list) catch return dropOp(w);
        askNextConflict(w, o);
    }
};

fn cloneConflicts(a: Allocator, list: []const fs.types.ExtractConflictItem) ![]fs.types.ExtractConflictItem {
    const out = try a.alloc(fs.types.ExtractConflictItem, list.len);
    for (list, out) |c, *o| o.* = .{ .relative_path = try a.dupe(u8, c.relative_path), .source = try app.strings.cloneEntry(a, c.source), .existing = try app.strings.cloneEntry(a, c.existing) };
    return out;
}

/// `extractArchiveEntries` on a worker (extract selected, open inner).
const EntriesJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    ex: *Explorer,
    win: u32,
    op: u32,
    arena: std.heap.ArenaAllocator,
    archive: []const u8 = "",
    dest: []const u8 = "",
    inner: []const []const u8 = &.{},
    password: ?[]const u8 = null,
    policy: fs.ConflictPolicy,
    result: anyerror![]const []const u8 = error.Cancelled,

    fn start(w: *Win, o: *Op) !void {
        const ex = w.ex;
        o.waiting = .job;
        const j = try ex.gpa.create(EntriesJob);
        j.* = .{ .ex = ex, .win = w.serial, .op = o.serial, .arena = .init(ex.gpa), .policy = if (o.kind == .open_inner) .overwrite else .keep_both };
        errdefer j.free();
        const a = j.arena.allocator();
        j.archive = try a.dupe(u8, o.req.archive);
        j.dest = try a.dupe(u8, o.req.dest_dir);
        j.inner = try app.strings.dupeList(a, o.inner);
        if (ex.passwords.get(o.req.archive)) |p| j.password = try a.dupe(u8, p);
        ex.transfers.beginTask();
        jobs.submit(&j.job);
    }

    fn free(j: *EntriesJob) void {
        j.arena.deinit();
        j.ex.gpa.destroy(j);
    }

    fn run(jb: *jobs.Job) void {
        const j: *EntriesJob = @fieldParentPtr("job", jb);
        Io.Dir.cwd().createDirPath(j.ex.io, j.dest) catch {};
        j.result = j.ex.archives.extractArchiveEntries(j.arena.allocator(), j.archive, j.inner, j.dest, j.policy, j.password);
    }

    fn done(jb: *jobs.Job) void {
        const j: *EntriesJob = @fieldParentPtr("job", jb);
        defer j.free();
        const ex = j.ex;
        const failed = if (j.result) |_| false else |e| passwordKind(e) == null;
        ex.transfers.endTask(failed, ex.now());
        const w = ex.winBySerial(j.win) orelse return;
        const o = &(w.archive_op orelse return);
        if (o.serial != j.op) return;
        const written = j.result catch |e| {
            if (passwordKind(e)) |k| return onPasswordError(w, o, k);
            tasks.toastArchiveErr(w, e, o.req.name);
            return dropOp(w);
        };
        defer dropOp(w);
        if (o.kind == .open_inner) {
            if (written.len > 0 and !ex.openPath(written[0])) tasks.toastArchiveErr(w, error.OpenFailed, app.paths.folderTitle(written[0]));
            return;
        }
        ex.sizes.invalidateDir(o.req.dest_dir);
        ex.git.invalidate(o.req.dest_dir);
        ex.refreshAll();
        const gpa = ex.gpa;
        const dest = app.paths.folderTitle(o.req.dest_dir);
        const msg = (if (written.len == 1)
            L.actions.alloc(gpa, .extractedNamedTo, .{ .name = app.paths.folderTitle(written[0]), .dest = dest })
        else
            L.actions.alloc(gpa, .extractedManyTo, .{ .count = j.arena.allocator().print("{d}", .{written.len}) catch "", .dest = dest })) catch return;
        defer gpa.free(msg);
        toast(w, msg, .success);
    }
};

const Io = std.Io;

/// Window closing: its operation goes.
pub fn deinitWin(w: *Win) void {
    dropOp(w);
}
