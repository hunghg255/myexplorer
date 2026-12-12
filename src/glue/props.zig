//! The Properties dialog's data (VeloFiles' PropertiesDialog): the
//! entry's metadata with recursive folder totals (core/fs
//! inspectProperties) and, on demand, a file's SHA-256, both on workers.
//! A window has one at a time; closing it orphans running jobs, which
//! then free themselves.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const jobs = @import("../core/jobs.zig");
const explorer_mod = @import("explorer.zig");
const Explorer = explorer_mod.Explorer;
const Win = explorer_mod.Win;
const Allocator = std.mem.Allocator;

pub const Props = struct {
    gpa: Allocator,
    path: []u8,
    /// Set once the stats job answered (strings in `arena`).
    info: ?fs.EntryProperties = null,
    arena: std.heap.ArenaAllocator,
    failed: ?[]const u8 = null,
    loading: bool = true,
    sha: ?fs.Sha256Hex = null,
    hashing: bool = false,
    sha_error: ?[]const u8 = null,
    /// Jobs still holding this (it is freed by the last one, or by `close`).
    jobs_live: u32 = 0,
    closed: bool = false,

    fn release(p: *Props) void {
        if (p.jobs_live > 0 or !p.closed) return;
        p.arena.deinit();
        p.gpa.free(p.path);
        p.gpa.destroy(p);
    }
};

/// Opens the Properties of `e` in `w` (the stats load at once).
pub fn open(w: *Win, e: fs.FileEntry) void {
    if (app.paths.isArchiveView(e.path) or app.paths.isNonDirectoryPath(e.path)) return;
    close(w);
    const gpa = w.ex.gpa;
    const p = gpa.create(Props) catch return;
    p.* = .{ .gpa = gpa, .path = gpa.dupe(u8, e.path) catch return gpa.destroy(p), .arena = .init(gpa) };
    w.props = p;
    w.ui.openProperties(e) catch {};
    StatJob.start(w.ex, p);
    w.ex.redraw();
}

/// Opens the Properties of the primary selection, else of the folder.
pub fn openSelection(w: *Win) void {
    if (w.tabs.primarySelectedEntry()) |e| return open(w, e);
    const cur = w.tabs.currentPath();
    if (app.paths.isNonDirectoryPath(cur)) return;
    open(w, .{ .name = app.paths.folderTitle(cur), .path = cur, .is_dir = true, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = "", .kind = .folder });
}

pub fn close(w: *Win) void {
    if (w.props) |p| {
        p.closed = true;
        w.props = null;
        p.release();
    }
    if (w.ui.properties != null) w.ui.closeProperties();
}

/// The "Calculate SHA-256" button.
pub fn computeSha(w: *Win) void {
    const p = w.props orelse return;
    if (p.hashing or p.sha != null) return;
    if (p.info) |i| if (i.is_dir) return;
    p.hashing = true;
    p.sha_error = null;
    ShaJob.start(w.ex, p);
}

/// "More…": the system's own properties sheet, when the platform has one.
pub fn openSystem(w: *Win) bool {
    const p = w.props orelse return false;
    if (w.ex.hooks.show_system_properties) |f| return f(w.ex.hooks.ctx, p.path);
    return false;
}

const StatJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    p: *Props,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    path: []const u8 = "",
    result: anyerror!fs.EntryProperties = error.Cancelled,

    fn start(ex: *Explorer, p: *Props) void {
        const j = ex.gpa.create(StatJob) catch return fail(p);
        j.* = .{ .p = p, .io = ex.io, .arena = .init(ex.gpa) };
        j.path = j.arena.allocator().dupe(u8, p.path) catch {
            j.arena.deinit();
            ex.gpa.destroy(j);
            return fail(p);
        };
        p.jobs_live += 1;
        jobs.submit(&j.job);
    }

    fn fail(p: *Props) void {
        p.loading = false;
        p.failed = "OutOfMemory";
    }

    fn run(jb: *jobs.Job) void {
        const j: *StatJob = @fieldParentPtr("job", jb);
        j.result = fs.inspectProperties(j.arena.allocator(), j.io, j.path);
    }

    fn done(jb: *jobs.Job) void {
        const j: *StatJob = @fieldParentPtr("job", jb);
        const p = j.p;
        const gpa = p.gpa;
        defer {
            j.arena.deinit();
            gpa.destroy(j);
            p.jobs_live -= 1;
            p.release();
        }
        if (p.closed) return;
        p.loading = false;
        const info = j.result catch |e| {
            p.failed = fs.message(e);
            return;
        };
        p.info = cloneProps(p.arena.allocator(), info) catch null;
    }
};

fn cloneProps(a: Allocator, i: fs.EntryProperties) !fs.EntryProperties {
    var o = i;
    o.name = try a.dupe(u8, i.name);
    o.path = try a.dupe(u8, i.path);
    o.parent_path = try a.dupe(u8, i.parent_path);
    return o;
}

const ShaJob = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    p: *Props,
    io: std.Io,
    path: []u8,
    result: anyerror!fs.Sha256Hex = error.Cancelled,

    fn start(ex: *Explorer, p: *Props) void {
        const j = ex.gpa.create(ShaJob) catch return;
        j.* = .{ .p = p, .io = ex.io, .path = ex.gpa.dupe(u8, p.path) catch return ex.gpa.destroy(j) };
        p.jobs_live += 1;
        jobs.submit(&j.job);
    }

    fn run(jb: *jobs.Job) void {
        const j: *ShaJob = @fieldParentPtr("job", jb);
        j.result = fs.computeSha256(j.io, j.path);
    }

    fn done(jb: *jobs.Job) void {
        const j: *ShaJob = @fieldParentPtr("job", jb);
        const p = j.p;
        const gpa = p.gpa;
        defer {
            gpa.free(j.path);
            gpa.destroy(j);
            p.jobs_live -= 1;
            p.release();
        }
        if (p.closed) return;
        p.hashing = false;
        p.sha = j.result catch |e| {
            p.sha_error = fs.message(e);
            return;
        };
    }
};
