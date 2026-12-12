//! Address bar autocomplete (VeloFiles' pathAutocomplete.ts): draft parsing,
//! folder/drive/recent suggestions, Tab completion.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const FileEntry = types.FileEntry;
const Allocator = std.mem.Allocator;

pub const Drive = struct { path: []const u8, label: []const u8 };

pub const Draft = union(enum) {
    /// No separator yet: drives and recent places, `prefix` lowercased (owned).
    drives: []u8,
    /// `dir` and `prefix` are owned.
    dir: struct { dir: []u8, prefix: []u8 },

    pub fn deinit(d: Draft, gpa: Allocator) void {
        switch (d) {
            .drives => |p| gpa.free(p),
            .dir => |x| {
                gpa.free(x.dir);
                gpa.free(x.prefix);
            },
        }
    }
};

pub const Kind = enum { folder, drive, recent };
/// Strings point into the inputs of the filter functions.
pub const Suggestion = struct { label: []const u8, path: []const u8, kind: Kind, detail: []const u8 = "" };

/// `path` with exactly one trailing backslash.
pub fn ensureTrailingSep(gpa: Allocator, path: []const u8) ![]u8 {
    const clean = str.trimSeps(path);
    if (clean.len == 0) return gpa.dupe(u8, "\\");
    return gpa.print("{s}\\", .{clean});
}

/// Splits the draft into its folder and the child prefix being typed.
pub fn parseDraft(gpa: Allocator, raw: []const u8) !Draft {
    const norm = try gpa.dupe(u8, std.mem.trimStart(u8, raw, str.ws));
    defer gpa.free(norm);
    for (norm) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    const last = std.mem.findLast(u8, norm, "\\") orelse return .{ .drives = try str.lower(gpa, norm) };
    const raw_dir = norm[0..last];
    const prefix = try gpa.dupe(u8, norm[last + 1 ..]);
    errdefer gpa.free(prefix);
    const is_drive = raw_dir.len == 2 and std.ascii.isAlphabetic(raw_dir[0]) and raw_dir[1] == ':';
    const dir = if (is_drive) try gpa.print("{s}\\", .{raw_dir}) else if (raw_dir.len == 0) try gpa.dupe(u8, "\\") else try gpa.dupe(u8, raw_dir);
    return .{ .dir = .{ .dir = dir, .prefix = prefix } };
}

fn byName(_: void, a: FileEntry, b: FileEntry) bool {
    return std.ascii.orderIgnoreCase(a.name, b.name) == .lt;
}

/// Subfolders matching `prefix`: prefix matches first, then substring matches, by name.
pub fn filterDirs(gpa: Allocator, entries: []const FileEntry, prefix: []const u8, limit: usize) ![]Suggestion {
    const p = str.trim(prefix);
    var starts: std.ArrayList(FileEntry) = .empty;
    defer starts.deinit(gpa);
    var contains: std.ArrayList(FileEntry) = .empty;
    defer contains.deinit(gpa);
    for (entries) |e| {
        if (!e.is_dir) continue;
        if (p.len == 0 or str.startsWithIgnoreCase(e.name, p)) {
            try starts.append(gpa, e);
        } else if (str.containsIgnoreCase(e.name, p)) {
            try contains.append(gpa, e);
        }
    }
    std.mem.sort(FileEntry, starts.items, {}, byName);
    std.mem.sort(FileEntry, contains.items, {}, byName);
    var out: std.ArrayList(Suggestion) = .empty;
    errdefer out.deinit(gpa);
    for ([_][]const FileEntry{ starts.items, contains.items }) |list| for (list) |e| {
        if (out.items.len >= limit) break;
        try out.append(gpa, .{ .label = e.name, .path = e.path, .kind = .folder });
    };
    return out.toOwnedSlice(gpa);
}

/// Drives, then recent places, matching `prefix`; de-duplicated by path.
pub fn filterDrivesAndRecent(gpa: Allocator, drives: []const Drive, recent: []const []const u8, prefix: []const u8, limit: usize) ![]Suggestion {
    const p = str.trim(prefix);
    var out: std.ArrayList(Suggestion) = .empty;
    errdefer out.deinit(gpa);
    for (drives) |d| {
        const label = if (d.label.len > 0) d.label else d.path;
        if (p.len == 0 or str.containsIgnoreCase(d.path, p) or str.containsIgnoreCase(label, p))
            try pushUnique(gpa, &out, .{ .label = label, .path = d.path, .kind = .drive, .detail = d.path });
        if (out.items.len >= limit) return out.toOwnedSlice(gpa);
    }
    for (recent) |r| {
        const title = paths.folderTitle(r);
        if (p.len == 0 or str.containsIgnoreCase(r, p) or str.containsIgnoreCase(title, p))
            try pushUnique(gpa, &out, .{ .label = title, .path = r, .kind = .recent, .detail = r });
        if (out.items.len >= limit) break;
    }
    return out.toOwnedSlice(gpa);
}

fn pushUnique(gpa: Allocator, out: *std.ArrayList(Suggestion), s: Suggestion) !void {
    for (out.items) |o| if (str.eqlIgnoreCase(str.trimSeps(o.path), str.trimSeps(s.path))) return;
    try out.append(gpa, s);
}

/// The new draft after Tab: the selected or only suggestion, else the longest
/// common prefix of matching folders, else the first suggestion.
pub fn tabCompletion(gpa: Allocator, raw: []const u8, sugg: []const Suggestion, selected: ?usize) !?[]u8 {
    if (sugg.len == 0) return null;
    if (selected) |i| if (i < sugg.len) return try ensureTrailingSep(gpa, sugg[i].path);
    if (sugg.len == 1) return try ensureTrailingSep(gpa, sugg[0].path);
    const d = try parseDraft(gpa, raw);
    defer d.deinit(gpa);
    if (d == .dir) {
        const pre = d.dir.prefix;
        var first: ?[]const u8 = null;
        var len: usize = 0;
        var count: usize = 0;
        for (sugg) |s| {
            if (s.kind != .folder or !str.startsWithIgnoreCase(s.label, pre)) continue;
            count += 1;
            if (first) |f| {
                len = @min(len, s.label.len);
                while (len > 0 and !str.eqlIgnoreCase(f[0..len], s.label[0..len])) len -= 1;
            } else {
                first = s.label;
                len = s.label.len;
            }
        }
        if (count > 1 and len > pre.len) {
            const base = try ensureTrailingSep(gpa, d.dir.dir);
            defer gpa.free(base);
            return try gpa.print("{s}{s}", .{ base, first.?[0..len] });
        }
    }
    return try ensureTrailingSep(gpa, sugg[0].path);
}

test "pathAutocomplete.test.tsx" {
    const t = std.testing;
    const gpa = t.allocator;
    const a = try parseDraft(gpa, "C:");
    defer a.deinit(gpa);
    try t.expectEqualStrings("c:", a.drives);
    const b = try parseDraft(gpa, "C:\\");
    defer b.deinit(gpa);
    try t.expectEqualStrings("C:\\", b.dir.dir);
    try t.expectEqualStrings("", b.dir.prefix);
    const c = try parseDraft(gpa, "F:\\repos\\nsh");
    defer c.deinit(gpa);
    try t.expectEqualStrings("F:\\repos", c.dir.dir);
    try t.expectEqualStrings("nsh", c.dir.prefix);

    const entries = [_]FileEntry{
        str.testEntry("F:\\root", "alpha-file.txt", false),
        str.testEntry("F:\\root", "alpha-two", true),
        str.testEntry("F:\\root", "alpha-one", true),
        str.testEntry("F:\\root", "beta-alpha", true),
    };
    const matched = try filterDirs(gpa, &entries, "alp", 10);
    defer gpa.free(matched);
    try t.expectEqual(@as(usize, 3), matched.len);
    for ([_][]const u8{ "alpha-one", "alpha-two", "beta-alpha" }, matched) |w, s| try t.expectEqualStrings(w, s.label);

    const c1 = (try tabCompletion(gpa, "F:\\root\\alp", matched, null)).?;
    defer gpa.free(c1);
    try t.expectEqualStrings("F:\\root\\alpha-", c1);
    const unique = try filterDirs(gpa, &entries, "bet", 10);
    defer gpa.free(unique);
    const c2 = (try tabCompletion(gpa, "F:\\root\\bet", unique, null)).?;
    defer gpa.free(c2);
    try t.expectEqualStrings("F:\\root\\beta-alpha\\", c2);
    const c3 = (try tabCompletion(gpa, "F:\\root\\alp", matched, 1)).?;
    defer gpa.free(c3);
    try t.expectEqualStrings("F:\\root\\alpha-two\\", c3);
}

test "drives and recent" {
    const t = std.testing;
    const gpa = t.allocator;
    const drives = [_]Drive{ .{ .path = "C:\\", .label = "System" }, .{ .path = "D:\\", .label = "" } };
    const s = try filterDrivesAndRecent(gpa, &drives, &.{ "C:\\", "C:\\Work\\proj" }, "", 10);
    defer gpa.free(s);
    try t.expectEqual(@as(usize, 3), s.len);
    try t.expectEqualStrings("proj", s[2].label);
    const w = try filterDrivesAndRecent(gpa, &drives, &.{"C:\\Work\\proj"}, "pro", 10);
    defer gpa.free(w);
    try t.expectEqual(@as(usize, 1), w.len);
}
