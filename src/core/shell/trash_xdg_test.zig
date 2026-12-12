//! Tests: the freedesktop.org Trash in a temp data folder. Same-named
//! items get unique names and never replace each other; each has its
//! `.trashinfo`; listing and restore use it.
const std = @import("std");
const builtin = @import("builtin");
const xdg = @import("trash_xdg.zig");
const trash_list = @import("trash_list.zig");
const trash_job = @import("trash_job.zig");
const fs = @import("../fs/fs.zig");
const types = @import("types.zig");

const Io = std.Io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Env = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    base: []const u8,
    root: []const u8,

    fn init() !Env {
        var e: Env = .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}), .base = "", .root = "" };
        const a = e.arena.allocator();
        e.base = try e.tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        e.root = try fs.joinPath(a, e.base, "data/Trash");
        return e;
    }

    fn deinit(e: *Env) void {
        e.tmp.cleanup();
        e.arena.deinit();
    }

    fn path(e: *Env, sub: []const u8) []const u8 {
        return fs.joinPath(e.arena.allocator(), e.base, sub) catch @panic("oom");
    }

    fn write(e: *Env, sub: []const u8, data: []const u8) !void {
        const p = e.path(sub);
        if (std.fs.path.dirname(p)) |d| try Io.Dir.cwd().createDirPath(std.testing.io, d);
        try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = p, .data = data });
    }

    fn read(e: *Env, p: []const u8) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(std.testing.io, p, e.arena.allocator(), .limited(1 << 20));
    }
};

test "trashing the same name twice keeps both, each with its trashinfo" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var e = try Env.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const io = std.testing.io;
    try e.write("work dir/data.csv", "first");
    const r1 = try trash_job.trashEntriesIn(a, io, e.root, &.{e.path("work dir/data.csv")});
    try expectEqual(@as(u32, 1), r1.ok);
    try e.write("work dir/data.csv", "second");
    const r2 = try trash_job.trashEntriesIn(a, io, e.root, &.{e.path("work dir/data.csv")});
    try expectEqual(@as(u32, 1), r2.ok);
    try expect(!fs.exists(io, e.path("work dir/data.csv")));

    try expectEqualStrings("first", try e.read(e.path("data/Trash/files/data.csv")));
    try expectEqualStrings("second", try e.read(e.path("data/Trash/files/data.2.csv")));
    const info = try e.read(e.path("data/Trash/info/data.2.csv.trashinfo"));
    try expect(std.mem.startsWith(u8, info, "[Trash Info]\nPath="));
    // The space is percent-encoded; the date has the spec's form.
    try expect(std.mem.indexOf(u8, info, "/work%20dir/data.csv\n") != null);
    try expect(std.mem.indexOf(u8, info, "\nDeletionDate=") != null);

    var items: std.ArrayList(types.TrashItem) = .empty;
    try xdg.list(a, io, e.root, &items);
    try expectEqual(@as(usize, 2), items.items.len);
    for (items.items) |it| {
        try expectEqualStrings("data.csv", it.name);
        try expectEqualStrings(e.path("work dir/data.csv"), it.original_path);
        try expectEqualStrings(e.path("work dir"), it.original_dir);
        try expect(it.deleted_ms > 0);
    }

    // Restore goes back to where it came from (a free name when taken),
    // and the info file goes with it.
    const second = e.path("data/Trash/files/data.2.csv");
    const rr = try trash_list.restoreIn(a, io, e.root, &.{second});
    try expectEqual(@as(u32, 1), rr.ok);
    try expectEqualStrings("second", try e.read(e.path("work dir/data.csv")));
    try expect(!fs.exists(io, e.path("data/Trash/info/data.2.csv.trashinfo")));
    const rr2 = try trash_list.restoreIn(a, io, e.root, &.{e.path("data/Trash/files/data.csv")});
    try expectEqual(@as(u32, 1), rr2.ok);
    try expectEqualStrings("first", try e.read(e.path("work dir/data - Restored.csv")));
}

test "restore recreates a missing folder; delete and empty drop info files" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var e = try Env.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const io = std.testing.io;
    try e.write("gone/deep/x.txt", "x");
    try e.write("y.txt", "y");
    try e.write("z.txt", "z");
    _ = try trash_job.trashEntriesIn(a, io, e.root, &.{ e.path("gone/deep/x.txt"), e.path("y.txt"), e.path("z.txt") });
    try Io.Dir.cwd().deleteTree(io, e.path("gone"));
    _ = try trash_list.restoreIn(a, io, e.root, &.{e.path("data/Trash/files/x.txt")});
    try expectEqualStrings("x", try e.read(e.path("gone/deep/x.txt")));

    const d = try trash_list.deleteIn(a, io, e.root, &.{e.path("data/Trash/files/y.txt")});
    try expectEqual(@as(u32, 1), d.ok);
    try expect(!fs.exists(io, e.path("data/Trash/info/y.txt.trashinfo")));
    try expect(fs.exists(io, e.path("data/Trash/info/z.txt.trashinfo")));
    try expect((try xdg.empty(a, io, e.root)) == null);
    try expect(!fs.exists(io, e.path("data/Trash/files/z.txt")));
    try expect(!fs.exists(io, e.path("data/Trash/info/z.txt.trashinfo")));
}

test "trashinfo text round-trips" {
    const a = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const text = try xdg.infoText(arena.allocator(), "/home/u/a b%/ü.txt", 1_700_000_000);
    try expect(std.mem.indexOf(u8, text, "Path=/home/u/a%20b%25/%C3%BC.txt\n") != null);
    try expect(std.mem.indexOf(u8, text, "DeletionDate=2023-11-14T22:13:20\n") != null);
    const info = (try xdg.parseInfo(arena.allocator(), text)).?;
    try expectEqualStrings("/home/u/a b%/ü.txt", info.path);
    if (builtin.os.tag != .windows) try expectEqual(@as(i64, 1_700_000_000_000), info.deleted_ms);
    try expect((try xdg.parseInfo(arena.allocator(), "[Other]\nPath=/x\n")) == null);
}
