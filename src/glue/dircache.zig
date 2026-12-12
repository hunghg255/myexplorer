//! Listings of folders other than a pane's own (the Miller view's ancestor
//! columns), loaded by jobs into a cache the pane's view state owns.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const jobs = @import("../core/jobs.zig");
const PaneUi = @import("../ui/shell/state.zig").PaneUi;
const Win = @import("window.zig").Win;
const Explorer = @import("explorer.zig").Explorer;

const Job = struct {
    job: jobs.Job = .{ .run = run, .done = done },
    ex: *Explorer,
    serial: u32,
    pane: u1,
    dir: []u8,
    show_hidden: bool,
    result: anyerror!fs.Listing = error.Cancelled,

    fn run(j: *jobs.Job) void {
        const s: *Job = @fieldParentPtr("job", j);
        s.result = s.ex.backend.listDir(s.ex.gpa, s.dir, s.show_hidden);
        if (s.result) |l| app.ordering.sort(l.entries, .{}) else |_| {}
    }

    fn done(j: *jobs.Job) void {
        const s: *Job = @fieldParentPtr("job", j);
        const ex = s.ex;
        defer {
            ex.gpa.free(s.dir);
            ex.gpa.destroy(s);
        }
        // A folder that cannot be listed shows as empty.
        var listing: fs.Listing = s.result catch empty: {
            var arena: std.heap.ArenaAllocator = .init(ex.gpa);
            const p = arena.allocator().dupe(u8, s.dir) catch "";
            break :empty .{ .arena = arena, .path = p, .entries = &.{} };
        };
        const w = ex.winBySerial(s.serial) orelse return listing.deinit();
        const p = &w.view.panes[s.pane];
        const kv = p.miller_pending.fetchRemove(s.dir) orelse return listing.deinit();
        const gop = p.miller_cache.getOrPut(p.gpa, kv.key) catch {
            p.gpa.free(kv.key);
            return listing.deinit();
        };
        if (gop.found_existing) {
            p.gpa.free(kv.key);
            gop.value_ptr.deinit();
        }
        gop.value_ptr.* = listing;
        ex.redraw();
    }
};

/// The listing of `dir` for pane `pane`'s view: null until loaded.
pub fn get(w: *Win, pane: u1, dir: []const u8) ?*const fs.Listing {
    const p: *PaneUi = &w.view.panes[pane];
    if (p.miller_cache.getPtr(dir)) |l| return l;
    if (p.miller_pending.contains(dir)) return null;
    const ex = w.ex;
    const key = p.gpa.dupe(u8, dir) catch return null;
    p.miller_pending.put(p.gpa, key, {}) catch {
        p.gpa.free(key);
        return null;
    };
    const j = ex.gpa.create(Job) catch return null;
    const d = ex.gpa.dupe(u8, dir) catch {
        ex.gpa.destroy(j);
        return null;
    };
    j.* = .{ .ex = ex, .serial = w.serial, .pane = pane, .dir = d, .show_hidden = ex.prefs.show_hidden };
    jobs.submit(&j.job);
    return p.miller_cache.getPtr(dir);
}
