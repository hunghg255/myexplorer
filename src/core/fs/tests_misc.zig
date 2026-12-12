//! Tests: properties, SHA-256, watcher bookkeeping.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");
const u = @import("testutil.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "inspectProperties of a file and of a folder" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("box/a.txt", "hello");
    try t.write("box/sub/b.txt", "abc");
    try t.mkdir("box/sub/empty");
    const a = t.a();

    const f = try fs.inspectProperties(a, u.io, t.path("box/a.txt"));
    try expectEqualStrings("a.txt", f.name);
    try expectEqualStrings(t.path("box"), f.parent_path);
    try expect(!f.is_dir);
    try expectEqual(@as(u64, 5), f.total_bytes);
    try expectEqual(@as(u64, 1), f.file_count);
    try expectEqual(@as(u64, 0), f.folder_count);
    try expect(f.modified_ms > 0);
    try expect(!f.is_readonly);

    const d = try fs.inspectProperties(a, u.io, t.path("box"));
    try expect(d.is_dir);
    try expectEqual(@as(u64, 8), d.total_bytes);
    try expectEqual(@as(u64, 2), d.file_count);
    try expectEqual(@as(u64, 2), d.folder_count);

    try t.write(".dot", "");
    try expect((try fs.inspectProperties(a, u.io, t.path(".dot"))).is_hidden);
    try std.testing.expectError(error.FileNotFound, fs.inspectProperties(a, u.io, t.path("missing")));
}

test "computeSha256 gives lowercase hex" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("abc.txt", "abc");
    try t.write("empty", "");
    const h = try fs.computeSha256(u.io, t.path("abc.txt"));
    try expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &h);
    const e = try fs.computeSha256(u.io, t.path("empty"));
    try expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", &e);
    // A file larger than one 64 KiB read.
    const big = try t.a().alloc(u8, 200_000);
    @memset(big, 'a');
    try t.write("big", big);
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(big, &want, .{});
    const got = try fs.computeSha256(u.io, t.path("big"));
    try expectEqualStrings(&std.fmt.bytesToHex(want, .lower), &got);
}

test "watcher keeps one watch per key and drains changes" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.mkdir("a/b");
    try t.mkdir("c");
    var w = try fs.Watcher.init(u.gpa, u.io);
    defer w.deinit();
    if (builtin.os.tag == .windows) return error.SkipZigTest; // real watchers need the app's workers

    const c_slash = try std.mem.concat(t.a(), u8, &.{ t.path("c"), &.{std.fs.path.sep} });
    try w.setWatchedDirs(&.{ t.path("a"), t.path("a/b"), t.path("c"), c_slash, "  " });
    try expectEqual(@as(usize, 3), w.watchedCount());
    const key_a = try fs.normalizePathKey(u.gpa, t.path("a"));
    defer u.gpa.free(key_a);
    try expect(w.isWatching(key_a));

    try w.setWatchedDirs(&.{ t.path("a"), t.path("a/b") });
    try expectEqual(@as(usize, 2), w.watchedCount());

    try expectEqual(@as(usize, 0), (try w.takeDirChanges(t.a())).len);
    w.markDirty(key_a);
    w.markDirty(key_a);
    const changes = try w.takeDirChanges(t.a());
    try expectEqual(@as(usize, 1), changes.len);
    try expectEqualStrings(key_a, changes[0]);
    try expectEqual(@as(usize, 0), (try w.takeDirChanges(t.a())).len);

    w.unwatchUnder(&.{t.path("a")});
    try expectEqual(@as(usize, 0), w.watchedCount());

    try w.setWatchedDirs(&.{t.path("c")});
    w.markDirty(key_a);
    w.stopAll();
    try expectEqual(@as(usize, 0), w.watchedCount());
    try expectEqual(@as(usize, 0), (try w.takeDirChanges(t.a())).len);
}

test "deleteEntries stops watchers under the deleted folder" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.mkdir("gone/inner");
    try t.mkdir("stay");
    var w = try fs.Watcher.init(u.gpa, u.io);
    defer w.deinit();
    try w.setWatchedDirs(&.{ t.path("gone/inner"), t.path("stay") });
    _ = try fs.deleteEntries(u.io, &.{t.path("gone")}, &w);
    try expectEqual(@as(usize, 1), w.watchedCount());
}
