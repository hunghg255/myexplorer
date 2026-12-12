//! Tests: the copy engine's edge cases. A move across drives whose source
//! removal fails part way keeps the completed destination (nothing is
//! rolled back into data loss); folders with symlinks (also a loop to a
//! parent) are copied with the links as links.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");
const copy = @import("copy.zig");
const u = @import("testutil.zig");

const Io = std.Io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Deletes `<path>/a.txt`, then fails as a locked file would.
fn partialRemove(io: Io, path: []const u8) anyerror!void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const a = try std.fmt.bufPrint(&buf, "{s}{s}a.txt", .{ path, std.fs.path.sep_str });
    try Io.Dir.cwd().deleteFile(io, a);
    return error.AccessDenied;
}

fn tree(t: *u.Tmp, root: []const u8) !void {
    try t.write(try std.mem.concat(t.a(), u8, &.{ root, "/a.txt" }), "A");
    try t.write(try std.mem.concat(t.a(), u8, &.{ root, "/b.txt" }), "B");
    try t.write(try std.mem.concat(t.a(), u8, &.{ root, "/sub/c.txt" }), "C");
}

fn noBackupLeft(t: *u.Tmp, sub: []const u8) !void {
    var dir = try Io.Dir.cwd().openDir(u.io, t.path(sub), .{ .iterate = true });
    defer dir.close(u.io);
    var it = dir.iterate();
    while (try it.next(u.io)) |e| try expect(!std.mem.startsWith(u8, e.name, ".velofiles_replace_tmp_"));
}

test "cross-drive move with overwrite keeps the copy when the source delete fails" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try tree(&t, "src/dir");
    try t.write("dst/dir/old.txt", "old");
    var ctl: copy.Control = .{ .io = u.io, .force_copy = true, .remove_hook = partialRemove };
    var buf: [copy.chunk_size]u8 = undefined;
    try std.testing.expectError(error.SourceNotRemoved, copy.transferOne(u.gpa, u.io, t.path("src/dir"), t.path("dst"), .move, .overwrite, 0, &buf, &ctl));
    try expectEqual(@as(?anyerror, error.AccessDenied), ctl.remove_error);
    // The destination is the complete new copy; the old one is gone.
    try expectEqualStrings("A", try t.read("dst/dir/a.txt"));
    try expectEqualStrings("B", try t.read("dst/dir/b.txt"));
    try expectEqualStrings("C", try t.read("dst/dir/sub/c.txt"));
    try expect(!t.exists("dst/dir/old.txt"));
    try noBackupLeft(&t, "dst");
    // What could not be deleted stays at the source; nothing is lost.
    try expect(!t.exists("src/dir/a.txt"));
    try expectEqualStrings("B", try t.read("src/dir/b.txt"));
}

test "cross-drive move without overwrite keeps the copy when the source delete fails" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try tree(&t, "src/dir");
    try t.mkdir("dst");
    var ctl: copy.Control = .{ .io = u.io, .force_copy = true, .remove_hook = partialRemove };
    var buf: [copy.chunk_size]u8 = undefined;
    try std.testing.expectError(error.SourceNotRemoved, copy.transferOne(u.gpa, u.io, t.path("src/dir"), t.path("dst"), .move, .keep_both, 0, &buf, &ctl));
    try expectEqualStrings("A", try t.read("dst/dir/a.txt"));
    try expectEqualStrings("C", try t.read("dst/dir/sub/c.txt"));
    try expect(t.exists("src/dir/b.txt"));
}

test "a copy failure with overwrite still restores the old destination" {
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("dst/f.txt", "old");
    try t.mkdir("src");
    var ctl: copy.Control = .{ .io = u.io, .force_copy = true };
    var buf: [copy.chunk_size]u8 = undefined;
    // The source vanished: the copy fails before anything is committed.
    try std.testing.expectError(error.FileNotFound, copy.executeTarget(u.gpa, u.io, t.path("src/f.txt"), t.path("dst/f.txt"), t.path("dst"), .move, true, 0, &buf, &ctl));
    try expectEqualStrings("old", try t.read("dst/f.txt"));
    try noBackupLeft(&t, "dst");
}

const Wait = struct {
    t: *fs.Transfers,
    id: fs.JobId,
    arena: std.mem.Allocator,
    last: ?fs.TransferProgress = null,

    fn done(w: *Wait) bool {
        const p = (w.t.poll(w.id, w.arena) catch return false) orelse return true;
        w.last = p;
        return p.state == .done or p.state == .failed or p.state == .cancelled;
    }
};

test "transfer job reports a partial cross-drive move as failed with the reason" {
    u.startJobs();
    defer u.stopJobs();
    var t = try u.Tmp.init();
    defer t.deinit();
    try tree(&t, "src/dir");
    try t.write("dst/dir/old.txt", "old");
    var transfers: fs.Transfers = .init(u.gpa, u.io);
    defer transfers.deinit();
    const items = [_]fs.TransferPlanItem{.{ .source = t.path("src/dir"), .policy = .overwrite }};
    const id = try transfers.start(&items, t.path("dst"), .move, .{ .force_copy = true, .remove_hook = partialRemove });
    defer transfers.release(id);
    var w: Wait = .{ .t = &transfers, .id = id, .arena = t.a() };
    try u.waitFor(&w, Wait.done);
    const p = w.last.?;
    try expectEqual(fs.JobState.failed, p.state);
    try expect(std.mem.indexOf(u8, p.error_message.?, "could not finish removing the source") != null);
    try expect(std.mem.indexOf(u8, p.error_message.?, "Access is denied.") != null);
    try expectEqualStrings("A", try t.read("dst/dir/a.txt"));
    try expect(t.exists("src/dir/b.txt"));
}

fn linkTarget(t: *u.Tmp, sub: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(u.io, t.path(sub), &buf);
    return t.a().dupe(u8, buf[0..n]);
}

test "folder copy makes symlinks again as links, a loop to a parent included" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // needs the symlink privilege
    var t = try u.Tmp.init();
    defer t.deinit();
    try t.write("src/dir/f.txt", "F");
    try t.write("outside.txt", "O");
    try Io.Dir.cwd().symLink(u.io, "..", t.path("src/dir/up"), .{ .is_directory = true });
    try Io.Dir.cwd().symLink(u.io, ".", t.path("src/dir/self"), .{ .is_directory = true });
    try Io.Dir.cwd().symLink(u.io, t.path("outside.txt"), t.path("src/dir/file_link"), .{});
    try Io.Dir.cwd().symLink(u.io, "missing", t.path("src/dir/dangling"), .{});

    // Measuring does not follow the loops either.
    try expectEqual(@as(u64, 1), try copy.measure(u.io, t.path("src/dir"), null));

    var buf: [copy.chunk_size]u8 = undefined;
    var ctl: copy.Control = .{ .io = u.io };
    try copy.copyTree(u.gpa, u.io, t.path("src/dir"), t.path("dst"), &buf, &ctl);
    try expectEqualStrings("F", try t.read("dst/f.txt"));
    try expectEqualStrings("..", try linkTarget(&t, "dst/up"));
    try expectEqualStrings(".", try linkTarget(&t, "dst/self"));
    try expectEqualStrings(t.path("outside.txt"), try linkTarget(&t, "dst/file_link"));
    try expectEqualStrings("missing", try linkTarget(&t, "dst/dangling"));
    try expectEqual(@as(u32, 0), ctl.skipped_links.load(.monotonic));

    // A move across drives carries the links too, and removes the source
    // without touching what the links point at.
    var mctl: copy.Control = .{ .io = u.io, .force_copy = true };
    try copy.movePath(u.gpa, u.io, t.path("src/dir"), t.path("moved"), 0, &buf, &mctl);
    try expectEqualStrings("..", try linkTarget(&t, "moved/up"));
    try expect(!t.exists("src/dir"));
    try expectEqualStrings("O", try t.read("outside.txt"));
}
