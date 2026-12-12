//! 7z fixtures (made by py7zr, see testdata/gen_fixtures.py).
const std = @import("std");
const sevenz = @import("sevenz.zig");
const decode = @import("sevenz_decode.zig");
const testutil = @import("testutil.zig");

const gpa = testutil.gpa;
const io = testutil.io;

fn readFile(a: sevenz.Archive, file: std.Io.File, f: sevenz.File, password: ?[]const u8) ![]u8 {
    if (!f.has_stream) return gpa.alloc(u8, 0);
    const folder = a.folders[f.folder];
    const fr = try decode.openFolder(gpa, io, file, folder, a.pack_offsets[folder.first_pack], a.pack_sizes[folder.first_pack], password);
    defer fr.destroy();
    try fr.stream().skip(f.offset);
    const out = try gpa.alloc(u8, @intCast(f.size));
    errdefer gpa.free(out);
    try fr.stream().readAll(out);
    if (f.crc) |c| if (std.hash.Crc32.hash(out) != c) return error.ChecksumMismatch;
    return out;
}

fn check(name: []const u8, data: []const u8, password: ?[]const u8) !void {
    var t = try testutil.Tmp.init();
    defer t.deinit();
    const p = try t.fixture(name, data);
    var file = try std.Io.Dir.cwd().openFile(io, p, .{});
    defer file.close(io);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = try sevenz.open(arena.allocator(), gpa, io, file, password);
    const note = try testutil.gen(gpa, 5000);
    defer gpa.free(note);
    var seen: usize = 0;
    for (a.files) |f| {
        if (std.mem.eql(u8, f.name, "emptydir")) {
            try std.testing.expect(f.is_dir);
            seen += 1;
            continue;
        }
        try std.testing.expect(!f.is_dir);
        const got = try readFile(a, file, f, password);
        defer gpa.free(got);
        if (std.mem.eql(u8, f.name, "hello.txt")) {
            try std.testing.expectEqualStrings("Hello, 7z!\n", got);
        } else if (std.mem.eql(u8, f.name, "sub/note.md")) {
            try std.testing.expectEqualSlices(u8, note, got);
        } else if (std.mem.eql(u8, f.name, "sub/empty.txt")) {
            try std.testing.expectEqual(@as(usize, 0), got.len);
        } else return error.TestUnexpectedResult;
        seen += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), seen);
}

test "7z: lzma2, bcj+lzma, copy, bzip2, deflate" {
    try check("lzma2.7z", @embedFile("testdata/lzma2.7z"), null);
    try check("bcj_lzma.7z", @embedFile("testdata/bcj_lzma.7z"), null);
    try check("copy.7z", @embedFile("testdata/copy.7z"), null);
    try check("bzip2.7z", @embedFile("testdata/bzip2.7z"), null);
    try check("deflate.7z", @embedFile("testdata/deflate.7z"), null);
}

test "7z: aes with plain and encrypted headers" {
    try check("aes.7z", @embedFile("testdata/aes.7z"), "secret");
    try check("aes_hdr.7z", @embedFile("testdata/aes_hdr.7z"), "secret");
    try std.testing.expectError(error.PasswordRequired, check("aes_hdr.7z", @embedFile("testdata/aes_hdr.7z"), null));
    try std.testing.expectError(error.InvalidPassword, check("aes_hdr.7z", @embedFile("testdata/aes_hdr.7z"), "wrong"));
    try std.testing.expectError(error.PasswordRequired, check("aes.7z", @embedFile("testdata/aes.7z"), null));
}
