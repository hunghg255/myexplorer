//! `archive://<archive>|<inner>` virtual folders (VeloFiles' archivePath.ts).
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const Allocator = std.mem.Allocator;

pub const prefix = types.virtual.archive;
pub const sep = types.virtual.archive_sep;

const browsable = [_][]const u8{
    ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".zip", ".7z",   ".3mf",
    ".tar",    ".tgz",     ".tbz2",   ".txz",     ".tzst", ".rar",
};
const stem_exts = browsable ++ [_][]const u8{ ".gz", ".bz2", ".xz" };

/// An archive that opens as a virtual folder.
pub fn isBrowsable(path: []const u8) bool {
    const t = str.trim(path);
    for (browsable) |ext| if (str.endsWithIgnoreCase(t, ext)) return true;
    return false;
}

pub fn is3mf(path: []const u8) bool {
    return str.endsWithIgnoreCase(str.trim(path), ".3mf");
}

/// `data.tar.gz` -> `data` (compound extensions, never empty).
pub fn stemName(file_name: []const u8) []const u8 {
    const t = str.trim(file_name);
    for (stem_exts) |ext| {
        if (str.endsWithIgnoreCase(t, ext) and t.len > ext.len) {
            const s = str.trim(t[0 .. t.len - ext.len]);
            return if (s.len > 0) s else t;
        }
    }
    return t;
}

/// The folder name of "Extract to “name\”", clamped to `max_chars` code points with `…`.
pub fn extractFolderName(gpa: Allocator, file_name: []const u8, max_chars: usize) ![]u8 {
    const clean = stemName(file_name);
    const n = std.unicode.utf8CountCodepoints(clean) catch clean.len;
    if (n <= max_chars) return gpa.dupe(u8, clean);
    const keep = @max(1, max_chars -| 1);
    var it = std.unicode.Utf8View.initUnchecked(clean).iterator();
    var i: usize = 0;
    while (i < keep) : (i += 1) _ = it.nextCodepointSlice();
    return gpa.print("{s}…", .{clean[0..it.i]});
}

pub fn isView(path: []const u8) bool {
    return std.mem.startsWith(u8, path, prefix);
}

/// Inner path with `/` separators, no leading or trailing `/` (`\` accepted).
pub fn normalizeInner(gpa: Allocator, inner: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, inner);
    for (out) |*c| if (c.* == '\\') {
        c.* = '/';
    };
    const t = std.mem.trim(u8, out, "/");
    std.mem.copyForwards(u8, out, t);
    return gpa.realloc(out, t.len);
}

/// `archive://<archive>` or `archive://<archive>|<inner>`.
pub fn viewPath(gpa: Allocator, archive: []const u8, inner: []const u8) ![]u8 {
    const clean = str.trim(archive);
    const ni = try normalizeInner(gpa, inner);
    defer gpa.free(ni);
    if (ni.len == 0) return gpa.print("{s}{s}", .{ prefix, clean });
    return gpa.print("{s}{s}{c}{s}", .{ prefix, clean, sep, ni });
}

pub const Parsed = struct {
    archive: []const u8,
    /// Owned by the caller of `parse` (normalized).
    inner: []u8,

    pub fn deinit(p: Parsed, gpa: Allocator) void {
        gpa.free(p.inner);
    }
};

/// Splits an archive view path; `archive` points into `path`.
pub fn parse(gpa: Allocator, path: []const u8) !?Parsed {
    if (!isView(path)) return null;
    const rest = path[prefix.len..];
    if (rest.len == 0) return null;
    const i = std.mem.findScalar(u8, rest, sep) orelse
        return .{ .archive = rest, .inner = try gpa.alloc(u8, 0) };
    if (i == 0) return null;
    return .{ .archive = rest[0..i], .inner = try normalizeInner(gpa, rest[i + 1 ..]) };
}

/// Up from an archive view: inner parent, then archive root, then `host_parent`.
pub fn parentView(gpa: Allocator, path: []const u8, host_parent: ?[]const u8) !?[]u8 {
    const p = (try parse(gpa, path)) orelse return null;
    defer p.deinit(gpa);
    if (p.inner.len > 0) {
        const slash = std.mem.findLast(u8, p.inner, "/");
        const parent_inner = if (slash) |s| p.inner[0..s] else "";
        return try viewPath(gpa, p.archive, parent_inner);
    }
    return if (host_parent) |h| try gpa.dupe(u8, h) else null;
}

pub const Crumb = struct { label: []const u8, path: []u8 };

/// Host folders, then the archive, then inner folders. Labels point into
/// the inputs; every `path` is owned (free with `freeCrumbs`).
pub fn breadcrumbs(gpa: Allocator, archive: []const u8, inner: []const u8, host: []const types.PathSegment) ![]Crumb {
    var out: std.ArrayList(Crumb) = .empty;
    errdefer freeCrumbList(gpa, &out);
    for (host) |h| try out.append(gpa, .{ .label = h.label, .path = try gpa.dupe(u8, h.path) });
    const clean = str.trim(archive);
    const name = if (str.lastSep(clean)) |i| (if (i + 1 < clean.len) clean[i + 1 ..] else clean) else clean;
    try out.append(gpa, .{ .label = name, .path = try viewPath(gpa, clean, "") });
    const t = std.mem.trim(u8, inner, "/\\");
    var it = std.mem.tokenizeAny(u8, t, "/\\");
    while (it.next()) |part| {
        const end = it.index;
        try out.append(gpa, .{ .label = part, .path = try viewPath(gpa, clean, t[0..end]) });
    }
    return out.toOwnedSlice(gpa);
}

fn freeCrumbList(gpa: Allocator, list: *std.ArrayList(Crumb)) void {
    for (list.items) |c| gpa.free(c.path);
    list.deinit(gpa);
}

pub fn freeCrumbs(gpa: Allocator, crumbs: []Crumb) void {
    for (crumbs) |c| gpa.free(c.path);
    gpa.free(crumbs);
}

test "archivePath.test.tsx" {
    const t = std.testing;
    const gpa = t.allocator;
    try t.expect(isBrowsable("F:\\models\\part.3MF"));
    for ([_][]const u8{ "data.7z", "data.tar.gz", "data.tgz", "data.tar.bz2", "data.tar.xz", "data.tar.zst", "data.rar" }) |n|
        try t.expect(isBrowsable(n));
    try t.expect(!isBrowsable("F:\\packs\\single.gz"));
    try t.expect(is3mf("F:\\models\\part.3MF"));

    const root = try viewPath(gpa, "F:\\packs\\demo.zip", "");
    defer gpa.free(root);
    try t.expectEqualStrings("archive://F:\\packs\\demo.zip", root);
    try t.expect(isView(root));
    const pr = (try parse(gpa, root)).?;
    defer pr.deinit(gpa);
    try t.expectEqualStrings("F:\\packs\\demo.zip", pr.archive);
    try t.expectEqualStrings("", pr.inner);

    const sub = try viewPath(gpa, "F:\\packs\\demo.zip", "/src\\nested/");
    defer gpa.free(sub);
    try t.expectEqualStrings("archive://F:\\packs\\demo.zip|src/nested", sub);
    const ps = (try parse(gpa, sub)).?;
    defer ps.deinit(gpa);
    try t.expectEqualStrings("src/nested", ps.inner);

    const up1 = (try parentView(gpa, sub, "F:\\packs")).?;
    defer gpa.free(up1);
    try t.expectEqualStrings("archive://F:\\packs\\demo.zip|src", up1);
    const up2 = (try parentView(gpa, up1, "F:\\packs")).?;
    defer gpa.free(up2);
    try t.expectEqualStrings("archive://F:\\packs\\demo.zip", up2);
    const up3 = (try parentView(gpa, root, "F:\\packs")).?;
    defer gpa.free(up3);
    try t.expectEqualStrings("F:\\packs", up3);

    const crumbs = try breadcrumbs(gpa, "F:\\packs\\demo.3mf", "Metadata/plates", &.{
        .{ .label = "F:", .path = "F:\\" },
        .{ .label = "packs", .path = "F:\\packs" },
    });
    defer freeCrumbs(gpa, crumbs);
    const labels = [_][]const u8{ "F:", "packs", "demo.3mf", "Metadata", "plates" };
    try t.expectEqual(labels.len, crumbs.len);
    for (labels, crumbs) |l, c| try t.expectEqualStrings(l, c.label);
    try t.expectEqualStrings("archive://F:\\packs\\demo.3mf", crumbs[2].path);
    try t.expectEqualStrings("archive://F:\\packs\\demo.3mf|Metadata/plates", crumbs[4].path);
}

test "stem and extract names" {
    const t = std.testing;
    try t.expectEqualStrings("data", stemName("data.tar.gz"));
    try t.expectEqualStrings(".zip", stemName(".zip"));
    const n = try extractFolderName(t.allocator, "a-very-long-archive-name-indeed.zip", 10);
    defer t.allocator.free(n);
    try t.expectEqualStrings("a-very-lo…", n);
}
