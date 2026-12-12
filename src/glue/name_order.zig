//! The OS's file name order (Windows: logical numbers + Pinyin, through
//! core/shell's nameSortRanks): ranked in the listing job, kept per pane,
//! and handed to app/ordering as its `NameOrder`. Names without a rank
//! (no OS order, or a listing not ranked) use the natural order.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const Os = @import("os.zig").Os;
const Allocator = std.mem.Allocator;

/// Ranks of a listing's names (in the job's arena); null without OS order.
pub fn rank(o: Os, a: Allocator, listing: anyerror!fs.Listing) ?[]u32 {
    const f = o.nameSortRanks orelse return null;
    const l = listing catch return null;
    if (l.entries.len < 2) return null;
    const names = a.alloc([]const u8, l.entries.len) catch return null;
    for (l.entries, names) |e, *n| n.* = e.name;
    const r = f(o.ctx, a, names) catch return null;
    return if (r.len == names.len) r else null;
}

pub const Ranks = struct {
    gpa: Allocator,
    map: std.AutoHashMapUnmanaged(u64, u32) = .empty,

    pub fn init(gpa: Allocator) Ranks {
        return .{ .gpa = gpa };
    }

    pub fn deinit(r: *Ranks) void {
        r.map.deinit(r.gpa);
    }

    /// The ranks of `entries` (null: natural order).
    pub fn set(r: *Ranks, entries: []const fs.FileEntry, ranks: ?[]const u32) void {
        r.map.clearRetainingCapacity();
        const list = ranks orelse return;
        if (list.len != entries.len) return;
        r.map.ensureTotalCapacity(r.gpa, @intCast(entries.len)) catch return;
        for (entries, list) |e, k| r.map.putAssumeCapacity(std.hash.Wyhash.hash(0, e.name), k);
    }

    pub fn order(r: *const Ranks) app.ordering.NameOrder {
        if (r.map.count() == 0) return .{};
        return .{ .ctx = r, .cmp = cmp };
    }

    fn cmp(ctx: ?*const anyopaque, a: []const u8, b: []const u8) std.math.Order {
        const r: *const Ranks = @ptrCast(@alignCast(ctx.?));
        const ra = r.map.get(std.hash.Wyhash.hash(0, a));
        const rb = r.map.get(std.hash.Wyhash.hash(0, b));
        if (ra != null and rb != null) return std.math.order(ra.?, rb.?);
        return app.natural.order(a, b);
    }
};

test "an OS order replaces the natural one" {
    const t = std.testing;
    const S = struct {
        // Reverse alphabetical, to tell it from the natural order.
        fn ranks(_: ?*anyopaque, a: Allocator, names: []const []const u8) anyerror![]u32 {
            const out = try a.alloc(u32, names.len);
            for (names, out) |n, *o| {
                var k: u32 = 0;
                for (names) |m| {
                    if (std.mem.order(u8, m, n) == .gt) k += 1;
                }
                o.* = k;
            }
            return out;
        }
    };
    var o = Os.none;
    o.nameSortRanks = S.ranks;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]fs.FileEntry{
        .{ .name = "a", .path = "/a", .is_dir = false, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = "", .kind = .file },
        .{ .name = "b", .path = "/b", .is_dir = false, .is_hidden = false, .size = 0, .modified_ms = 0, .extension = "", .kind = .file },
    };
    const listing: fs.Listing = .{ .arena = .init(t.allocator), .path = "/", .entries = @constCast(&entries) };
    defer {
        var l = listing;
        l.arena.deinit();
    }
    const r = rank(o, a, listing).?;
    var ranks = Ranks.init(t.allocator);
    defer ranks.deinit();
    ranks.set(&entries, r);
    const no = ranks.order();
    try t.expectEqual(std.math.Order.gt, no.cmp(no.ctx, "a", "b"));
    try t.expect(rank(Os.none, a, listing) == null);
    ranks.set(&entries, null);
    try t.expectEqual(std.math.Order.lt, ranks.order().cmp(null, "a", "b"));
}
