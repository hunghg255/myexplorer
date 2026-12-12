//! The app's tick: a one-shot timer (~40 ms) re-armed only while something
//! runs: transfers, deletes, folder sizes, toasts waiting to go, a session
//! save waiting for its debounce, or watched folders (Windows). Each tick
//! polls the jobs and applies what they finished: refresh every window,
//! drop cached sizes, history entries, selections, toasts.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("../app/app.zig");
const L = @import("../i18n/i18n.zig").L;
const explorer_mod = @import("explorer.zig");
const persistence = @import("persistence.zig");
const archive_tasks = @import("archive_tasks.zig");
const disktree_state = @import("disktree_state.zig");
const trash_ops = @import("trash_ops.zig");
const sys_icons = @import("sys_icons.zig");
const Explorer = explorer_mod.Explorer;
const Win = explorer_mod.Win;

pub const fast_ms = 40;
/// Watching folders alone: changes are picked up this often.
pub const watch_ms = 400;

fn busy(ex: *Explorer) ?u64 {
    if (ex.tasks.items.len > 0 or ex.deletes.items.len > 0 or ex.trash_jobs.items.len > 0 or ex.sizes.busy()) return fast_ms;
    if (archive_tasks.busy(ex) or ex.git.busy()) return fast_ms;
    if (disktree_state.busy(ex)) return 100;
    for (ex.wins.items) |w| {
        if (w.tabs.session_pending) return fast_ms;
        if (w.ui.toasts.nextDeadline() != null) return fast_ms;
        if (w.tabs.views[0].loading() or w.tabs.views[1].loading()) return 120;
    }
    const svc_ms: ?u64 = if (ex.services) |s| s.nextDelay(ex.now()) else null;
    if (svc_ms) |d| if (d <= watch_ms) return @max(d, 10);
    if (ex.wins.items.len > 0 and (builtin.os.tag == .windows or ex.git.watching())) return watch_ms;
    if (ex.idle_trim_at != null) return 1000;
    if (svc_ms) |d| return d;
    return null;
}

/// Arms the timer if something needs ticking and none is armed sooner.
pub fn ensureTick(ex: *Explorer) void {
    const ms = busy(ex) orelse return;
    const now = ex.now();
    const due = now + @as(i64, @intCast(ms));
    if (ex.timer_due) |d| if (d <= due and d > now - 1000) return;
    ex.timer_due = due;
    if (ex.hooks.arm_timer) |f| f(ex.hooks.ctx, ms);
}

/// The timer fired.
pub fn tick(ex: *Explorer) void {
    ex.timer_due = null;
    const now = ex.now();
    var changed = false;
    changed = pollTransfers(ex, now) or changed;
    changed = pollDeletes(ex) or changed;
    changed = trash_ops.poll(ex) or changed;
    if (ex.idle_trim_at) |at| if (now >= at) {
        ex.idle_trim_at = null;
        sys_icons.trimMemory(ex);
    };
    changed = archive_tasks.poll(ex) or changed;
    changed = disktree_state.tick(ex) or changed;
    changed = ex.git.poll() or changed;
    changed = ex.git.takeDirty() or changed;
    ex.git.syncWatch(ex);
    if (ex.sizes.busy()) changed = (ex.sizes.poll(ex.backend) catch false) or changed;
    for (ex.wins.items) |w| {
        if (w.ui.toasts.tick(now)) changed = true;
        if (w.tabs.is_primary and w.tabs.sessionSaveDue(now)) persistence.saveSession(ex, w);
    }
    changed = dirChanges(ex) or changed;
    if (ex.services) |s| changed = s.tick(now) or changed;
    persistence.save(ex);
    @import("taskbar.zig").apply(ex, now);
    if (changed) ex.redraw();
    ensureTick(ex);
}

fn pollTransfers(ex: *Explorer, now: i64) bool {
    var changed = false;
    var i: usize = 0;
    while (i < ex.tasks.items.len) {
        const slot = &ex.tasks.items[i];
        var fin = (slot.task.poll(ex.gpa, ex.backend, &ex.transfers, now) catch null) orelse {
            changed = true;
            i += 1;
            continue;
        };
        defer fin.deinit();
        const done = ex.tasks.orderedRemove(i);
        defer {
            ex.gpa.free(done.window_id);
            ex.gpa.free(done.dest);
        }
        const w = ex.winBySerial(done.win_serial);
        app.transfer_flow.applyFinished(&fin, &ex.history, &ex.tags, &ex.sizes, if (w) |x| &x.tabs else null) catch {};
        if (fin.kind == .move and fin.completed.len > 0) {
            ex.clipboard.afterCutPaste(fin.processed);
            ex.shelf.finishMove(fin.completed);
        }
        if (w) |x| notify(ex, x, &fin);
        if (fin.completed.len > 0) ex.refreshAll();
        changed = true;
    }
    return changed;
}

fn notify(ex: *Explorer, w: *Win, f: *const app.transfer_flow.Finished) void {
    var nb: [24]u8 = undefined;
    var nb2: [24]u8 = undefined;
    const gpa = ex.gpa;
    const copy = f.kind == .copy;
    const msg: ?[]u8 = switch (f.notice) {
        .none => null,
        .cancelled => gpa.dupe(u8, L.actions.text(.transferCancelled)) catch null,
        .partial_error => |e| if (copy)
            L.actions.alloc(gpa, .copiedPartialError, .{ .done = num(&nb, e.done), .total = num(&nb2, e.total), .@"error" = e.message }) catch null
        else
            L.actions.alloc(gpa, .movedPartialError, .{ .done = num(&nb, e.done), .total = num(&nb2, e.total), .@"error" = e.message }) catch null,
        .before_cancel => |n| if (n == 1)
            gpa.dupe(u8, (if (copy) L.actions.text(.copiedBeforeCancelOne) else L.actions.text(.movedBeforeCancelOne))) catch null
        else if (copy)
            L.actions.alloc(gpa, .copiedBeforeCancelMany, .{ .count = num(&nb, n) }) catch null
        else
            L.actions.alloc(gpa, .movedBeforeCancelMany, .{ .count = num(&nb, n) }) catch null,
        .skipped => |n| if (n == 1) gpa.dupe(u8, L.actions.text(.skippedOne)) catch null else L.actions.alloc(gpa, .skippedMany, .{ .count = num(&nb, n) }) catch null,
        .done => |d| doneText(gpa, copy, d.count, d.dest_name),
    };
    const m = msg orelse return;
    defer gpa.free(m);
    ex.toast(w, m, if (f.isError()) .@"error" else if (f.notice == .cancelled) .info else .success);
}

fn pollDeletes(ex: *Explorer) bool {
    var changed = false;
    var i: usize = 0;
    while (i < ex.deletes.items.len) {
        const d = &ex.deletes.items[i];
        var arena: std.heap.ArenaAllocator = .init(ex.gpa);
        defer arena.deinit();
        const snap = ex.backend.pollDelete(arena.allocator(), d.job) catch null;
        if (snap) |s| if (s.state == .running or s.state == .paused) {
            ex.transfers.upsert(.{
                .task_key = d.key[0..d.key_len],
                .window_id = if (ex.winBySerial(d.win_serial)) |w| w.id else "",
                .job_id = d.job,
                .kind = .delete,
                .dest_dir = "",
                .total_bytes = s.total_bytes,
                .transferred_bytes = s.deleted_bytes,
                .total_items = s.total_items,
                .processed_items = s.processed_items,
                .current_name = s.current_name,
            }) catch {};
            changed = true;
            i += 1;
            continue;
        };
        const done = ex.deletes.orderedRemove(i);
        defer app.strings.freeSlices(ex.gpa, done.paths);
        ex.backend.releaseDelete(done.job);
        ex.transfers.remove(done.key[0..done.key_len]);
        const failed = if (snap) |s| s.state == .failed else false;
        ex.transfers.endTask(failed, ex.now());
        for (ex.wins.items) |w| for (done.paths) |p| w.disktree.removed(ex, p);
        trash_ops.afterRemoval(ex, done.paths);
        ex.tags.clearTags(done.paths) catch {};
        if (ex.winBySerial(done.win_serial)) |w| {
            const gpa = ex.gpa;
            const msg = if (snap) |s| (if (s.error_message) |m|
                gpa.dupe(u8, m) catch null
            else
                deletedText(gpa, s.processed_items)) else null;
            if (msg) |m| {
                defer gpa.free(m);
                ex.toast(w, m, if (failed) .@"error" else .success);
            }
        }
        changed = true;
    }
    return changed;
}

fn dirChanges(ex: *Explorer) bool {
    const keys = ex.backend.takeDirChanges(ex.gpa) catch return false;
    defer {
        for (keys) |k| ex.gpa.free(k);
        ex.gpa.free(keys);
    }
    if (keys.len == 0) return false;
    var any = false;
    for (ex.wins.items) |w| for (w.shownPanes()) |id| {
        const path = w.tabs.paneState(id).path;
        const key = app.paths.pathKey(ex.gpa, path) catch continue;
        defer ex.gpa.free(key);
        for (keys) |k| if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, k, "\\/"), std.mem.trimEnd(u8, key, "\\/"))) {
            w.tabs.bumpRefreshTick(id);
            ex.sizes.invalidateDir(path);
            ex.git.invalidate(path);
            any = true;
        };
    };
    return any;
}

fn doneText(gpa: std.mem.Allocator, copy: bool, count: usize, dest: []const u8) ?[]u8 {
    var nb: [24]u8 = undefined;
    if (count == 1) return if (copy)
        L.actions.alloc(gpa, .copiedToOne, .{ .dest = dest, .suffix = "" }) catch null
    else
        L.actions.alloc(gpa, .movedToOne, .{ .dest = dest, .suffix = "" }) catch null;
    return if (copy)
        L.actions.alloc(gpa, .copiedToMany, .{ .count = num(&nb, count), .dest = dest, .suffix = "" }) catch null
    else
        L.actions.alloc(gpa, .movedToMany, .{ .count = num(&nb, count), .dest = dest, .suffix = "" }) catch null;
}

fn deletedText(gpa: std.mem.Allocator, n: u64) ?[]u8 {
    var nb: [24]u8 = undefined;
    if (n == 1) return gpa.dupe(u8, L.actions.text(.deletedPermOne)) catch null;
    return L.actions.alloc(gpa, .deletedPermMany, .{ .count = num(&nb, n) }) catch null;
}

/// A number as i18n arguments take it (text), in `buf`.
fn num(buf: *[24]u8, v: anytype) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "";
}
