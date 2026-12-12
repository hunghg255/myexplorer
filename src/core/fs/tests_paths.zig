//! Tests: path segments, parents, keys, names, unique naming.
const std = @import("std");
const paths = @import("paths.zig");
const u = @import("testutil.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectSegments(style: paths.Style, path: []const u8, want: []const [2][]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(u.gpa);
    defer arena.deinit();
    const segs = try paths.pathSegmentsStyle(arena.allocator(), style, path);
    try expectEqual(want.len, segs.len);
    for (want, segs) |w, s| {
        try expectEqualStrings(w[0], s.label);
        try expectEqualStrings(w[1], s.path);
    }
}

test "path segments: posix" {
    try expectSegments(.posix, "/home/me/docs", &.{ .{ "/", "/" }, .{ "home", "/home" }, .{ "me", "/home/me" }, .{ "docs", "/home/me/docs" } });
    try expectSegments(.posix, "/", &.{.{ "/", "/" }});
    try expectSegments(.posix, "/a//b/./c/", &.{ .{ "/", "/" }, .{ "a", "/a" }, .{ "b", "/a/b" }, .{ "c", "/a/b/c" } });
    try expectSegments(.posix, "rel/x", &.{ .{ "rel", "rel" }, .{ "x", "rel/x" } });
    try expectSegments(.posix, ".", &.{.{ ".", "." }});
    try expectSegments(.posix, "", &.{});
}

test "path segments: windows" {
    try expectSegments(.windows, "C:\\Users\\me", &.{ .{ "C:", "C:\\" }, .{ "Users", "C:\\Users" }, .{ "me", "C:\\Users\\me" } });
    try expectSegments(.windows, "C:\\", &.{.{ "C:", "C:\\" }});
    try expectSegments(.windows, "D:/data/x", &.{ .{ "D:", "D:\\" }, .{ "data", "D:\\data" }, .{ "x", "D:\\data\\x" } });
    try expectSegments(.windows, "\\\\srv\\share\\dir", &.{ .{ "\\\\srv\\share", "\\\\srv\\share\\" }, .{ "dir", "\\\\srv\\share\\dir" } });
    try expectSegments(.windows, "C:rel", &.{.{ "rel", "C:rel" }});
}

test "parent dir" {
    try expectEqualStrings("/a", paths.parentDirStyle(.posix, "/a/b").?);
    try expectEqualStrings("/", paths.parentDirStyle(.posix, "/a").?);
    try expect(paths.parentDirStyle(.posix, "/") == null);
    try expect(paths.parentDirStyle(.posix, "a") == null);
    try expectEqualStrings("C:\\", paths.parentDirStyle(.windows, "C:\\a").?);
    try expectEqualStrings("C:\\a", paths.parentDirStyle(.windows, "C:\\a\\b").?);
    try expect(paths.parentDirStyle(.windows, "C:\\") == null);
}

test "normalize path keys" {
    const k1 = try paths.normalizePathKeyStyle(u.gpa, .windows, "  C:/Users/Me/Docs\\\\ ");
    defer u.gpa.free(k1);
    try expectEqualStrings("c:\\users\\me\\docs", k1);
    const k2 = try paths.normalizePathKeyStyle(u.gpa, .windows, "C:\\");
    defer u.gpa.free(k2);
    try expectEqualStrings("c:\\", k2);
    const k3 = try paths.normalizePathKeyStyle(u.gpa, .posix, "/Home/Me//");
    defer u.gpa.free(k3);
    try expectEqualStrings("/Home/Me", k3);
    const k4 = try paths.normalizePathKeyStyle(u.gpa, .posix, "/");
    defer u.gpa.free(k4);
    try expectEqualStrings("/", k4);
    const k5 = try paths.normalizePathKeyStyle(u.gpa, .posix, "   ");
    defer u.gpa.free(k5);
    try expectEqualStrings("", k5);
}

test "keys under a prefix" {
    try expect(paths.keyIsUnder(.windows, "c:\\a\\b", "c:\\a"));
    try expect(paths.keyIsUnder(.windows, "c:\\a", "c:\\a"));
    try expect(!paths.keyIsUnder(.windows, "c:\\ab", "c:\\a"));
    try expect(paths.keyIsUnder(.posix, "/a/b", "/a"));
    try expect(!paths.keyIsUnder(.posix, "/ab", "/a"));
}

test "path starts with, component-wise" {
    try expect(paths.pathStartsWithStyle(.posix, "/a/b/c", "/a/b"));
    try expect(paths.pathStartsWithStyle(.posix, "/a/b", "/a/b/"));
    try expect(!paths.pathStartsWithStyle(.posix, "/a/bc", "/a/b"));
    try expect(!paths.pathStartsWithStyle(.posix, "/a", "/a/b"));
    try expect(paths.pathStartsWithStyle(.windows, "C:\\Data\\X", "c:\\data"));
    try expect(!paths.pathStartsWithStyle(.windows, "C:\\Database", "C:\\Data"));
}

test "listing path keeps roots" {
    try expectEqualStrings("C:\\", paths.normalizeListingPath("C:\\"));
    try expectEqualStrings("/", paths.normalizeListingPath("/"));
    try expectEqualStrings("/home/me", paths.normalizeListingPath("/home/me//"));
    try expectEqualStrings("C:\\Users", paths.normalizeListingPath("C:\\Users\\"));
}

test "supported archives" {
    for ([_][]const u8{ "a.zip", "A.ZIP", "x.3mf", "b.7z", "c.tar", "c.tar.gz", "c.tgz", "d.gz", "e.tar.bz2", "e.tbz2", "f.tar.xz", "f.txz", "g.tar.zst", "g.tzst", "h.rar" }) |p| {
        try expect(paths.isSupportedArchive(p));
    }
    for ([_][]const u8{ "a.txt", "zip", "a.bz2", "a.xz", "a.zst" }) |p| try expect(!paths.isSupportedArchive(p));
}

test "entry names" {
    try paths.validateEntryNameStyle(.windows, "report_2026.pdf");
    try std.testing.expectError(error.NameEmpty, paths.validateEntryNameStyle(.posix, ""));
    try std.testing.expectError(error.NameInvalid, paths.validateEntryNameStyle(.posix, ".."));
    try std.testing.expectError(error.NameHasSeparator, paths.validateEntryNameStyle(.posix, "a/b"));
    try std.testing.expectError(error.NameHasSeparator, paths.validateEntryNameStyle(.posix, "a\\b"));
    try paths.validateEntryNameStyle(.posix, "a:b");
    try std.testing.expectError(error.NameHasInvalidChars, paths.validateEntryNameStyle(.windows, "a:b"));
    try std.testing.expectError(error.NameHasInvalidChars, paths.validateEntryNameStyle(.windows, "foo*bar"));
    try std.testing.expectError(error.NameHasInvalidChars, paths.validateEntryNameStyle(.windows, "tab\there"));
    try std.testing.expectError(error.NameTrailingSpaceOrPeriod, paths.validateEntryNameStyle(.windows, "name."));
    try std.testing.expectError(error.NameReserved, paths.validateEntryNameStyle(.windows, "CON.txt"));
    try std.testing.expectError(error.NameReserved, paths.validateEntryNameStyle(.windows, "lpt9"));
    try std.testing.expectError(error.NameReserved, paths.validateEntryNameStyle(.windows, "nul .tar.gz"));
    try paths.validateEntryNameStyle(.windows, "COM0");
    try paths.validateEntryNameStyle(.windows, "CONSOLE");
}

test "copy names" {
    const cases = [_][3][]const u8{
        .{ "report.pdf", "report - Copy.pdf", "report - Copy (2).pdf" },
        .{ "Makefile", "Makefile - Copy", "Makefile - Copy (2)" },
        .{ "a.tar.gz", "a.tar - Copy.gz", "a.tar - Copy (2).gz" },
        .{ ".bashrc", ".bashrc - Copy", ".bashrc - Copy (2)" },
        .{ "keep.", "keep. - Copy", "keep. - Copy (2)" },
    };
    for (cases) |c| {
        const one = try paths.copyName(u.gpa, c[0], 1);
        defer u.gpa.free(one);
        try expectEqualStrings(c[1], one);
        const two = try paths.copyName(u.gpa, c[0], 2);
        defer u.gpa.free(two);
        try expectEqualStrings(c[2], two);
    }
}

test "unique destinations skip taken names" {
    var t = try u.Tmp.init();
    defer t.deinit();
    const d1 = try paths.uniqueDestination(u.gpa, u.io, t.root, "a.txt", null);
    defer u.gpa.free(d1);
    try expectEqualStrings(t.path("a.txt"), d1);
    try t.write("a.txt", "x");
    try t.write("a - Copy.txt", "x");
    const d2 = try paths.uniqueDestination(u.gpa, u.io, t.root, "a.txt", null);
    defer u.gpa.free(d2);
    try expectEqualStrings(t.path("a - Copy (2).txt"), d2);
    // Reserved (claimed but not yet written) names count as taken.
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    defer taken.deinit(u.gpa);
    const lower = try std.ascii.allocLowerString(t.a(), d2);
    try taken.put(u.gpa, lower, {});
    const d3 = try paths.uniqueDestination(u.gpa, u.io, t.root, "a.txt", &taken);
    defer u.gpa.free(d3);
    try expectEqualStrings(t.path("a - Copy (3).txt"), d3);
}
