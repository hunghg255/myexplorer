//! Delete to the Recycle Bin (VeloFiles' actionsDelete.ts): Delete moves
//! the selection to the bin at once, as a job polled by the tick and shown
//! in the transfer banner; when the bin refuses (`RECYCLE_TOO_LARGE:` /
//! `RECYCLE_UNAVAILABLE:`) the window asks whether to delete permanently.
//! Shift+Delete stays the confirmed permanent delete (actions.zig).
const std = @import("std");
const app = @import("../app/app.zig");
const L = @import("../i18n/i18n.zig").L;
const window = @import("window.zig");
const actions = @import("actions.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = window.Win;
const Allocator = std.mem.Allocator;

/// A recycle job and the window that started it.
pub const Slot = struct {
    id: u32,
    win_serial: u32,
    paths: [][]const u8,
    key: [32]u8 = undefined,
    key_len: usize = 0,

    fn keyText(s: *const Slot) []const u8 {
        return s.key[0..s.key_len];
    }
};

/// Why the bin refused, as VeloFiles' parseRecycleFallbackError.
pub const Fallback = union(enum) {
    too_large: u64,
    unavailable,
};

/// The alert offering a permanent delete after the bin refused.
pub const FallbackPrompt = struct {
    reason: Fallback,
    paths: [][]const u8,

    pub fn deinit(p: *FallbackPrompt, gpa: Allocator) void {
        app.strings.freeSlices(gpa, p.paths);
    }
};

pub fn parseFallback(msg: []const u8) ?Fallback {
    if (std.mem.indexOf(u8, msg, "RECYCLE_TOO_LARGE:")) |i| {
        const rest = msg[i + "RECYCLE_TOO_LARGE:".len ..];
        var n: usize = 0;
        while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
        return .{ .too_large = std.fmt.parseInt(u64, rest[0..n], 10) catch 0 };
    }
    if (std.mem.indexOf(u8, msg, "RECYCLE_UNAVAILABLE:") != null) return .unavailable;
    return null;
}

fn dupePaths(gpa: Allocator, list: []const []const u8) ![][]const u8 {
    const out = try gpa.alloc([]const u8, list.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |p| gpa.free(p);
        gpa.free(out);
    }
    for (list) |p| {
        out[n] = try gpa.dupe(u8, p);
        n += 1;
    }
    return out;
}

/// Delete (`permanent` false) or Shift+Delete on the selection.
pub fn deleteSelection(w: *Win, permanent: bool) void {
    if (permanent) return actions.requestDelete(w);
    const cur = w.tabs.currentPath();
    if (app.paths.isNonDirectoryPath(cur) and !app.paths.isTagView(cur)) return;
    var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
    defer arena.deinit();
    const sel = w.selectedPaths(arena.allocator()) catch return;
    trashPaths(w, sel);
}

/// Moves `paths` to the Recycle Bin (archive items are refused).
pub fn trashPaths(w: *Win, paths: []const []const u8) void {
    const ex = w.ex;
    if (paths.len == 0) return;
    for (paths) |p| if (app.paths.isArchiveView(p)) return;
    const owned = dupePaths(ex.gpa, paths) catch return;
    ex.git.unwatchUnder(owned);
    const id = ex.os.startTrash(ex.os.ctx, ex.io, owned) catch |e| {
        app.strings.freeSlices(ex.gpa, owned);
        const msg = @import("../core/fs/fs.zig").describe(ex.gpa, e, "") catch return;
        defer ex.gpa.free(msg);
        return ex.toast(w, msg, .@"error");
    };
    var slot: Slot = .{ .id = id, .win_serial = w.serial, .paths = owned };
    slot.key_len = (std.fmt.bufPrint(&slot.key, "trash:{d}", .{id}) catch unreachable).len;
    ex.trash_jobs.append(ex.gpa, slot) catch {
        ex.os.releaseTrash(ex.os.ctx, id);
        app.strings.freeSlices(ex.gpa, owned);
        return;
    };
    ex.transfers.beginTask();
    ex.ensureTick();
    ex.tick();
}

/// The tick: progress of the running recycle jobs, the end of the others.
pub fn poll(ex: *Explorer) bool {
    var changed = false;
    var i: usize = 0;
    while (i < ex.trash_jobs.items.len) {
        const s = &ex.trash_jobs.items[i];
        var arena: std.heap.ArenaAllocator = .init(ex.gpa);
        defer arena.deinit();
        const snap = ex.os.pollTrash(ex.os.ctx, arena.allocator(), s.id) catch null;
        if (snap) |p| if (p.state == .running) {
            ex.transfers.upsert(.{
                .task_key = s.keyText(),
                .window_id = if (ex.winBySerial(s.win_serial)) |w| w.id else "",
                .job_id = s.id,
                .kind = .trash,
                .dest_dir = "",
                .total_bytes = p.total_bytes,
                .transferred_bytes = p.processed_bytes,
                .total_items = p.total_items,
                .processed_items = p.processed_items,
                .current_name = p.current_name,
            }) catch {};
            changed = true;
            i += 1;
            continue;
        };
        var done = ex.trash_jobs.orderedRemove(i);
        ex.os.releaseTrash(ex.os.ctx, done.id);
        ex.transfers.remove(done.keyText());
        finished(ex, &done, snap);
        changed = true;
    }
    return changed;
}

fn finished(ex: *Explorer, s: *Slot, snap: ?@import("os.zig").TrashProgress) void {
    const gpa = ex.gpa;
    var keep_paths = false;
    defer if (!keep_paths) app.strings.freeSlices(gpa, s.paths);
    const failed = if (snap) |p| p.state == .@"error" else false;
    ex.transfers.endTask(failed, ex.now());
    afterRemoval(ex, s.paths);
    const w = ex.winBySerial(s.win_serial) orelse return;
    const p = snap orelse return ex.toast(w, L.actions.text(.trashCancelled), .info);
    switch (p.state) {
        .running => {},
        .cancelled => ex.toast(w, L.actions.text(.trashCancelled), .info),
        .done => {
            var nb: [24]u8 = undefined;
            const n = s.paths.len;
            const msg = (if (n == 1) gpa.dupe(u8, L.actions.text(.trashedOne)) else L.actions.alloc(gpa, .trashedMany, .{ .count = std.fmt.bufPrint(&nb, "{d}", .{n}) catch "" })) catch return;
            defer gpa.free(msg);
            ex.toast(w, msg, .success);
        },
        .@"error" => {
            const msg = p.@"error" orelse "";
            if (parseFallback(msg)) |reason| {
                if (w.recycle_fallback) |*old| old.deinit(gpa);
                w.recycle_fallback = .{ .reason = reason, .paths = s.paths };
                keep_paths = true;
                ex.redraw();
                return;
            }
            ex.toast(w, msg, .@"error");
        },
    }
}

/// After a delete or recycle: sizes and git of the parents, selections,
/// drives, every window's listing and the Recycle Bin view.
pub fn afterRemoval(ex: *Explorer, paths: []const []const u8) void {
    for (paths) |p| if (app.paths.parentDir(p)) |parent| {
        ex.sizes.invalidateDir(parent);
        ex.git.invalidate(parent);
    };
    for (ex.wins.items) |o| o.tabs.removePathsFromSelection(paths) catch {};
    ex.shared.bumpTrash();
    ex.shared.last_drives_refresh_ms = 0;
    ex.refreshDrives();
    ex.refreshAll();
}

/// The alert's answer: delete permanently (no second confirm), or not.
pub fn answerFallback(w: *Win, delete: bool) void {
    var prompt = w.recycle_fallback orelse return;
    w.recycle_fallback = null;
    if (!delete) {
        prompt.deinit(w.ex.gpa);
        w.ex.redraw();
        return;
    }
    const names = w.ex.gpa.dupe(u8, "") catch {
        prompt.deinit(w.ex.gpa);
        return;
    };
    w.clearConfirm();
    w.confirm = .{ .paths = prompt.paths, .names = names };
    actions.confirmDelete(w);
}

/// The alert's title and text.
pub fn fallbackText(c: anytype, p: *const FallbackPrompt) struct { title: []const u8, desc: []const u8 } {
    const one = p.paths.len == 1;
    const name = if (one) app.paths.folderTitle(p.paths[0]) else "";
    const count = c.print("{d}", .{p.paths.len});
    switch (p.reason) {
        .too_large => |limit| {
            const title = L.actions.text(.recycleTooLargeTitle);
            if (limit > 0) {
                var b: [32]u8 = undefined;
                const lim = app.format.bytes(&b, limit);
                return .{ .title = title, .desc = if (one) L.actions.t(c, .recycleTooLargeOneDesc, .{ .name = name, .limit = lim }) else L.actions.t(c, .recycleTooLargeManyDesc, .{ .count = count, .limit = lim }) };
            }
            return .{ .title = title, .desc = if (one) L.actions.t(c, .recycleTooLargeUnknownOneDesc, .{ .name = name }) else L.actions.t(c, .recycleTooLargeUnknownManyDesc, .{ .count = count }) };
        },
        .unavailable => return .{ .title = L.actions.text(.recycleUnavailableTitle), .desc = if (one) L.actions.t(c, .recycleUnavailableOneDesc, .{ .name = name }) else L.actions.t(c, .recycleUnavailableManyDesc, .{ .count = count }) },
    }
}

/// Cancels and forgets every job (the explorer is going away).
pub fn deinit(ex: *Explorer) void {
    for (ex.trash_jobs.items) |s| {
        ex.os.cancelTrash(ex.os.ctx, s.id);
        ex.os.releaseTrash(ex.os.ctx, s.id);
        app.strings.freeSlices(ex.gpa, s.paths);
    }
    ex.trash_jobs.deinit(ex.gpa);
}

test "recycle fallback errors" {
    const t = std.testing;
    try t.expectEqual(@as(u64, 1024), parseFallback("RECYCLE_TOO_LARGE:1024").?.too_large);
    try t.expectEqual(@as(u64, 0), parseFallback("x RECYCLE_TOO_LARGE:").?.too_large);
    try t.expect(parseFallback("RECYCLE_UNAVAILABLE: D:\\").? == .unavailable);
    try t.expect(parseFallback("Access denied") == null);
}
