//! Undo/redo (VeloFiles `actionsHistory.ts`): copy, move and rename records,
//! 50 deep; pushing clears redo. Replay is split for workers: `begin` (main
//! thread) → `run` (blocking backend calls) → `finish` (main thread), or
//! `replayBlocking` for all three. Also the two-phase batch rename.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const Backend = @import("backend.zig").Backend;
const Allocator = std.mem.Allocator;
const Pair = types.TransferPair;

pub const max_records = 50;

pub const Kind = enum { copy, move, rename };
pub const Direction = enum { undo, redo };

pub const Record = struct {
    kind: Kind,
    pairs: []Pair,

    pub fn deinit(r: Record, gpa: Allocator) void {
        freePairs(gpa, r.pairs);
    }
};

/// What a history label says; the UI localizes it (`actions.histRenameOne`, ...).
pub const Label = struct {
    pub const Which = enum { rename_one, batch_rename, copy_one, copy_many, move_one, move_many };
    which: Which,
    count: usize,
    /// Rename: old name; others: unused.
    from_name: []const u8,
    /// Rename: new name; copy/move: the destination name.
    to_name: []const u8,

    pub fn of(r: Record) Label {
        const one = r.pairs.len == 1;
        const first: Pair = if (r.pairs.len > 0) r.pairs[0] else .{ .from = "", .to = "" };
        return .{
            .which = switch (r.kind) {
                .rename => if (one) .rename_one else .batch_rename,
                .copy => if (one) .copy_one else .copy_many,
                .move => if (one) .move_one else .move_many,
            },
            .count = r.pairs.len,
            .from_name = paths.folderTitle(first.from),
            .to_name = paths.folderTitle(first.to),
        };
    }

    /// English text (for logs and tests).
    pub fn english(l: Label, buf: []u8) []const u8 {
        return (switch (l.which) {
            .rename_one => std.fmt.bufPrint(buf, "Rename \"{s}\" to \"{s}\"", .{ l.from_name, l.to_name }),
            .batch_rename => std.fmt.bufPrint(buf, "Rename {d} items", .{l.count}),
            .copy_one => std.fmt.bufPrint(buf, "Copy \"{s}\"", .{l.to_name}),
            .copy_many => std.fmt.bufPrint(buf, "Copy {d} items", .{l.count}),
            .move_one => std.fmt.bufPrint(buf, "Move \"{s}\"", .{l.to_name}),
            .move_many => std.fmt.bufPrint(buf, "Move {d} items", .{l.count}),
        }) catch buf[0..0];
    }
};

pub fn dupePairs(gpa: Allocator, src: []const Pair) ![]Pair {
    const out = try gpa.alloc(Pair, src.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |p| {
            gpa.free(p.from);
            gpa.free(p.to);
        }
        gpa.free(out);
    }
    for (src, out) |p, *o| {
        const from = try gpa.dupe(u8, p.from);
        errdefer gpa.free(from);
        o.* = .{ .from = from, .to = try gpa.dupe(u8, p.to) };
        n += 1;
    }
    return out;
}

pub fn freePairs(gpa: Allocator, list: []const Pair) void {
    for (list) |p| {
        gpa.free(p.from);
        gpa.free(p.to);
    }
    gpa.free(list);
}

/// A replay in flight: the pairs in replay order (reversed for undo). Owned.
pub const Replay = struct {
    direction: Direction,
    kind: Kind,
    pending: []Pair,
    label: Label,
};

/// What `run` did. `completed` is in replay order; owned.
pub const RunResult = struct {
    completed: []Pair,
    failure: ?[]u8,
};

/// What changed, for the caller to apply (tags, selection, folder sizes, refresh).
pub const Outcome = struct {
    direction: Direction,
    kind: Kind,
    /// In record order; for undo, `from`/`to` are as recorded.
    completed: []Pair,
    total: usize,
    failure: ?[]u8,
    label_buf: [256]u8 = undefined,
    label_len: usize = 0,

    pub fn label(o: *const Outcome) []const u8 {
        return o.label_buf[0..o.label_len];
    }

    pub fn deinit(o: *Outcome, gpa: Allocator) void {
        freePairs(gpa, o.completed);
        if (o.failure) |f| gpa.free(f);
    }

    /// Moves the file system made (from → to), for `Tags.migrateMoved`. Caller frees the slice.
    pub fn moves(o: *const Outcome, gpa: Allocator) ![]Pair {
        if (o.kind == .copy) return gpa.alloc(Pair, 0);
        const out = try gpa.alloc(Pair, o.completed.len);
        for (o.completed, out) |p, *m| m.* = if (o.direction == .undo) .{ .from = p.to, .to = p.from } else p;
        return out;
    }

    /// Paths that no longer exist (drop from selections), borrowed.
    pub fn gonePath(o: *const Outcome, p: Pair) ?[]const u8 {
        if (o.kind == .copy and o.direction == .redo) return null;
        return if (o.direction == .undo) p.to else p.from;
    }

    /// For renames: the paths to select afterwards, borrowed.
    pub fn renamedPath(o: *const Outcome, p: Pair) []const u8 {
        return if (o.direction == .undo) p.from else p.to;
    }
};

pub const History = struct {
    gpa: Allocator,
    undo: std.ArrayList(Record) = .empty,
    redo: std.ArrayList(Record) = .empty,
    replaying: bool = false,
    version: u32 = 0,

    pub fn init(gpa: Allocator) History {
        return .{ .gpa = gpa };
    }

    pub fn deinit(h: *History) void {
        clearList(h.gpa, &h.undo);
        h.undo.deinit(h.gpa);
        clearList(h.gpa, &h.redo);
        h.redo.deinit(h.gpa);
    }

    fn clearList(gpa: Allocator, l: *std.ArrayList(Record)) void {
        for (l.items) |r| r.deinit(gpa);
        l.clearRetainingCapacity();
    }

    pub fn canUndo(h: *const History) bool {
        return h.undo.items.len > 0;
    }
    pub fn canRedo(h: *const History) bool {
        return h.redo.items.len > 0;
    }
    pub fn undoLabel(h: *const History) ?Label {
        return if (h.undo.items.len > 0) Label.of(h.undo.items[h.undo.items.len - 1]) else null;
    }
    pub fn redoLabel(h: *const History) ?Label {
        return if (h.redo.items.len > 0) Label.of(h.redo.items[h.redo.items.len - 1]) else null;
    }

    fn pushOwned(h: *History, list: *std.ArrayList(Record), r: Record) !void {
        errdefer r.deinit(h.gpa);
        if (list.items.len >= max_records) list.orderedRemove(0).deinit(h.gpa);
        try list.append(h.gpa, r);
        h.version +%= 1;
    }

    /// Records a finished action (pairs copied) and clears redo.
    pub fn push(h: *History, kind: Kind, pairs: []const Pair) !void {
        if (pairs.len == 0) return;
        try h.pushOwned(&h.undo, .{ .kind = kind, .pairs = try dupePairs(h.gpa, pairs) });
        clearList(h.gpa, &h.redo);
    }

    /// Starts replaying the top record; null when empty or already replaying.
    pub fn begin(h: *History, dir: Direction) !?Replay {
        if (h.replaying) return null;
        const list = if (dir == .undo) &h.undo else &h.redo;
        const top = if (list.items.len > 0) list.items[list.items.len - 1] else return null;
        const pending = try dupePairs(h.gpa, top.pairs);
        if (dir == .undo) std.mem.reverse(Pair, pending);
        h.replaying = true;
        return .{ .direction = dir, .kind = top.kind, .pending = pending, .label = Label.of(top) };
    }

    /// Ends a replay: moves what completed to the other stack, keeps the rest.
    /// Takes ownership of `replay.pending` and `result`.
    pub fn finish(h: *History, replay: Replay, result: RunResult) !Outcome {
        const gpa = h.gpa;
        h.replaying = false;
        defer freePairs(gpa, replay.pending);
        var out: Outcome = .{ .direction = replay.direction, .kind = replay.kind, .completed = result.completed, .total = replay.pending.len, .failure = result.failure };
        out.label_len = replay.label.english(&out.label_buf).len;
        const done = result.completed.len;
        if (done == 0) return out;
        const undo = replay.direction == .undo;
        // Rename replays all-or-nothing; others stop at the first failure.
        const remaining = if (replay.kind == .rename) replay.pending[0..0] else replay.pending[done..];
        if (undo) {
            std.mem.reverse(Pair, out.completed);
        }
        const source = if (undo) &h.undo else &h.redo;
        const target = if (undo) &h.redo else &h.undo;
        if (source.pop()) |r| r.deinit(gpa);
        if (remaining.len > 0) {
            const rest = try dupePairs(gpa, remaining);
            if (undo) std.mem.reverse(Pair, rest);
            try h.pushOwned(source, .{ .kind = replay.kind, .pairs = rest });
        }
        try h.pushOwned(target, .{ .kind = replay.kind, .pairs = try dupePairs(gpa, out.completed) });
        return out;
    }

    /// `begin` + `run` + `finish` on this thread. Null when nothing to replay.
    pub fn replayBlocking(h: *History, backend: Backend, dir: Direction, stamp_ms: i64) !?Outcome {
        const r = (try h.begin(dir)) orelse return null;
        const result = run(h.gpa, backend, r, stamp_ms) catch |e| {
            h.replaying = false;
            freePairs(h.gpa, r.pending);
            return e;
        };
        return try h.finish(r, result);
    }
};

/// Performs a replay with blocking backend calls (worker thread safe: touches
/// only `replay` and the backend). Copy undo deletes the copy, copy redo copies
/// again, move undo/redo moves back/forth, rename uses `twoPhaseRename`.
pub fn run(gpa: Allocator, backend: Backend, replay: Replay, stamp_ms: i64) !RunResult {
    const undo = replay.direction == .undo;
    var done: std.ArrayList(Pair) = .empty;
    errdefer {
        for (done.items) |p| {
            gpa.free(p.from);
            gpa.free(p.to);
        }
        done.deinit(gpa);
    }
    var failure: ?[]u8 = null;
    if (replay.kind == .rename) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const items = try arena.allocator().alloc(RenameItem, replay.pending.len);
        for (replay.pending, items) |p, *it| it.* = .{ .from = if (undo) p.to else p.from, .to_name = paths.folderTitle(if (undo) p.from else p.to) };
        if (twoPhaseRename(gpa, backend, items, stamp_ms)) |executed| {
            defer gpa.free(executed);
            for (executed) |ex| try done.append(gpa, if (undo) .{ .from = ex.to, .to = ex.from } else ex);
        } else |e| failure = try gpa.dupe(u8, @errorName(e));
    } else for (replay.pending) |p| {
        const r = replayPair(gpa, backend, replay.kind, p, undo) catch |e| {
            failure = try gpa.dupe(u8, @errorName(e));
            break;
        };
        try done.append(gpa, r);
    }
    return .{ .completed = try done.toOwnedSlice(gpa), .failure = failure };
}

fn replayPair(gpa: Allocator, backend: Backend, kind: Kind, p: Pair, undo: bool) !Pair {
    if (kind == .copy) {
        if (undo) {
            try backend.deleteEntries(&.{p.to});
            return dupePair(gpa, p.from, p.to);
        }
        const dest = paths.parentDir(p.to) orelse return error.NoParentDirectory;
        const made = try backend.copyInto(gpa, p.from, dest);
        errdefer gpa.free(made);
        return .{ .from = try gpa.dupe(u8, p.from), .to = made };
    }
    if (undo) try backend.moveExact(p.to, p.from) else try backend.moveExact(p.from, p.to);
    return dupePair(gpa, p.from, p.to);
}

fn dupePair(gpa: Allocator, from: []const u8, to: []const u8) !Pair {
    const f = try gpa.dupe(u8, from);
    errdefer gpa.free(f);
    return .{ .from = f, .to = try gpa.dupe(u8, to) };
}

pub const RenameItem = struct { from: []const u8, to_name: []const u8 };

var temp_seq: u32 = 1;

fn nextSeq() u32 {
    return @atomicRmw(u32, &temp_seq, .Add, 1, .monotonic);
}

/// Renames every item through a temp name first, so swaps and cycles work;
/// on failure everything done is rolled back (best effort) and the error
/// returned. Returns the final pairs (owned; free with `freePairs`).
pub fn twoPhaseRename(gpa: Allocator, backend: Backend, items: []const RenameItem, stamp_ms: i64) ![]Pair {
    if (items.len == 0) return gpa.alloc(Pair, 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const temps = try a.alloc([]const u8, items.len);
    var staged: usize = 0;
    for (items, 0..) |it, i| {
        const name = try a.print(".velofiles_batch_tmp_{d}_{d}_{d}", .{ stamp_ms, i, nextSeq() });
        const t = backend.renameEntry(a, it.from, name) catch |e| {
            var j = staged;
            while (j > 0) : (j -= 1) _ = backend.renameEntry(a, temps[j - 1], paths.folderTitle(items[j - 1].from)) catch {};
            return e;
        };
        temps[i] = t;
        staged += 1;
    }
    const finals = try a.alloc([]const u8, items.len);
    var finished: usize = 0;
    for (items, 0..) |it, i| {
        finals[i] = backend.renameEntry(a, temps[i], it.to_name) catch |e| {
            // Finished ones go to fresh temps (names may collide), then all back.
            var k = finished;
            while (k > 0) : (k -= 1) {
                const idx = k - 1;
                const rb = a.print(".velofiles_batch_rb_{d}_{d}_{d}", .{ stamp_ms, idx, nextSeq() }) catch "";
                temps[idx] = backend.renameEntry(a, finals[idx], rb) catch blk: {
                    _ = backend.renameEntry(a, finals[idx], paths.folderTitle(items[idx].from)) catch {};
                    break :blk "";
                };
            }
            var j = staged;
            while (j > finished) : (j -= 1) _ = backend.renameEntry(a, temps[j - 1], paths.folderTitle(items[j - 1].from)) catch {};
            k = finished;
            while (k > 0) : (k -= 1) if (temps[k - 1].len > 0) {
                _ = backend.renameEntry(a, temps[k - 1], paths.folderTitle(items[k - 1].from)) catch {};
            };
            return e;
        };
        finished += 1;
    }
    const pairs = try a.alloc(Pair, items.len);
    for (items, finals, pairs) |it, f, *o| o.* = .{ .from = it.from, .to = f };
    return dupePairs(gpa, pairs);
}

test {
    _ = @import("history_test.zig");
}
