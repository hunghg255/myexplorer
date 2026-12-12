//! Per-window toasts (VeloFiles `showNotice`/`showToast`): at most 3, the
//! oldest non-error one evicted first; identical toasts are moved to the end
//! with a fresh timer; hover pauses. Time is passed in; call `tick` each frame.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_visible = 3;

pub const Tone = enum {
    success,
    info,
    warning,
    @"error",

    pub fn defaultDurationMs(t: Tone) i64 {
        return switch (t) {
            .@"error" => 10_000,
            .warning => 5_000,
            else => 3_500,
        };
    }

    /// Time left after the pointer leaves a paused toast.
    pub fn resumeGraceMs(t: Tone) i64 {
        return if (t == .@"error") 4_000 else 2_000;
    }
};

pub const Toast = struct {
    id: u32,
    message: []const u8,
    tone: Tone,
    duration_ms: i64,
    created_ms: i64,
    /// Null while paused (hovered) or for a duration of 0.
    dismiss_at_ms: ?i64,

    pub fn isError(t: Toast) bool {
        return t.tone == .@"error";
    }
};

pub const Toasts = struct {
    gpa: Allocator,
    items: std.ArrayList(Toast) = .empty,
    next_id: u32 = 1,
    version: u32 = 0,

    pub fn init(gpa: Allocator) Toasts {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Toasts) void {
        for (s.items.items) |t| s.gpa.free(t.message);
        s.items.deinit(s.gpa);
    }

    pub const Options = struct { tone: Tone = .success, duration_ms: ?i64 = null };

    fn due(now: i64, d: i64) ?i64 {
        return if (d <= 0) null else now + d;
    }

    /// Shows a toast (errors should also be logged by the caller). Returns its id.
    pub fn show(s: *Toasts, message: []const u8, now_ms: i64, o: Options) !u32 {
        const d = o.duration_ms orelse o.tone.defaultDurationMs();
        s.version +%= 1;
        for (s.items.items, 0..) |t, i| if (t.tone == o.tone and std.mem.eql(u8, t.message, message)) {
            var moved = s.items.orderedRemove(i);
            moved.duration_ms = d;
            moved.dismiss_at_ms = due(now_ms, d);
            s.items.appendAssumeCapacity(moved);
            return moved.id;
        };
        const msg = try s.gpa.dupe(u8, message);
        errdefer s.gpa.free(msg);
        const id = s.next_id;
        try s.items.append(s.gpa, .{ .id = id, .message = msg, .tone = o.tone, .duration_ms = d, .created_ms = now_ms, .dismiss_at_ms = due(now_ms, d) });
        s.next_id +%= 1;
        while (s.items.items.len > max_visible) {
            const evict = for (s.items.items, 0..) |t, i| {
                if (t.tone != .@"error") break i;
            } else 0;
            s.gpa.free(s.items.orderedRemove(evict).message);
        }
        return id;
    }

    /// `showNotice(message, isError)`.
    pub fn notice(s: *Toasts, message: []const u8, is_error: bool, now_ms: i64) !u32 {
        return s.show(message, now_ms, .{ .tone = if (is_error) .@"error" else .success });
    }

    fn index(s: *const Toasts, id: u32) ?usize {
        for (s.items.items, 0..) |t, i| if (t.id == id) return i;
        return null;
    }

    pub fn dismiss(s: *Toasts, id: u32) void {
        const i = s.index(id) orelse return;
        s.gpa.free(s.items.orderedRemove(i).message);
        s.version +%= 1;
    }

    /// Dismisses the newest toast.
    pub fn dismissNotice(s: *Toasts) void {
        if (s.items.items.len > 0) s.dismiss(s.items.items[s.items.items.len - 1].id);
    }

    pub fn pause(s: *Toasts, id: u32) void {
        const i = s.index(id) orelse return;
        s.items.items[i].dismiss_at_ms = null;
    }

    pub fn @"resume"(s: *Toasts, id: u32, now_ms: i64) void {
        const i = s.index(id) orelse return;
        const t = &s.items.items[i];
        t.dismiss_at_ms = now_ms + t.tone.resumeGraceMs();
    }

    /// Removes expired toasts. True when any went.
    pub fn tick(s: *Toasts, now_ms: i64) bool {
        var changed = false;
        var i: usize = 0;
        while (i < s.items.items.len) {
            const t = s.items.items[i];
            if (t.dismiss_at_ms) |at| if (now_ms >= at) {
                s.gpa.free(s.items.orderedRemove(i).message);
                changed = true;
                continue;
            };
            i += 1;
        }
        if (changed) s.version +%= 1;
        return changed;
    }

    /// The newest toast (VeloFiles `notice()`).
    pub fn latest(s: *const Toasts) ?Toast {
        return if (s.items.items.len > 0) s.items.items[s.items.items.len - 1] else null;
    }

    /// The earliest pending dismissal, for scheduling the next frame.
    pub fn nextDeadline(s: *const Toasts) ?i64 {
        var best: ?i64 = null;
        for (s.items.items) |t| if (t.dismiss_at_ms) |at| {
            if (best == null or at < best.?) best = at;
        };
        return best;
    }
};

const testing = std.testing;

test "durations, dedupe, eviction, pause/resume" {
    var s = Toasts.init(testing.allocator);
    defer s.deinit();
    const e = try s.show("boom", 0, .{ .tone = .@"error" });
    _ = try s.show("a", 0, .{});
    _ = try s.show("b", 0, .{ .tone = .warning });
    try testing.expectEqual(@as(?i64, 10_000), s.items.items[0].dismiss_at_ms);
    try testing.expectEqual(@as(?i64, 5_000), s.items.items[2].dismiss_at_ms);
    // Dedupe moves to the end with a fresh timer.
    const again = try s.show("a", 1000, .{});
    try testing.expectEqualStrings("a", s.latest().?.message);
    try testing.expectEqual(@as(?i64, 4_500), s.latest().?.dismiss_at_ms);
    _ = again;
    // A fourth evicts the oldest non-error ("b").
    _ = try s.show("c", 1000, .{ .tone = .info });
    try testing.expectEqual(@as(usize, 3), s.items.items.len);
    try testing.expectEqual(e, s.items.items[0].id);
    try testing.expectEqualStrings("a", s.items.items[1].message);
    s.pause(e);
    try testing.expect(s.tick(5_000));
    try testing.expectEqual(@as(usize, 1), s.items.items.len);
    try testing.expect(!s.tick(50_000));
    s.@"resume"(e, 50_000);
    try testing.expectEqual(@as(?i64, 54_000), s.nextDeadline());
    try testing.expect(s.tick(54_000));
    try testing.expect(s.latest() == null);
}

test "errors are kept over other toasts and dismissNotice drops newest" {
    var s = Toasts.init(testing.allocator);
    defer s.deinit();
    for ([_][]const u8{ "e1", "e2", "e3", "e4" }) |m| _ = try s.notice(m, true, 0);
    try testing.expectEqual(@as(usize, 3), s.items.items.len);
    try testing.expectEqualStrings("e2", s.items.items[0].message);
    s.dismissNotice();
    try testing.expectEqualStrings("e3", s.latest().?.message);
    _ = try s.show("forever", 0, .{ .duration_ms = 0 });
    try testing.expect(s.latest().?.dismiss_at_ms == null);
}
