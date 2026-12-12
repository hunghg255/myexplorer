//! Tests of ordering.zig (ported from VeloFiles' format.test.tsx).
const std = @import("std");
const t = std.testing;
const ordering = @import("ordering.zig");
const format = @import("format.zig");
const str = @import("strings.zig");
const FileEntry = @import("../core/fs/types.zig").FileEntry;

fn mk(name: []const u8, is_dir: bool, size: u64, modified: i64) FileEntry {
    var e = str.testEntry("F:\\root", "x", false);
    e.name = name;
    e.path = name;
    e.is_dir = is_dir;
    e.size = size;
    e.modified_ms = modified;
    e.extension = if (is_dir) "" else if (std.mem.findLast(u8, name, ".")) |i| name[i + 1 ..] else "";
    e.kind = if (is_dir) .folder else .document;
    return e;
}

fn names(list: []const FileEntry, buf: [][]const u8) [][]const u8 {
    for (list, 0..) |e, i| buf[i] = e.name;
    return buf[0..list.len];
}

fn expectNames(list: []const FileEntry, want: []const []const u8) !void {
    try t.expectEqual(want.len, list.len);
    for (want, list) |w, e| try t.expectEqualStrings(w, e.name);
}

const Sizes = struct {
    fn get(_: *const anyopaque, e: FileEntry) ?u64 {
        if (std.mem.eql(u8, e.name, "small-dir")) return 100;
        if (std.mem.eql(u8, e.name, "large-dir")) return 4096;
        return null;
    }
};

test "sorts folders by calculated size while keeping uncached folders ordered" {
    var entries = [_]FileEntry{
        mk("unknown-dir", true, 0, 1),
        mk("small-dir", true, 0, 1),
        mk("large-dir", true, 0, 1),
        mk("file.txt", false, 500, 1),
    };
    const lookup: ordering.SizeLookup = .{ .ctx = &entries, .get = Sizes.get };
    ordering.sort(&entries, .{ .sort_key = .size, .sort_dir = .desc, .folder_size = lookup });
    try expectNames(&entries, &.{ "file.txt", "large-dir", "small-dir", "unknown-dir" });
    ordering.sort(&entries, .{ .sort_key = .size, .sort_dir = .asc, .folder_size = lookup });
    try expectNames(&entries, &.{ "unknown-dir", "small-dir", "large-dir", "file.txt" });

    var dated = [_]FileEntry{
        mk("older-dir", true, 0, 100),
        mk("newer-dir", true, 0, 200),
        mk("older.exe", false, 0, 300),
        mk("newest.exe", false, 0, 500),
    };
    ordering.sort(&dated, .{ .sort_key = .modified, .sort_dir = .desc });
    try expectNames(&dated, &.{ "newest.exe", "older.exe", "newer-dir", "older-dir" });
    ordering.sort(&dated, .{ .sort_key = .modified, .sort_dir = .asc });
    try expectNames(&dated, &.{ "older-dir", "newer-dir", "older.exe", "newest.exe" });

    var desk = [_]FileEntry{
        mk("file10.txt", false, 0, 1),
        mk("file2.txt", false, 0, 1),
        mk("Visual Studio Code.lnk", false, 0, 1),
        mk("Visual Studio 2022.lnk", false, 0, 1),
    };
    ordering.sort(&desk, .{});
    try expectNames(&desk, &.{ "file2.txt", "file10.txt", "Visual Studio 2022.lnk", "Visual Studio Code.lnk" });
}

test "groups entries like Windows Explorer" {
    const gpa = t.allocator;
    const day = format.day_ms;
    const now = format.localMidnightMs(format.daysFromCivil(2026, 12, 6), 0) + 14 * 3_600_000;
    var docs = mk("Docs", true, 0, now - 1000);
    docs.kind = .folder;
    var zebra = mk("zebra.png", false, 5_000_000, now - 400 * day);
    zebra.kind = .image;
    const entries = [_]FileEntry{
        docs,
        mk("01-intro.md", false, 0, now - day),
        mk("alpha.txt", false, 4096, now - 2 * day),
        mk("notes.txt", false, 500_000, now - 20 * day),
        zebra,
        mk("中文.txt", false, 200_000_000, 0),
    };
    const base: ordering.Options = .{ .now_ms = now };

    var none = try ordering.group(gpa, &entries, base, null);
    defer none.deinit();
    try t.expectEqual(@as(usize, 0), none.groups.len);

    const Case = struct { by: ordering.GroupBy, dir: ?ordering.SortDir, want: []const []const u8 };
    const cases = [_]Case{
        .{ .by = .name, .dir = null, .want = &.{ "0–9", "A–H", "I–P", "Q–Z", "Other" } },
        .{ .by = .name, .dir = .desc, .want = &.{ "Other", "Q–Z", "I–P", "A–H", "0–9" } },
        .{ .by = .modified, .dir = .asc, .want = &.{ "Unspecified", "A long time ago", "Last month", "Earlier this week", "Yesterday", "Today" } },
        .{ .by = .kind, .dir = null, .want = &.{ "Folder", "MD File", "PNG File", "TXT File" } },
        .{ .by = .size, .dir = null, .want = &.{ "Unspecified", "Empty (0 B)", "Tiny (0 – 16 KB)", "Small (16 KB – 1 MB)", "Medium (1 MB – 128 MB)", "Large (128 MB – 1 GB)" } },
        .{ .by = .modified, .dir = null, .want = &.{ "Today", "Yesterday", "Earlier this week", "Last month", "A long time ago", "Unspecified" } },
    };
    for (cases) |c| {
        var o = base;
        o.group_by = c.by;
        var g = try ordering.group(gpa, &entries, o, c.dir);
        defer g.deinit();
        try t.expectEqual(c.want.len, g.groups.len);
        for (c.want, g.groups) |w, gr| try t.expectEqualStrings(w, gr.id.label());
        var total: usize = 0;
        for (g.groups) |gr| total += g.groupItems(gr).len;
        try t.expectEqual(entries.len, total);
    }
}

test "orderEntries filters, sorts, and flattens groups" {
    const gpa = t.allocator;
    const entries = [_]FileEntry{
        mk("b.txt", false, 1, 1),
        mk("Alpha", true, 0, 1),
        mk("a.txt", false, 1, 1),
        mk("zz.md", false, 1, 1),
    };
    var r = try ordering.orderEntries(gpa, &entries, " .TXT ", .{});
    defer r.deinit();
    try expectNames(r.entries, &.{ "a.txt", "b.txt" });
    var g = try ordering.orderEntries(gpa, &entries, "", .{ .group_by = .name, .sort_dir = .desc });
    defer g.deinit();
    try expectNames(g.entries, &.{ "zz.md", "b.txt", "a.txt", "Alpha" });
    var buf: [8][]const u8 = undefined;
    _ = names(g.entries, &buf);
}

test "date bucket boundaries" {
    const d = format.day_ms;
    // 2026-12-06 is a Sunday; week starts Monday 2026-12-01... (Monday is Nov 30).
    const today = format.localMidnightMs(format.daysFromCivil(2026, 12, 6), 60);
    const now = today + 10 * 3_600_000;
    try t.expectEqual(ordering.ModifiedBucket.today, ordering.modifiedBucket(today, now, 60));
    try t.expectEqual(ordering.ModifiedBucket.yesterday, ordering.modifiedBucket(today - 1, now, 60));
    try t.expectEqual(ordering.ModifiedBucket.earlier_this_week, ordering.modifiedBucket(today - 6 * d, now, 60));
    try t.expectEqual(ordering.ModifiedBucket.last_week, ordering.modifiedBucket(today - 6 * d - 1, now, 60));
    try t.expectEqual(ordering.ModifiedBucket.last_month, ordering.modifiedBucket(today - 13 * d - 1, now, 60));
    try t.expectEqual(ordering.ModifiedBucket.earlier_this_year, ordering.modifiedBucket(today - 60 * d, now, 60));
    try t.expectEqual(ordering.ModifiedBucket.long_time_ago, ordering.modifiedBucket(today - 400 * d, now, 60));
    try t.expectEqual(ordering.SizeBucket.tiny, ordering.sizeBucket(mk("a", false, 16 * 1024, 1), null));
    try t.expectEqual(ordering.SizeBucket.small, ordering.sizeBucket(mk("a", false, 16 * 1024 + 1, 1), null));
    try t.expectEqual(ordering.SizeBucket.huge, ordering.sizeBucket(mk("a", false, 1 << 31, 1), null));
}
