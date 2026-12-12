//! One copy/move (VeloFiles `transferEntries`): `Planner` resolves name
//! conflicts with the user before any I/O, `Task` polls the backend job and
//! keeps the banner up to date, `Finished` says what happened (undo pairs,
//! the toast to show) and `applyFinished` updates history, tags, sizes and
//! selection.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const backend_mod = @import("backend.zig");
const ui_state = @import("ui_state.zig");
const transfers = @import("transfers.zig");
const history = @import("history.zig");
const tags_mod = @import("tags.zig");
const folder_sizes = @import("folder_sizes.zig");
const tabs_mod = @import("tabs.zig");
const Backend = backend_mod.Backend;
const Allocator = std.mem.Allocator;
const Pair = types.TransferPair;

pub const poll_interval_ms = 40;

fn dirKeyEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, a, "\\/"), std.mem.trimEnd(u8, b, "\\/"));
}

/// `src` is `dest` or one of its ancestors (dropping a folder into itself).
pub fn isSameOrAncestor(src: []const u8, dest: []const u8) bool {
    const s = std.mem.trimEnd(u8, src, "\\/");
    const d = std.mem.trimEnd(u8, dest, "\\/");
    if (s.len == 0 or d.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(s, d)) return true;
    return d.len > s.len and std.ascii.startsWithIgnoreCase(d, s) and (d[s.len] == '\\' or d[s.len] == '/');
}

/// Dropped items: all archive items → extract instead; else archive items
/// and drops into themselves are removed. Caller frees the slice.
pub const DropPlan = union(enum) { none, extract, transfer: [][]const u8 };

pub fn planDrop(gpa: Allocator, src: []const []const u8, dest: []const u8) !DropPlan {
    if (dest.len == 0 or paths.isNonDirectoryPath(dest) or src.len == 0) return .none;
    const all_archive = for (src) |p| {
        if (!paths.isArchiveView(p)) break false;
    } else true;
    if (all_archive) return .extract;
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (src) |p| if (!paths.isArchiveView(p) and !isSameOrAncestor(p, dest)) try out.append(gpa, p);
    if (out.items.len == 0) {
        out.deinit(gpa);
        return .none;
    }
    return .{ .transfer = try out.toOwnedSlice(gpa) };
}

pub const Step = union(enum) {
    /// Show this prompt (`WindowUi.askConflict`), then call `answer`.
    ask: ui_state.ConflictPrompt,
    /// All decided: start the job with this plan.
    ready: []const types.TransferPlanItem,
    cancelled,
};

pub const Planner = struct {
    arena: std.heap.ArenaAllocator,
    kind: types.TransferKind,
    dest: []const u8,
    sources: []const []const u8,
    /// Where each source would land; null = already in `dest`.
    expected: []?[]const u8,
    probe: []const []const u8,
    stat: []const types.FileEntry = &.{},
    total_conflicts: usize = 0,
    seen: usize = 0,
    apply_all: ?types.ConflictPolicy = null,
    index: usize = 0,
    plan: std.ArrayList(types.TransferPlanItem) = .empty,
    waiting: bool = false,

    /// Null when there is nothing to do (no sources or `dest` not a folder).
    pub fn init(gpa: Allocator, kind: types.TransferKind, sources: []const []const u8, dest: []const u8) !?Planner {
        if (sources.len == 0 or dest.len == 0 or paths.isNonDirectoryPath(dest)) return null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const srcs = try a.alloc([]const u8, sources.len);
        const expected = try a.alloc(?[]const u8, sources.len);
        var probe: std.ArrayList([]const u8) = .empty;
        const d = try a.dupe(u8, dest);
        for (sources, srcs, expected) |s, *o, *e| {
            o.* = try a.dupe(u8, s);
            try probe.append(a, o.*);
            const parent = paths.parentDir(s) orelse "";
            if (dirKeyEql(parent, d)) {
                e.* = null;
                continue;
            }
            e.* = try paths.join(a, d, paths.folderTitle(s));
            try probe.append(a, e.*.?);
        }
        return .{ .arena = arena, .kind = kind, .dest = d, .sources = srcs, .expected = expected, .probe = try probe.toOwnedSlice(a) };
    }

    pub fn deinit(p: *Planner) void {
        p.arena.deinit();
    }

    /// Paths to stat (sources and expected destinations), then `setStat`.
    pub fn probePaths(p: *const Planner) []const []const u8 {
        return p.probe;
    }

    fn find(p: *const Planner, path: []const u8) ?types.FileEntry {
        for (p.stat) |e| if (std.ascii.eqlIgnoreCase(e.path, path)) return e;
        return null;
    }

    pub fn setStat(p: *Planner, entries: []const types.FileEntry) !void {
        const a = p.arena.allocator();
        const copy = try a.alloc(types.FileEntry, entries.len);
        for (entries, copy) |e, *o| o.* = try @import("strings.zig").cloneEntry(a, e);
        p.stat = copy;
        p.total_conflicts = 0;
        for (p.sources, p.expected) |s, e| if (e) |dst| {
            if (p.find(s) != null and p.find(dst) != null) p.total_conflicts += 1;
        };
    }

    /// Advances until a conflict needs the user or the plan is complete.
    pub fn next(p: *Planner) !Step {
        const a = p.arena.allocator();
        while (p.index < p.sources.len) {
            const src = p.sources[p.index];
            const dst = p.expected[p.index] orelse {
                try p.plan.append(a, .{ .source = src, .policy = if (p.kind == .move) .skip else .keep_both });
                p.index += 1;
                continue;
            };
            const se = p.find(src);
            const de = p.find(dst);
            if (se == null or de == null) {
                try p.plan.append(a, .{ .source = src, .policy = .keep_both });
                p.index += 1;
                continue;
            }
            if (!p.waiting) p.seen += 1;
            if (p.apply_all) |pol| {
                try p.plan.append(a, .{ .source = src, .policy = pol });
                p.index += 1;
                continue;
            }
            p.waiting = true;
            return .{ .ask = .{
                .kind = if (p.kind == .copy) .copy else .move,
                .dest_dir = p.dest,
                .source = se.?,
                .existing = de.?,
                .conflict_index = p.seen - 1,
                .total_conflicts = p.total_conflicts,
            } };
        }
        return .{ .ready = p.plan.items };
    }

    /// The user's answer to the last `ask`. Returns the next step.
    pub fn answer(p: *Planner, ans: ui_state.ConflictAnswer) !Step {
        if (!p.waiting) return p.next();
        p.waiting = false;
        const pol: types.ConflictPolicy = switch (ans.choice) {
            .cancel => return .cancelled,
            .overwrite => .overwrite,
            .skip => .skip,
            .keep_both => .keep_both,
        };
        if (ans.apply_all) p.apply_all = pol;
        try p.plan.append(p.arena.allocator(), .{ .source = p.sources[p.index], .policy = pol });
        p.index += 1;
        return p.next();
    }
};

/// What the toast says; the UI localizes (`actions.copiedToOne`, ...).
pub const Notice = union(enum) {
    cancelled,
    partial_error: struct { done: usize, total: usize, message: []const u8 },
    before_cancel: usize,
    skipped: usize,
    done: struct { count: usize, dest_name: []const u8, replaced: usize, skipped: usize },
    none,
};

pub const Finished = struct {
    arena: std.heap.ArenaAllocator,
    kind: types.TransferKind,
    dest: []const u8,
    completed: []const Pair,
    /// Completed pairs that did not overwrite anything (these can be undone).
    undoable: []const Pair,
    processed: usize,
    cancelled: bool,
    error_message: ?[]const u8,
    notice: Notice,

    pub fn deinit(f: *Finished) void {
        f.arena.deinit();
    }

    pub fn isError(f: *const Finished) bool {
        return f.notice == .partial_error;
    }
};

/// A started job. `poll` every `poll_interval_ms` until it returns `Finished`.
pub const Task = struct {
    job: backend_mod.JobId,
    kind: types.TransferKind,
    total_sources: usize,
    key_buf: [32]u8 = undefined,
    key_len: usize = 0,
    window_id: []const u8,
    dest: []const u8,
    last_tick_ms: i64,
    active_ms: i64 = 0,

    /// Starts the job and registers it in `t` (strings copied there).
    pub fn start(b: Backend, t: *transfers.Transfers, kind: types.TransferKind, plan: []const types.TransferPlanItem, dest: []const u8, window_id: []const u8, now_ms: i64) !Task {
        const job = try b.startTransfer(plan, dest, kind);
        var task: Task = .{ .job = job, .kind = kind, .total_sources = plan.len, .window_id = window_id, .dest = dest, .last_tick_ms = now_ms };
        task.key_len = (std.fmt.bufPrint(&task.key_buf, "transfer:{d}", .{job}) catch unreachable).len;
        t.beginTask();
        return task;
    }

    pub fn taskKey(task: *const Task) []const u8 {
        return task.key_buf[0..task.key_len];
    }

    /// Updates the banner; when the job ended, cleans up and returns the result.
    /// `window_id`/`dest` must stay valid between polls.
    pub fn poll(task: *Task, gpa: Allocator, b: Backend, t: *transfers.Transfers, now_ms: i64) !?Finished {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const dt = @max(0, now_ms - task.last_tick_ms);
        task.last_tick_ms = now_ms;
        const snap = try b.pollTransfer(a, task.job);
        if (snap) |s| if (s.state == .running or s.state == .paused) {
            const paused = s.state == .paused;
            if (!paused) task.active_ms += dt;
            const secs = @max(0.05, @as(f64, @floatFromInt(task.active_ms)) / 1000);
            const bps: u64 = if (!paused and s.transferred_bytes > 0) @intFromFloat(@as(f64, @floatFromInt(s.transferred_bytes)) / secs) else 0;
            try t.upsert(.{ .task_key = task.taskKey(), .window_id = task.window_id, .job_id = task.job, .kind = if (task.kind == .copy) .copy else .move, .dest_dir = task.dest, .total_bytes = s.total_bytes, .transferred_bytes = s.transferred_bytes, .total_items = s.total_items, .processed_items = s.processed_items, .current_name = s.current_name, .bytes_per_sec = bps, .paused = paused });
            arena.deinit();
            return null;
        };
        b.releaseTransfer(task.job);
        t.remove(task.taskKey());
        t.endTask(if (snap) |s| s.state == .failed else false, now_ms);
        var f = try finish(a, task.kind, try a.dupe(u8, task.dest), task.total_sources, snap);
        f.arena = arena;
        return f;
    }
};

/// The result of a job's last snapshot (null = the job vanished: cancelled).
/// `arena` must be set by the caller (it owns everything allocated in `a`).
fn finish(a: Allocator, kind: types.TransferKind, dest: []const u8, total: usize, snap: ?types.TransferProgress) !Finished {
    var f: Finished = .{ .arena = undefined, .kind = kind, .dest = dest, .completed = &.{}, .undoable = &.{}, .processed = 0, .cancelled = true, .error_message = null, .notice = .cancelled };
    const s = snap orelse return f;
    f.completed = s.completed;
    var undo: std.ArrayList(Pair) = .empty;
    for (s.completed) |p| {
        const over = for (s.overwritten_destinations) |o| {
            if (std.ascii.eqlIgnoreCase(o, p.to)) break true;
        } else false;
        if (!over) try undo.append(a, p);
    }
    f.undoable = try undo.toOwnedSlice(a);
    f.processed = @intCast(s.processed_items);
    f.cancelled = s.state == .cancelled;
    f.error_message = s.error_message;
    const done = s.completed.len;
    f.notice = if (s.error_message) |m|
        .{ .partial_error = .{ .done = done, .total = total, .message = m } }
    else if (f.cancelled)
        (if (done == 0) .cancelled else .{ .before_cancel = done })
    else if (done == 0 and s.skipped_count > 0)
        .{ .skipped = s.skipped_count }
    else if (done > 0)
        .{ .done = .{ .count = done, .dest_name = paths.folderTitle(dest), .replaced = s.overwritten_destinations.len, .skipped = s.skipped_count } }
    else
        .none;
    return f;
}

/// What a finished transfer changes in the app state (main thread). The
/// caller then bumps every window's refresh tick when `completed` is not empty.
pub fn applyFinished(f: *const Finished, h: *history.History, tags: *tags_mod.Tags, sizes: *folder_sizes.FolderSizes, tabs: ?*tabs_mod.TabsStore) !void {
    if (f.completed.len == 0) return;
    sizes.invalidateDir(f.dest);
    if (f.kind == .move) {
        for (f.completed) |p| if (paths.parentDir(p.from)) |parent| sizes.invalidateDir(parent);
        try tags.migrateMoved(f.completed);
        if (tabs) |s| {
            const gone = try f.arena.child_allocator.alloc([]const u8, f.completed.len);
            defer f.arena.child_allocator.free(gone);
            for (f.completed, gone) |p, *g| g.* = p.from;
            try s.removePathsFromSelection(gone);
        }
    }
    if (f.undoable.len > 0) try h.push(if (f.kind == .copy) .copy else .move, f.undoable);
}

test {
    _ = @import("transfer_flow_test.zig");
}
