//! Usage counts that boost search ranking (Rust `index.rs` MRU): keys are
//! trimmed lowercase paths; a used item gains `min(count, 20) * 35 + 80`.
//! Persisted by the app as `explorer.quicksearch.mru.v1`:
//! `[{"path":"c:\\x","count":3}, ...]`, the 120 most used.
const std = @import("std");
const types = @import("types.zig");
const lower = @import("lower.zig");
const Allocator = std.mem.Allocator;

pub const max_persisted = 120;

pub const Mru = struct {
    gpa: Allocator,
    counts: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn init(gpa: Allocator) Mru {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Mru) void {
        var it = m.counts.keyIterator();
        while (it.next()) |k| m.gpa.free(k.*);
        m.counts.deinit(m.gpa);
    }

    fn slot(m: *Mru, path: []const u8) Allocator.Error!?*u32 {
        const t = std.mem.trim(u8, path, &std.ascii.whitespace);
        if (t.len == 0) return null;
        const key = try lower.lowerAlloc(m.gpa, t);
        const gop = m.counts.getOrPut(m.gpa, key) catch |e| {
            m.gpa.free(key);
            return e;
        };
        if (gop.found_existing) m.gpa.free(key) else gop.value_ptr.* = 0;
        return gop.value_ptr;
    }

    /// One more use of `path` (Rust `record_usage`).
    pub fn record(m: *Mru, path: []const u8) Allocator.Error!void {
        const s = (try m.slot(path)) orelse return;
        s.* +|= 1;
    }

    /// Loads saved counts, keeping the larger of saved and live (Rust `hydrate_mru`).
    pub fn hydrate(m: *Mru, entries: []const types.MruEntry) Allocator.Error!void {
        for (entries) |e| {
            if (e.count == 0) continue;
            const s = (try m.slot(e.path)) orelse continue;
            s.* = @max(s.*, e.count);
        }
    }

    pub fn count(m: *const Mru, path: []const u8) u32 {
        var buf: [2048]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = lower.lowerAlloc(fba.allocator(), path) catch return 0;
        return m.counts.get(key) orelse 0;
    }

    /// The ranking bonus of `path` (Rust `mru_boost`; the path is not trimmed).
    pub fn boost(m: *const Mru, path: []const u8) i32 {
        const c = m.count(path);
        if (c == 0) return 0;
        return @as(i32, @intCast(@min(c, 20))) * 35 + 80;
    }

    pub fn clone(m: *const Mru, gpa: Allocator) Allocator.Error!Mru {
        var out: Mru = .init(gpa);
        errdefer out.deinit();
        var it = m.counts.iterator();
        while (it.next()) |e| {
            const key = try gpa.dupe(u8, e.key_ptr.*);
            out.counts.put(gpa, key, e.value_ptr.*) catch |err| {
                gpa.free(key);
                return err;
            };
        }
        return out;
    }

    const Pair = struct { key: []const u8, n: u32 };

    fn moreUsed(_: void, a: Pair, b: Pair) bool {
        if (a.n != b.n) return a.n > b.n;
        return std.mem.order(u8, a.key, b.key) == .lt;
    }

    /// The top 120 as `[{"path","count"}]` JSON, most used first.
    pub fn save(m: *const Mru, gpa: Allocator) Allocator.Error![]u8 {
        var pairs: std.ArrayList(Pair) = try .initCapacity(gpa, m.counts.count());
        defer pairs.deinit(gpa);
        var it = m.counts.iterator();
        while (it.next()) |e| pairs.appendAssumeCapacity(.{ .key = e.key_ptr.*, .n = e.value_ptr.* });
        std.mem.sort(Pair, pairs.items, {}, moreUsed);
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        var w: std.json.Stringify = .{ .writer = &aw.writer };
        w.beginArray() catch return error.OutOfMemory;
        for (pairs.items[0..@min(pairs.items.len, max_persisted)]) |p| {
            w.write(.{ .path = p.key, .count = p.n }) catch return error.OutOfMemory;
        }
        w.endArray() catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }

    /// Parses saved JSON into entries (in `arena`); broken input gives none.
    pub fn parseSaved(arena: Allocator, text: []const u8) []types.MruEntry {
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return &.{};
        if (root != .array) return &.{};
        var out: std.ArrayList(types.MruEntry) = .empty;
        for (root.array.items) |e| {
            if (e != .object) continue;
            const p = e.object.get("path") orelse continue;
            const c = e.object.get("count") orelse continue;
            if (p != .string) continue;
            const n: u32 = switch (c) {
                .integer => |i| if (i <= 0) continue else @intCast(@min(i, std.math.maxInt(u32))),
                .float => |f| if (!(f >= 1)) continue else @intFromFloat(@min(@floor(f), 4e9)),
                else => continue,
            };
            out.append(arena, .{ .path = p.string, .count = n }) catch return out.items;
        }
        return out.items;
    }
};

const testing = std.testing;

test "mru record, hydrate, boost and persistence format" {
    var m: Mru = .init(testing.allocator);
    defer m.deinit();
    try m.record("  C:\\Tools\\App.exe ");
    try m.record("c:\\tools\\app.exe");
    try m.record("   ");
    try testing.expectEqual(@as(u32, 2), m.count("C:\\TOOLS\\APP.EXE"));
    try testing.expectEqual(@as(i32, 2 * 35 + 80), m.boost("C:\\Tools\\App.exe"));
    try testing.expectEqual(@as(i32, 0), m.boost("C:\\other"));
    try m.hydrate(&.{ .{ .path = "C:\\Tools\\App.exe", .count = 1 }, .{ .path = "D:\\x", .count = 40 }, .{ .path = "E:\\zero", .count = 0 } });
    try testing.expectEqual(@as(u32, 2), m.count("c:\\tools\\app.exe"));
    try testing.expectEqual(@as(i32, 20 * 35 + 80), m.boost("d:\\X"));
    try testing.expectEqual(@as(u32, 0), m.count("e:\\zero"));

    const json = try m.save(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("[{\"path\":\"d:\\\\x\",\"count\":40},{\"path\":\"c:\\\\tools\\\\app.exe\",\"count\":2}]", json);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const back = Mru.parseSaved(arena.allocator(), json);
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqualStrings("d:\\x", back[0].path);
    try testing.expectEqual(@as(u32, 40), back[0].count);
    try testing.expectEqual(@as(usize, 0), Mru.parseSaved(arena.allocator(), "{broken").len);
    var c = try m.clone(testing.allocator);
    defer c.deinit();
    try testing.expectEqual(@as(u32, 40), c.count("D:\\x"));
}
