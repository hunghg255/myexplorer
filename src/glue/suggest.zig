//! Address bar autocomplete: lists the folder being typed on a worker and
//! keeps the listing in the window's view state until another is asked.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const jobs = @import("../core/jobs.zig");
const Win = @import("window.zig").Win;
const Explorer = @import("explorer.zig").Explorer;

const Job = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    ex: *Explorer,
    serial: u32,
    dir: []u8,
    show_hidden: bool,
    result: anyerror!fs.Listing = error.Cancelled,

    fn run(j: *jobs.Job) void {
        const s: *Job = @fieldParentPtr("job", j);
        s.result = s.ex.backend.listDir(s.ex.gpa, s.dir, s.show_hidden);
    }

    fn done(j: *jobs.Job) void {
        const s: *Job = @fieldParentPtr("job", j);
        const ex = s.ex;
        defer {
            ex.gpa.free(s.dir);
            ex.gpa.destroy(s);
        }
        var listing: ?fs.Listing = s.result catch null;
        const w = ex.winBySerial(s.serial) orelse {
            if (listing) |*l| l.deinit();
            return;
        };
        const v = &w.view;
        if (!std.mem.eql(u8, v.suggest_dir, s.dir)) {
            if (listing) |*l| l.deinit();
            return;
        }
        v.suggest_loading = false;
        if (v.suggest_listing) |*old| old.deinit();
        v.suggest_listing = listing;
        ex.redraw();
    }
};

/// The listing of `dir` for suggestions: null until loaded (a job is started).
pub fn listingFor(w: *Win, dir: []const u8) ?*const fs.Listing {
    const v = &w.view;
    if (std.mem.eql(u8, v.suggest_dir, dir)) {
        if (v.suggest_listing) |*l| return l;
        return null;
    }
    const ex = w.ex;
    const copy = ex.gpa.dupe(u8, dir) catch return null;
    ex.gpa.free(v.suggest_dir);
    v.suggest_dir = copy;
    if (v.suggest_listing) |*l| l.deinit();
    v.suggest_listing = null;
    v.suggest_loading = true;
    const j = ex.gpa.create(Job) catch return null;
    const d = ex.gpa.dupe(u8, dir) catch {
        ex.gpa.destroy(j);
        return null;
    };
    j.* = .{ .ex = ex, .serial = w.serial, .dir = d, .show_hidden = ex.prefs.show_hidden };
    jobs.submit(&j.job);
    if (v.suggest_listing) |*l| return l;
    return null;
}

/// Suggestions for the draft `raw`, in `a` (borrowed strings).
pub fn suggestions(w: *Win, a: std.mem.Allocator, raw: []const u8) []const app.autocomplete.Suggestion {
    const d = app.autocomplete.parseDraft(a, raw) catch return &.{};
    switch (d) {
        .drives => |prefix| {
            const ds = a.alloc(app.autocomplete.Drive, w.ex.shared.drives.len) catch return &.{};
            for (w.ex.shared.drives, ds) |x, *o| o.* = .{ .path = x.path, .label = x.label };
            return app.autocomplete.filterDrivesAndRecent(a, ds, w.tabs.recent.items, prefix, 10) catch &.{};
        },
        .dir => |x| {
            const l = listingFor(w, x.dir) orelse return &.{};
            return app.autocomplete.filterDirs(a, l.entries, x.prefix, 10) catch &.{};
        },
    }
}
