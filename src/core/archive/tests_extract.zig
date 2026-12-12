//! Extraction from fixtures: 7z and zip methods, zip-slip, conflict
//! inspection and policies, selected entries, the index cache.
const std = @import("std");
const fs = @import("../fs/fs.zig");
const archive = @import("archive.zig");
const index = @import("index.zig");
const testutil = @import("testutil.zig");

const gpa = testutil.gpa;
const io = testutil.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "extract 7z fixtures, plain and encrypted" {
    const cases = [_]struct { name: []const u8, data: []const u8, pw: ?[]const u8 }{
        .{ .name = "lzma2.7z", .data = @embedFile("testdata/lzma2.7z"), .pw = null },
        .{ .name = "bcj_lzma.7z", .data = @embedFile("testdata/bcj_lzma.7z"), .pw = null },
        .{ .name = "aes.7z", .data = @embedFile("testdata/aes.7z"), .pw = "secret" },
        .{ .name = "aes_hdr.7z", .data = @embedFile("testdata/aes_hdr.7z"), .pw = "secret" },
    };
    const note = try testutil.gen(gpa, 5000);
    defer gpa.free(note);
    for (cases) |c| {
        var t = try testutil.Tmp.init();
        defer t.deinit();
        const p = try t.fixture(c.name, c.data);
        var svc: archive.Archives = .init(gpa, io);
        defer svc.deinit();
        var l = try svc.listArchiveDir(p, "", c.pw);
        defer l.deinit();
        const want = [_][]const u8{ "emptydir", "hello.txt", "sub" };
        try expectEqual(want.len, l.entries.len);
        for (want, l.entries) |w, e| try expectEqualStrings(w, e.name);
        const dir = try svc.extract(p, t.root, true, &.{}, .overwrite, c.pw);
        defer gpa.free(dir);
        const stem = c.name[0 .. c.name.len - 3];
        const sub = try std.mem.concat(t.a(), u8, &.{ stem, "/sub/note.md" });
        try expect(std.mem.eql(u8, note, try t.read(sub)));
        try expect(t.isDir(try std.mem.concat(t.a(), u8, &.{ stem, "/emptydir" })));
        try expectEqualStrings("", try t.read(try std.mem.concat(t.a(), u8, &.{ stem, "/sub/empty.txt" })));
        if (c.pw != null) {
            try expectError(error.InvalidPassword, svc.extract(p, t.root, true, &.{}, .overwrite, "wrong"));
            try expect(!t.exists(try std.mem.concat(t.a(), u8, &.{ stem, " (2)" })));
        }
    }
}

test "extract zip fixtures: AES, ZipCrypto, bzip2, LZMA" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    const aes = try t.fixture("aes256.zip", @embedFile("testdata/aes256.zip"));
    try expectError(error.PasswordRequired, svc.extract(aes, t.root, true, &.{}, .overwrite, null));
    const d1 = try svc.extract(aes, t.root, true, &.{}, .overwrite, "secret");
    defer gpa.free(d1);
    try expectEqualStrings("Hello, AES!\n", try t.read("aes256/hello.txt"));
    const zc = try t.fixture("zc.zip", @embedFile("testdata/zc.zip"));
    const d2 = try svc.extract(zc, t.root, true, &.{}, .overwrite, "secret");
    defer gpa.free(d2);
    try expectEqualStrings("Hello, ZipCrypto!\n", try t.read("zc/hello.txt"));
    const bz = try t.fixture("bzip2.zip", @embedFile("testdata/bzip2.zip"));
    const r = try svc.readEntry(bz, "b.txt", 1 << 20, null);
    defer gpa.free(r.data);
    const want = try testutil.gen(gpa, 3000);
    defer gpa.free(want);
    try expect(std.mem.eql(u8, want, r.data));
    const lz = try t.fixture("lzma.zip", @embedFile("testdata/lzma.zip"));
    const r2 = try svc.readEntry(lz, "l.txt", 1 << 20, null);
    defer gpa.free(r2.data);
    try expect(std.mem.eql(u8, want, r2.data));
    try expectError(error.EntryNotFound, svc.readEntry(lz, "nope", 10, null));
}

test "zip-slip entries stop the extraction" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try t.mkdir("dest");
    const p = try t.fixture("slip.zip", @embedFile("testdata/slip.zip"));
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    try expectError(error.UnsafePath, svc.extract(p, t.path("dest"), true, &.{}, .overwrite, null));
    try expect(!t.exists("evil.txt"));
    try expect(!t.exists("dest/slip"));
    try expectError(error.UnsafePath, svc.extract(p, t.path("dest"), false, &.{}, .overwrite, null));
    try expect(!t.exists("evil.txt"));
    // The listing hides the unsafe entry.
    var l = try svc.listArchiveDir(p, "", null);
    defer l.deinit();
    try expectEqual(@as(usize, 1), l.entries.len);
}

test "conflicts: inspect, then skip, keep both and overwrite" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try t.write("src/a.txt", "new a");
    try t.write("src/b.txt", "new b");
    try t.write("src/c.txt", "new c");
    try t.write("src/d/e.txt", "new e");
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    const made = try svc.compress(&.{ t.path("src/a.txt"), t.path("src/b.txt"), t.path("src/c.txt"), t.path("src/d") }, t.root, "pack", .zip, null);
    defer gpa.free(made);

    try t.write("dest/a.txt", "old a");
    try t.write("dest/B.TXT", "old b");
    try t.write("dest/c.txt", "old c");
    try t.mkdir("dest/d");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const items = try svc.inspectExtractConflicts(arena.allocator(), made, t.path("dest"), null);
    const case_insensitive = @import("builtin").os.tag == .windows or @import("builtin").os.tag == .macos;
    try expectEqual(@as(usize, if (case_insensitive) 3 else 2), items.len);
    try expectEqualStrings("a.txt", items[0].relative_path);
    try expect(std.mem.endsWith(u8, items[0].source.path, "|a.txt"));
    try expectEqual(@as(u64, 5), items[0].existing.size);

    const rules = [_]fs.types.ExtractConflictRule{
        .{ .relative_path = "a.txt", .policy = .skip },
        .{ .relative_path = "c.txt", .policy = .keep_both },
    };
    const dir = try svc.extract(made, t.path("dest"), false, &rules, .overwrite, null);
    defer gpa.free(dir);
    try expectEqualStrings("old a", try t.read("dest/a.txt"));
    try expectEqualStrings("old c", try t.read("dest/c.txt"));
    try expectEqualStrings("new c", try t.read("dest/c - Copy.txt"));
    try expectEqualStrings("new e", try t.read("dest/d/e.txt"));
}

test "extract selected entries" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    const p = try t.fixture("lzma2.7z", @embedFile("testdata/lzma2.7z"));
    try t.mkdir("out");
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const written = try svc.extractArchiveEntries(arena.allocator(), p, &.{ "sub", "sub/note.md", "hello.txt" }, t.path("out"), .keep_both, null);
    try expectEqual(@as(usize, 2), written.len);
    try expect(t.exists("out/sub/note.md"));
    try expect(t.exists("out/sub/empty.txt"));
    try expect(t.exists("out/hello.txt"));
    // Again: keep both renames the new copies.
    _ = try svc.extractArchiveEntries(arena.allocator(), p, &.{"hello.txt"}, t.path("out"), .keep_both, null);
    try expect(t.exists("out/hello - Copy.txt"));
    try expectError(error.EntriesNotFound, svc.extractArchiveEntries(arena.allocator(), p, &.{"missing"}, t.path("out"), .overwrite, null));
    try expectError(error.NoEntriesSelected, svc.extractArchiveEntries(arena.allocator(), p, &.{""}, t.path("out"), .overwrite, null));
    try expectError(error.DestinationNotDirectory, svc.extractArchiveEntries(arena.allocator(), p, &.{"hello.txt"}, t.path("out/hello.txt"), .overwrite, null));
}

test "match selected targets" {
    try expectEqualStrings("b/c.txt", archive.matchSelected("a/b/c.txt", "a/b").?);
    try expectEqualStrings("b", archive.matchSelected("a/b/", "a/b").?);
    try expect(archive.matchSelected("a/bc", "a/b") == null);
    try expectEqualStrings("x.txt", archive.matchSelected("x.txt", "x.txt").?);
}

test "plain gz is one entry; the cache follows the file" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try t.write("src/a.txt", "one");
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    const made = try svc.compress(&.{t.path("src/a.txt")}, t.root, null, .tar_gz, null);
    defer gpa.free(made);
    // A .gz that is not a tar: copy the tar.gz to notes.txt.gz.
    try t.write("notes.txt.gz", try t.read("a.tar.gz"));
    var l = try svc.listArchiveDir(t.path("notes.txt.gz"), "", null);
    defer l.deinit();
    try expectEqual(@as(usize, 1), l.entries.len);
    try expectEqualStrings("notes.txt", l.entries[0].name);

    const ix1 = try index.acquire(gpa, io, &svc.cache, made, null);
    defer ix1.release();
    const ix2 = try index.acquire(gpa, io, &svc.cache, made, null);
    defer ix2.release();
    try expect(ix1 == ix2);
    try t.write("src/b.txt", "two");
    const again = try svc.compress(&.{ t.path("src/a.txt"), t.path("src/b.txt") }, t.root, "a.tar.gz", .tar_gz, null);
    defer gpa.free(again);
    try expectEqualStrings("a (2).tar.gz", std.fs.path.basename(again));
    try expectError(error.ArchiveNotFound, svc.listArchiveDir(t.path("missing.zip"), "", null));
    try expectError(error.EntryNotFound, svc.listArchiveDir(made, "nope", null));
}
