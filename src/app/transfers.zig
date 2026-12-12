//! Global transfer state (VeloFiles `actionsCore.ts`): the internal file
//! clipboard, running jobs shown in the transfer banners, the background
//! task counter and the aggregated taskbar progress. Time is passed in.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const paths = @import("paths.zig");
const str = @import("strings.zig");
const JobId = @import("backend.zig").JobId;
const Allocator = std.mem.Allocator;

pub const ClipMode = enum { copy, cut };

/// Internal clipboard plus the files the OS clipboard holds (read by the
/// caller on app activate and before paste; never touched here).
pub const Clipboard = struct {
    gpa: Allocator,
    mode: ClipMode = .copy,
    paths: std.ArrayList([]const u8) = .empty,
    system_files: std.ArrayList([]const u8) = .empty,
    /// OS clipboard file list when the internal copy was made.
    system_sig_at_copy: std.ArrayList([]const u8) = .empty,
    version: u32 = 0,

    pub fn init(gpa: Allocator) Clipboard {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *Clipboard) void {
        str.freeList(c.gpa, &c.paths);
        str.freeList(c.gpa, &c.system_files);
        str.freeList(c.gpa, &c.system_sig_at_copy);
    }

    pub fn hasInternal(c: *const Clipboard) bool {
        return c.paths.items.len > 0;
    }

    pub fn hasPasteable(c: *const Clipboard) bool {
        return c.paths.items.len > 0 or c.system_files.items.len > 0;
    }

    pub fn isCut(c: *const Clipboard, path: []const u8) bool {
        if (c.mode != .cut) return false;
        for (c.paths.items) |p| if (paths.pathsEqual(p, path)) return true;
        return false;
    }

    fn replace(gpa: Allocator, list: *std.ArrayList([]const u8), src: []const []const u8, skip_archive: bool) !void {
        var next: std.ArrayList([]const u8) = .empty;
        errdefer str.freeList(gpa, &next);
        for (src) |p| {
            if (skip_archive and paths.isArchiveView(p)) continue;
            try next.append(gpa, try gpa.dupe(u8, p));
        }
        str.freeList(gpa, list);
        list.* = next;
    }

    /// Ctrl+C / Ctrl+X: returns how many paths were taken (archive items are
    /// not; 0 = nothing changed). The caller shows `copiedOne/Many` etc.
    pub fn set(c: *Clipboard, mode: ClipMode, src: []const []const u8) !usize {
        var n: usize = 0;
        for (src) |p| if (!paths.isArchiveView(p)) {
            n += 1;
        };
        if (n == 0) return 0;
        try replace(c.gpa, &c.paths, src, true);
        try replace(c.gpa, &c.system_sig_at_copy, c.system_files.items, false);
        c.mode = mode;
        c.version +%= 1;
        return n;
    }

    pub fn clear(c: *Clipboard) void {
        str.freeList(c.gpa, &c.paths);
        c.paths = .empty;
        c.version +%= 1;
    }

    /// New OS clipboard files: when they differ from those at the internal
    /// copy, the internal clipboard is dropped (the user copied elsewhere).
    pub fn setSystemFiles(c: *Clipboard, files: []const []const u8) !void {
        try replace(c.gpa, &c.system_files, files, false);
        if (files.len > 0 and c.hasInternal() and !sameList(files, c.system_sig_at_copy.items)) c.clear();
        c.version +%= 1;
    }

    fn sameList(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.ascii.eqlIgnoreCase(x, y)) return false;
        return true;
    }

    /// After pasting a cut: the paths not processed stay on the clipboard.
    pub fn afterCutPaste(c: *Clipboard, processed: usize) void {
        if (c.mode != .cut or processed == 0) return;
        const n = @min(processed, c.paths.items.len);
        for (c.paths.items[0..n]) |p| c.gpa.free(p);
        c.paths.replaceRangeAssumeCapacity(0, n, &.{});
        c.version +%= 1;
    }
};

pub const Kind = enum { copy, move, compress, extract, delete, trash };

pub const Active = struct {
    /// e.g. "transfer:12"; unique per job.
    task_key: []const u8,
    window_id: []const u8,
    job_id: JobId,
    kind: Kind,
    dest_dir: []const u8,
    target_label: ?[]const u8 = null,
    total_bytes: u64 = 0,
    transferred_bytes: u64 = 0,
    total_items: u64 = 0,
    processed_items: u64 = 0,
    current_name: []const u8 = "",
    bytes_per_sec: u64 = 0,
    paused: bool = false,
    cancelling: bool = false,

    pub fn canPause(a: Active) bool {
        return (a.kind == .copy or a.kind == .move) and !a.cancelling;
    }
};

pub const TaskbarState = enum { none, normal, paused, indeterminate, @"error" };
pub const Taskbar = struct { state: TaskbarState, value: f32 = 0 };

pub const error_display_ms = 2_500;

const Slot = struct { item: Active, arena: std.heap.ArenaAllocator };

pub const Transfers = struct {
    gpa: Allocator,
    /// Each item's strings live in its own arena.
    active: std.ArrayList(Slot) = .empty,
    task_count: u32 = 0,
    error_until_ms: ?i64 = null,
    version: u32 = 0,

    pub fn init(gpa: Allocator) Transfers {
        return .{ .gpa = gpa };
    }

    pub fn deinit(t: *Transfers) void {
        for (t.active.items) |*a| a.arena.deinit();
        t.active.deinit(t.gpa);
    }

    fn index(t: *const Transfers, key: []const u8) ?usize {
        for (t.active.items, 0..) |a, i| if (std.mem.eql(u8, a.item.task_key, key)) return i;
        return null;
    }

    pub fn get(t: *const Transfers, key: []const u8) ?Active {
        return if (t.index(key)) |i| t.active.items[i].item else null;
    }

    /// Adds or updates a job (copies strings); `cancelling` stays set once set.
    pub fn upsert(t: *Transfers, next: Active) !void {
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        var copy = next;
        copy.task_key = try a.dupe(u8, next.task_key);
        copy.window_id = try a.dupe(u8, next.window_id);
        copy.dest_dir = try a.dupe(u8, next.dest_dir);
        copy.current_name = try a.dupe(u8, next.current_name);
        if (next.target_label) |l| copy.target_label = try a.dupe(u8, l);
        if (t.index(next.task_key)) |i| {
            const slot = &t.active.items[i];
            copy.cancelling = copy.cancelling or slot.item.cancelling;
            slot.arena.deinit();
            slot.* = .{ .item = copy, .arena = arena };
        } else try t.active.append(t.gpa, .{ .item = copy, .arena = arena });
        t.version +%= 1;
    }

    pub fn remove(t: *Transfers, key: []const u8) void {
        const i = t.index(key) orelse return;
        var gone = t.active.orderedRemove(i);
        gone.arena.deinit();
        t.version +%= 1;
    }

    /// Jobs shown in `window`: its own, plus orphans (their window closed)
    /// in the first open window. Caller frees the slice.
    pub fn forWindow(t: *const Transfers, gpa: Allocator, window: []const u8, open_windows: []const []const u8) ![]Active {
        var out: std.ArrayList(Active) = .empty;
        errdefer out.deinit(gpa);
        const fallback = if (open_windows.len > 0) open_windows[0] else "main";
        for (t.active.items) |a| {
            const live = for (open_windows) |w| {
                if (std.mem.eql(u8, w, a.item.window_id)) break true;
            } else false;
            const mine = if (live) std.mem.eql(u8, a.item.window_id, window) else std.mem.eql(u8, window, fallback);
            if (mine) try out.append(gpa, a.item);
        }
        return out.toOwnedSlice(gpa);
    }

    /// Pause toggle for a copy/move: returns the new paused state for the
    /// caller to send to the backend (null = not pausable).
    pub fn togglePause(t: *Transfers, key: []const u8) ?bool {
        const i = t.index(key) orelse return null;
        const a = &t.active.items[i].item;
        if (!a.canPause()) return null;
        a.paused = !a.paused;
        if (a.paused) a.bytes_per_sec = 0;
        t.version +%= 1;
        return a.paused;
    }

    /// Marks a job cancelling; returns it for the caller to route the cancel
    /// (transfer / archive / delete / trash), or null if already cancelling.
    pub fn markCancelling(t: *Transfers, key: []const u8) ?Active {
        const i = t.index(key) orelse return null;
        const a = &t.active.items[i].item;
        if (a.cancelling) return null;
        a.cancelling = true;
        t.version +%= 1;
        return a.*;
    }

    pub fn beginTask(t: *Transfers) void {
        t.task_count += 1;
        t.error_until_ms = null;
        t.version +%= 1;
    }

    pub fn endTask(t: *Transfers, failed: bool, now_ms: i64) void {
        t.task_count -|= 1;
        if (t.task_count == 0 and failed) t.error_until_ms = now_ms + error_display_ms;
        t.version +%= 1;
    }

    /// Quit needs confirming while tasks run.
    pub fn busy(t: *const Transfers) bool {
        return t.task_count > 0;
    }

    /// The taskbar progress every window shows.
    pub fn taskbar(t: *const Transfers, now_ms: i64) Taskbar {
        if (t.active.items.len == 0) {
            if (t.task_count > 0) return .{ .state = .indeterminate };
            if (t.error_until_ms) |until| if (now_ms < until) return .{ .state = .@"error", .value = 1 };
            return .{ .state = .none };
        }
        var total_bytes: u64 = 0;
        var done_bytes: u64 = 0;
        var total_items: u64 = 0;
        var done_items: u64 = 0;
        var all_paused = true;
        for (t.active.items) |x| {
            const j = x.item;
            if (j.total_bytes > 0) {
                total_bytes += j.total_bytes;
                done_bytes += @min(j.transferred_bytes, j.total_bytes);
            } else if (j.total_items > 0) {
                total_items += j.total_items;
                done_items += @min(j.processed_items, j.total_items);
            }
            if (!j.paused) all_paused = false;
        }
        const state: TaskbarState = if (all_paused) .paused else .normal;
        if (total_bytes > 0) return .{ .state = state, .value = ratio(done_bytes, total_bytes) };
        if (total_items > 0) return .{ .state = state, .value = ratio(done_items, total_items) };
        return .{ .state = if (all_paused) .paused else .indeterminate };
    }
};

fn ratio(a: u64, b: u64) f32 {
    const r = @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b));
    return @floatCast(std.math.clamp(r, 0, 1));
}

test {
    _ = @import("transfers_test.zig");
}
