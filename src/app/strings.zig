//! Small string helpers the app state shares: ASCII case folding, trims,
//! owned copies of file entries. Pure, no I/O.
const std = @import("std");
const types = @import("../core/fs/types.zig");

pub const Allocator = std.mem.Allocator;
pub const FileEntry = types.FileEntry;

pub const ws = " \t\r\n";

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, ws);
}

pub fn trimSeps(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, "\\/");
}

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

pub fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(haystack, needle);
}

pub fn endsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(haystack, needle);
}

pub fn lower(gpa: Allocator, s: []const u8) ![]u8 {
    return std.ascii.allocLowerString(gpa, s);
}

pub fn lastSep(s: []const u8) ?usize {
    return std.mem.findLastAny(u8, s, "\\/");
}

/// Replaces `slot` with an owned copy of `value`, freeing the old string.
pub fn set(gpa: Allocator, slot: *[]const u8, value: []const u8) !void {
    const copy = try gpa.dupe(u8, value);
    gpa.free(slot.*);
    slot.* = copy;
}

/// Frees every string of a list and the list itself (left empty).
pub fn freeList(gpa: Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |s| gpa.free(s);
    list.deinit(gpa);
    list.* = .empty;
}

pub fn freeSlices(gpa: Allocator, list: []const []const u8) void {
    for (list) |s| gpa.free(s);
    gpa.free(list);
}

pub fn dupeList(gpa: Allocator, src: []const []const u8) ![]const []const u8 {
    const out = try gpa.alloc([]const u8, src.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |s| gpa.free(s);
        gpa.free(out);
    }
    for (src) |s| {
        out[n] = try gpa.dupe(u8, s);
        n += 1;
    }
    return out;
}

/// A copy of `e` whose strings `gpa` owns; free with `freeEntry`.
pub fn cloneEntry(gpa: Allocator, e: FileEntry) !FileEntry {
    const name = try gpa.dupe(u8, e.name);
    errdefer gpa.free(name);
    const path = try gpa.dupe(u8, e.path);
    errdefer gpa.free(path);
    const ext = try gpa.dupe(u8, e.extension);
    var out = e;
    out.name = name;
    out.path = path;
    out.extension = ext;
    return out;
}

pub fn freeEntry(gpa: Allocator, e: FileEntry) void {
    gpa.free(e.name);
    gpa.free(e.path);
    gpa.free(e.extension);
}

/// Text before the last '.', unless the name is a dotfile or a folder.
pub fn splitName(name: []const u8, is_dir: bool) struct { stem: []const u8, ext: []const u8 } {
    if (is_dir) return .{ .stem = name, .ext = "" };
    const dot = std.mem.findLast(u8, name, ".") orelse return .{ .stem = name, .ext = "" };
    if (dot == 0) return .{ .stem = name, .ext = "" };
    return .{ .stem = name[0..dot], .ext = name[dot..] };
}

/// A test entry with the given name, under `dir`.
pub fn testEntry(comptime dir: []const u8, comptime name: []const u8, comptime is_dir: bool) FileEntry {
    const ext = comptime blk: {
        const s = splitName(name, is_dir).ext;
        break :blk if (s.len > 0) s[1..] else "";
    };
    return .{
        .name = name,
        .path = dir ++ "\\" ++ name,
        .is_dir = is_dir,
        .is_hidden = false,
        .size = 0,
        .modified_ms = 1,
        .extension = ext,
        .kind = if (is_dir) .folder else .document,
    };
}

test "split and clone" {
    const t = std.testing;
    try t.expectEqualStrings("archive.tar", splitName("archive.tar.gz", false).stem);
    try t.expectEqualStrings(".gitignore", splitName(".gitignore", false).stem);
    try t.expectEqualStrings("v1.2", splitName("v1.2", true).stem);
    const e = testEntry("C:\\d", "a.txt", false);
    try t.expectEqualStrings("C:\\d\\a.txt", e.path);
    try t.expectEqualStrings("txt", e.extension);
    const c = try cloneEntry(t.allocator, e);
    defer freeEntry(t.allocator, c);
    try t.expectEqualStrings("a.txt", c.name);
    try t.expect(containsIgnoreCase("Hello World", "WORLD"));
    try t.expectEqualStrings("C:\\x", trimSeps("C:\\x\\\\"));
}
