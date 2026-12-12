//! Compress then browse, read and extract: zip (plain, AES-256,
//! ZipCrypto), tar and tar.gz; checked against independent readers too.
const std = @import("std");
const fs = @import("../fs/fs.zig");
const archive = @import("archive.zig");
const compress = @import("compress.zig");
const zip_write = @import("zip_write.zig");
const zip_read = @import("zip_read.zig");
const st = @import("stream.zig");
const testutil = @import("testutil.zig");

const gpa = testutil.gpa;
const io = testutil.io;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// src/ with a.txt, big.bin (gen 300000), empty.txt, sub/名前.txt, emptydir/.
fn makeTree(t: *testutil.Tmp) !void {
    try t.write("src/a.txt", "alpha\n");
    const big = try testutil.gen(t.a(), 300_000);
    try t.write("src/big.bin", big);
    try t.write("src/empty.txt", "");
    try t.write("src/sub/名前.txt", "unicode name\n");
    try t.mkdir("src/emptydir");
}

fn checkTree(t: *testutil.Tmp, root: []const u8) !void {
    const p = struct {
        fn j(tt: *testutil.Tmp, r: []const u8, s: []const u8) []const u8 {
            return tt.a().dupe(u8, std.mem.concat(tt.a(), u8, &.{ r, "/", s }) catch unreachable) catch unreachable;
        }
    }.j;
    try expectEqualStrings("alpha\n", try t.read(p(t, root, "a.txt")));
    const big = try testutil.gen(t.a(), 300_000);
    try expect(std.mem.eql(u8, big, try t.read(p(t, root, "big.bin"))));
    try expectEqualStrings("", try t.read(p(t, root, "empty.txt")));
    try expectEqualStrings("unicode name\n", try t.read(p(t, root, "sub/名前.txt")));
    try expect(t.isDir(p(t, root, "emptydir")));
}

fn roundTrip(format: fs.types.ArchiveFormat, password: ?[]const u8) !void {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try makeTree(&t);
    try t.mkdir("out");
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();

    const made = try svc.compress(&.{t.path("src")}, t.path("out"), null, format, password);
    defer gpa.free(made);
    try expectEqualStrings(std.fs.path.basename(made), switch (format) {
        .zip => "src.zip",
        .tar => "src.tar",
        .tar_gz => "src.tar.gz",
        else => unreachable,
    });

    // Listing: root holds "src"; src holds the tree, folders included.
    var root = try svc.listArchiveDir(made, "", password);
    defer root.deinit();
    try expect(root.entries.len == 1 and root.entries[0].is_dir);
    try expectEqualStrings("src", root.entries[0].name);
    var inner = try svc.listArchiveDir(made, "src/", password);
    defer inner.deinit();
    const want = [_][]const u8{ "a.txt", "big.bin", "empty.txt", "emptydir", "sub" };
    try std.testing.expectEqual(want.len, inner.entries.len);
    for (want, inner.entries) |w, e| try expectEqualStrings(w, e.name);
    try expect(std.mem.startsWith(u8, inner.entries[0].path, "archive://"));
    try expect(std.mem.endsWith(u8, inner.entries[0].path, "|src/a.txt"));
    try std.testing.expectEqual(@as(u64, 300_000), inner.entries[1].size);
    try expect(std.mem.endsWith(u8, inner.path, "|src"));

    // One entry, limited.
    const got = try svc.readEntry(made, "src/big.bin", 10, password);
    defer gpa.free(got.data);
    try std.testing.expectEqual(@as(u64, 300_000), got.total_size);
    try expectEqualStrings("line 0 lor", got.data);

    // Whole archive into a subfolder.
    const dir = try svc.extract(made, t.path("out"), true, &.{}, .overwrite, password);
    defer gpa.free(dir);
    try expectEqualStrings("src", std.fs.path.basename(dir));
    try checkTree(&t, "out/src/src");
}

test "round trip: zip, tar, tar.gz" {
    try roundTrip(.zip, null);
    try roundTrip(.tar, null);
    try roundTrip(.tar_gz, null);
}

test "round trip: zip with AES-256 password" {
    try roundTrip(.zip, "pässword");
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try makeTree(&t);
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    const made = try svc.compress(&.{t.path("src/a.txt")}, t.root, "Secret.zip", .zip, "pw");
    defer gpa.free(made);
    try expectEqualStrings("Secret.zip", std.fs.path.basename(made));
    // Listing works without the password; reading does not.
    var l = try svc.listArchiveDir(made, "", null);
    l.deinit();
    try expectError(error.PasswordRequired, svc.readEntry(made, "a.txt", 100, null));
    try expectError(error.InvalidPassword, svc.readEntry(made, "a.txt", 100, "nope"));
    try expectError(error.PasswordRequired, svc.extract(made, t.root, true, &.{}, .overwrite, null));
    try expect(!t.exists("Secret"));
    try expectError(error.InvalidPassword, svc.extract(made, t.root, true, &.{}, .overwrite, "nope"));
    try expect(!t.exists("Secret"));
}

test "zip writer: ZipCrypto entries read back" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    const path = t.path("zc.zip");
    {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var z = try zip_write.ZipWriter.init(gpa, io, file, .zipcrypto, "secret", null);
        defer z.deinit();
        try z.addDir("d", 1_700_000_000_000);
        const data = try testutil.gen(t.a(), 20_000);
        var s: st.SliceStream = .{ .data = data };
        try z.addFile("d/g.bin", s.stream(), data.len, 1_700_000_000_000);
        var e: st.SliceStream = .{ .data = "" };
        try z.addFile("e", e.stream(), 0, 0);
        try z.finish();
    }
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const recs = try zip_read.readCentral(t.a(), io, file);
    try std.testing.expectEqual(@as(usize, 3), recs.len);
    try expect(recs[0].is_dir);
    try expectEqualStrings("d/g.bin", recs[1].name);
    try expect(recs[1].encrypted());
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), recs[1].modified_ms);
    const r = try zip_read.openEntry(gpa, io, file, recs[1], "secret");
    defer r.destroy();
    const got = try r.stream().readAlloc(gpa, 1 << 20);
    defer gpa.free(got);
    try expect(std.mem.eql(u8, try testutil.gen(t.a(), 20_000), got));
    try expectError(error.InvalidPassword, zip_read.openEntry(gpa, io, file, recs[1], "wrong"));
}

test "compress target names" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try t.write("doc.txt", "x");
    try t.write("Archive.zip", "taken");
    const one = try compress.validateTarget(gpa, io, &.{t.path("doc.txt")}, t.root, null, .tar_gz);
    defer gpa.free(one);
    try expectEqualStrings("doc.tar.gz", std.fs.path.basename(one));
    const many = try compress.validateTarget(gpa, io, &.{ t.path("doc.txt"), t.path("Archive.zip") }, t.root, null, .zip);
    defer gpa.free(many);
    try expectEqualStrings("Archive (2).zip", std.fs.path.basename(many));
    const named = try compress.validateTarget(gpa, io, &.{t.path("doc.txt")}, t.root, " Mine.ZIP ", .zip);
    defer gpa.free(named);
    try expectEqualStrings("Mine.zip", std.fs.path.basename(named));
    try expectError(error.NameHasSeparator, compress.validateTarget(gpa, io, &.{t.path("doc.txt")}, t.root, "a/b", .zip));
    try expectError(error.NothingToCompress, compress.validateTarget(gpa, io, &.{}, t.root, null, .zip));
    try expectError(error.DestinationNotDirectory, compress.validateTarget(gpa, io, &.{t.path("doc.txt")}, t.path("doc.txt"), null, .zip));
}

test "7z and tar.xz need a tool off Windows" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var t = try testutil.Tmp.init();
    defer t.deinit();
    try t.write("a.txt", "x");
    var svc: archive.Archives = .init(gpa, io);
    defer svc.deinit();
    try expectError(error.Unsupported, svc.compress(&.{t.path("a.txt")}, t.root, null, .seven_z, null));
    try expectError(error.Unsupported, svc.compress(&.{t.path("a.txt")}, t.root, null, .tar_xz, null));
    try expect(!t.exists("a.7z") and !t.exists("a.tar.xz"));
}

test "zip writer: ZIP64 end records for 65536 entries" {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    const path = t.path("many.zip");
    {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var z = try zip_write.ZipWriter.init(gpa, io, file, .none, "", null);
        defer z.deinit();
        var buf: [16]u8 = undefined;
        for (0..65536) |i| {
            var e: st.SliceStream = .{ .data = "" };
            try z.addFile(try std.fmt.bufPrint(&buf, "{d}", .{i}), e.stream(), 0, 0);
        }
        try z.finish();
    }
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const recs = try zip_read.readCentral(t.a(), io, file);
    try std.testing.expectEqual(@as(usize, 65536), recs.len);
    try expectEqualStrings("65535", recs[65535].name);
}
