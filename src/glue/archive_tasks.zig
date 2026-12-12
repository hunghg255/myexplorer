//! Compress and extract jobs (core/archive), shown in the transfer banner
//! and polled by the tick (VeloFiles' compressEntries / the job half of
//! extractArchiveEntry). A finished extract that wanted a password asks
//! for it and starts over (archive_ops.zig).
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const archive = @import("../core/archive/archive.zig");
const L = @import("../i18n/i18n.zig").L;
const explorer_mod = @import("explorer.zig");
const Explorer = explorer_mod.Explorer;
const Win = explorer_mod.Win;
const Allocator = std.mem.Allocator;
const PaneId = app.pane.PaneId;

pub const Kind = enum { compress, extract };

/// What an extract was asked to do (kept to start it over after a password).
pub const ExtractRequest = struct {
    archive: []const u8,
    name: []const u8,
    dest_dir: []const u8,
    into_subfolder: bool,
    /// Navigate to the result when done.
    show: bool = false,
    /// The destination was chosen (toast names the folder).
    custom_dest: bool = false,
    pane: PaneId = .left,
};

pub const Task = struct {
    id: archive.JobId,
    kind: Kind,
    win_serial: u32,
    pane: PaneId,
    key: [32]u8 = undefined,
    key_len: usize = 0,
    /// Owns every string below.
    arena: std.heap.ArenaAllocator,
    dest_dir: []const u8,
    label: []const u8,
    req: ?ExtractRequest = null,

    pub fn taskKey(t: *const Task) []const u8 {
        return t.key[0..t.key_len];
    }
};

pub fn deinitTasks(ex: *Explorer) void {
    for (ex.archive_tasks.items) |*t| {
        ex.archives.cancel(t.id);
        ex.archives.release(t.id);
        t.arena.deinit();
    }
    ex.archive_tasks.deinit(ex.gpa);
}

pub fn formatLabel(f: fs.types.ArchiveFormat) []const u8 {
    return switch (f) {
        .zip => "ZIP",
        .seven_z => "7z",
        .tar => "TAR",
        .tar_gz => "TAR.GZ",
        .tar_xz => "TAR.XZ",
    };
}

fn add(ex: *Explorer, w: *Win, id: archive.JobId, kind: Kind, pane: PaneId, dest: []const u8, label: []const u8, req: ?ExtractRequest) !void {
    var t: Task = .{ .id = id, .kind = kind, .win_serial = w.serial, .pane = pane, .arena = .init(ex.gpa), .dest_dir = "", .label = "" };
    errdefer t.arena.deinit();
    const a = t.arena.allocator();
    t.dest_dir = try a.dupe(u8, dest);
    t.label = try a.dupe(u8, label);
    if (req) |r| t.req = .{
        .archive = try a.dupe(u8, r.archive),
        .name = try a.dupe(u8, r.name),
        .dest_dir = try a.dupe(u8, r.dest_dir),
        .into_subfolder = r.into_subfolder,
        .show = r.show,
        .custom_dest = r.custom_dest,
        .pane = r.pane,
    };
    t.key_len = (std.fmt.bufPrint(&t.key, "archive:{d}", .{id}) catch unreachable).len;
    try ex.archive_tasks.append(ex.gpa, t);
    ex.transfers.beginTask();
    ex.transfers.upsert(.{ .task_key = t.taskKey(), .window_id = w.id, .job_id = id, .kind = if (kind == .compress) .compress else .extract, .dest_dir = dest, .target_label = label }) catch {};
    ex.ensureTick();
}

/// Compresses `sources` into `dest_dir` (name without extension; null = derived).
pub fn startCompress(w: *Win, sources: []const []const u8, dest_dir: []const u8, format: fs.types.ArchiveFormat, name: ?[]const u8, password: ?[]const u8, pane: PaneId) void {
    const ex = w.ex;
    if (sources.len == 0) return;
    if (w.ui.conflict != null) return ex.toast(w, L.actions.text(.finishConflictFirst), .warning);
    const pw = if (password) |p| (if (p.len > 0) p else null) else null;
    const id = ex.archives.startCompress(sources, dest_dir, name, format, pw, .{}) catch |e| return toastArchiveErr(w, e, app.paths.folderTitle(dest_dir));
    add(ex, w, id, .compress, pane, dest_dir, formatLabel(format), null) catch {
        ex.archives.cancel(id);
        ex.archives.release(id);
    };
}

/// Starts the whole-archive extraction of `r` with the conflict answers.
pub fn startExtract(w: *Win, r: ExtractRequest, rules: []const fs.types.ExtractConflictRule, default_policy: fs.ConflictPolicy) void {
    const ex = w.ex;
    const pw = ex.passwords.get(r.archive);
    const id = (if (r.into_subfolder)
        ex.archives.startExtract(r.archive, r.dest_dir, true, pw, .{})
    else
        ex.archives.startExtractWithConflicts(r.archive, r.dest_dir, false, rules, default_policy, pw, .{})) catch |e| return toastArchiveErr(w, e, r.name);
    add(ex, w, id, .extract, r.pane, r.dest_dir, r.name, r) catch {
        ex.archives.cancel(id);
        ex.archives.release(id);
    };
}

pub fn toastArchiveErr(w: *Win, err: anyerror, subject: []const u8) void {
    const msg = archive.describe(w.ex.gpa, err, subject) catch return;
    defer w.ex.gpa.free(msg);
    w.ex.toast(w, msg, .@"error");
}

pub fn cancel(ex: *Explorer, id: archive.JobId) void {
    ex.archives.cancel(id);
}

pub fn busy(ex: *const Explorer) bool {
    return ex.archive_tasks.items.len > 0;
}

/// The tick: progress into the banner, finished jobs reported.
pub fn poll(ex: *Explorer) bool {
    var changed = false;
    var i: usize = 0;
    while (i < ex.archive_tasks.items.len) {
        var arena: std.heap.ArenaAllocator = .init(ex.gpa);
        defer arena.deinit();
        const t = &ex.archive_tasks.items[i];
        const snap = ex.archives.poll(t.id, arena.allocator()) catch null;
        if (snap) |s| if (s.state == .running or s.state == .paused) {
            const w = ex.winBySerial(t.win_serial);
            const cancelling = if (ex.transfers.get(t.taskKey())) |a| a.cancelling else false;
            ex.transfers.upsert(.{
                .task_key = t.taskKey(),
                .window_id = if (w) |x| x.id else "",
                .job_id = t.id,
                .kind = if (t.kind == .compress) .compress else .extract,
                .dest_dir = t.dest_dir,
                .target_label = t.label,
                .total_bytes = s.total_bytes,
                .transferred_bytes = s.processed_bytes,
                .total_items = s.total_items,
                .processed_items = s.processed_items,
                .current_name = s.current_name,
                .cancelling = cancelling,
            }) catch {};
            changed = true;
            i += 1;
            continue;
        };
        var done = ex.archive_tasks.orderedRemove(i);
        defer done.arena.deinit();
        ex.archives.release(done.id);
        ex.transfers.remove(done.taskKey());
        finish(ex, &done, snap);
        changed = true;
    }
    return changed;
}

fn finish(ex: *Explorer, t: *Task, snap: ?fs.types.ArchiveProgress) void {
    const gpa = ex.gpa;
    const w = ex.winBySerial(t.win_serial);
    const state: fs.JobState = if (snap) |s| s.state else .cancelled;
    const err_msg: ?[]const u8 = if (snap) |s| s.error_message else null;
    const pw_kind: ?app.archive_passwords.ErrorKind = if (err_msg) |m| app.archive_passwords.classify(m) else null;
    ex.transfers.endTask(state == .failed and pw_kind == null, ex.now());
    const win = w orelse return;
    const compress = t.kind == .compress;
    switch (state) {
        .cancelled, .running, .paused => return ex.toast(win, (if (compress) L.actions.text(.compressionCancelled) else L.actions.text(.extractionCancelled)), .info),
        .failed => {
            if (pw_kind) |k| if (t.req) |r| {
                // A password error: ask again and start over.
                if (k == .invalid) ex.passwords.clear(r.archive);
                @import("archive_ops.zig").retryExtract(win, r, k == .invalid);
                return;
            };
            return ex.toast(win, err_msg orelse (if (compress) L.actions.text(.compressionFailed) else L.actions.text(.extractionFailed)), .@"error");
        },
        .done => {},
    }
    const out = if (snap) |s| s.output_path else null;
    ex.sizes.invalidateDir(t.dest_dir);
    if (out) |o| if (app.paths.parentDir(o)) |p| ex.sizes.invalidateDir(p);
    ex.git.invalidate(t.dest_dir);
    ex.refreshAll();
    const tabs = &win.tabs;
    if (compress) {
        if (out) |o| tabs.selectOnly(o, t.pane) catch {};
        const msg = (if (out) |o|
            L.actions.alloc(gpa, .createdNamed, .{ .name = app.paths.folderTitle(o) })
        else
            L.actions.alloc(gpa, .createdArchive, .{ .format = t.label })) catch return;
        defer gpa.free(msg);
        return ex.toast(win, msg, .success);
    }
    const r = t.req orelse return;
    const out_dir = out orelse t.dest_dir;
    if (r.show) {
        tabs.navigate(out_dir, r.pane, .{}) catch {};
    } else if (r.into_subfolder) tabs.selectOnly(out_dir, r.pane) catch {};
    const msg = (if (r.into_subfolder or r.custom_dest)
        L.actions.alloc(gpa, .extractedTo, .{ .folder = app.paths.folderTitle(out_dir) })
    else
        L.actions.alloc(gpa, .extractedHere, .{ .name = r.name })) catch return;
    defer gpa.free(msg);
    ex.toast(win, msg, .success);
}
