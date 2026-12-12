//! Tests of folder_sizes.zig.
const std = @import("std");
const t = std.testing;
const fsz = @import("folder_sizes.zig");
const str = @import("strings.zig");
const FakeBackend = @import("fake_backend.zig").FakeBackend;

fn dir(comptime p: []const u8, modified: i64) @import("../core/fs/types.zig").FileEntry {
    var e = str.testEntry("C:\\", p, true);
    e.path = p;
    e.modified_ms = modified;
    return e;
}

test "calculate, poll, cache validity, invalidate" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    try fake.add("C:\\a", true, 0);
    try fake.add("C:\\a\\x", false, 10);
    try fake.add("C:\\a\\sub", true, 0);
    try fake.add("C:\\a\\sub\\y", false, 5);
    const b = fake.backendIface();
    var s = fsz.FolderSizes.init(t.allocator);
    defer s.deinit(b);

    try s.calculate(b, &.{ dir("C:\\a", 7), dir("C:\\A\\", 7), dir("C:\\a\\sub", 3) }, .{ .channel = "left" });
    try t.expect(s.busy());
    try t.expect(s.isCalculating("c:\\a"));
    try t.expect(try s.poll(b));
    try t.expect(!s.busy());
    try t.expect(!s.isCalculating("C:\\a"));
    const c = s.sizeFor("C:\\A\\", 7).?;
    try t.expectEqual(@as(u64, 15), c.bytes);
    try t.expectEqual(@as(u64, 2), c.file_count);
    try t.expect(s.sizeFor("C:\\a", 8) == null);
    try t.expect(s.sizeFor("C:\\a", null) != null);

    // Cached with the same time: nothing starts.
    try s.calculate(b, &.{dir("C:\\a", 7)}, .{});
    try t.expect(!s.busy());
    try s.calculate(b, &.{dir("C:\\a", 7)}, .{ .force = true });
    try t.expect(s.busy());
    s.cancelChannel(b, "manual");
    try t.expect(!s.busy() and !s.isCalculating("C:\\a"));

    s.invalidateDir("C:\\a");
    try t.expect(s.sizeFor("C:\\a\\sub", null) == null);
    try t.expect(s.sizeFor("C:\\a", null) == null);
}

test "lru cap" {
    var fake = FakeBackend.init(t.allocator);
    defer fake.deinit();
    const b = fake.backendIface();
    var s = fsz.FolderSizes.init(t.allocator);
    defer s.deinit(b);
    var names: [fsz.max_cache_entries + 5][12]u8 = undefined;
    var entries: [fsz.max_cache_entries + 5]@import("../core/fs/types.zig").FileEntry = undefined;
    for (&names, &entries, 0..) |*n, *e, i| {
        const p = std.fmt.bufPrint(n, "C:\\d{d}", .{i}) catch unreachable;
        e.* = dir("C:\\x", 1);
        e.path = p;
    }
    try s.calculate(b, &entries, .{});
    _ = try s.poll(b);
    try t.expectEqual(@as(usize, fsz.max_cache_entries), s.cache.count());
    try t.expect(s.sizeFor("C:\\d0", null) == null);
    try t.expect(s.sizeFor("C:\\d2004", null) != null);
    s.clearCache();
    try t.expectEqual(@as(usize, 0), s.cache.count());
}
