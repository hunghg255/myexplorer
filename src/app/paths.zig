//! Path rules of the app state: virtual views (`home://`, `settings://`, ...),
//! case-insensitive Windows path keys, parent/title/breadcrumbs, `file:` URLs.
//! Pure string functions (VeloFiles' tabsHelpers.ts, format.ts parts).
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const Allocator = std.mem.Allocator;

pub const v = types.virtual;
pub const home_view = v.home;
pub const settings_view = v.settings;
pub const trash_view = v.trash;
pub const linux_view = v.linux;
pub const disktree_prefix = v.disktree;
pub const tag_prefix = v.tag;
pub const archive_prefix = v.archive;

pub fn isHomeView(p: []const u8) bool {
    return std.mem.eql(u8, p, home_view);
}
pub fn isSettingsView(p: []const u8) bool {
    return std.mem.eql(u8, p, settings_view);
}
pub fn isTrashView(p: []const u8) bool {
    return std.mem.eql(u8, p, trash_view);
}
pub fn isLinuxView(p: []const u8) bool {
    return std.mem.eql(u8, p, linux_view);
}
pub fn isDiskTreeView(p: []const u8) bool {
    return std.mem.startsWith(u8, p, disktree_prefix);
}
pub fn isTagView(p: []const u8) bool {
    return std.mem.startsWith(u8, p, tag_prefix);
}
pub fn isArchiveView(p: []const u8) bool {
    return std.mem.startsWith(u8, p, archive_prefix);
}
/// Home, settings, trash and disktree: pages without a listing.
pub fn isVirtualView(p: []const u8) bool {
    return isHomeView(p) or isSettingsView(p) or isTrashView(p) or isDiskTreeView(p);
}
/// Anything that is not a real folder on disk.
pub fn isNonDirectoryPath(p: []const u8) bool {
    return isVirtualView(p) or isTagView(p) or isArchiveView(p) or isLinuxView(p);
}
/// Not saved in the session (replaced by `home://`).
pub fn isTransientPath(p: []const u8) bool {
    return isSettingsView(p) or isDiskTreeView(p) or isArchiveView(p);
}
/// Can live in one side of a dual pane.
pub fn isSplitEligiblePath(p: []const u8) bool {
    return !isSettingsView(p) and !isTrashView(p) and !isDiskTreeView(p);
}
pub fn diskTreeTarget(p: []const u8) ?[]const u8 {
    return if (isDiskTreeView(p)) p[disktree_prefix.len..] else null;
}

fn foldKeyChar(c: u8) u8 {
    return if (c == '/') '\\' else std.ascii.toLower(c);
}

/// The part of `p` its key is made of: trimmed, trailing separators dropped.
fn keyView(p: []const u8) []const u8 {
    return str.trimSeps(str.trim(p));
}

/// VeloFiles' `normalizePathKey`: trim, `/` to `\`, no trailing `\`, lowercase.
pub fn pathKey(gpa: Allocator, p: []const u8) ![]u8 {
    const view = keyView(p);
    const out = try gpa.alloc(u8, view.len);
    for (view, out) |c, *o| o.* = foldKeyChar(c);
    return out;
}

/// Same path regardless of slash style or ASCII case; empty paths never match.
pub fn pathsEqual(a: []const u8, b: []const u8) bool {
    if (str.trim(a).len == 0 or str.trim(b).len == 0) return false;
    const ka = keyView(a);
    const kb = keyView(b);
    if (ka.len != kb.len) return false;
    for (ka, kb) |x, y| if (foldKeyChar(x) != foldKeyChar(y)) return false;
    return true;
}

/// `child` is `parent` itself or below it (keys compared).
pub fn isSameOrBelow(child: []const u8, parent: []const u8) bool {
    const kc = keyView(child);
    const kp = keyView(parent);
    if (kp.len == 0 or kc.len < kp.len) return false;
    for (kc[0..kp.len], kp) |x, y| if (foldKeyChar(x) != foldKeyChar(y)) return false;
    return kc.len == kp.len or kc[kp.len] == '\\' or kc[kp.len] == '/';
}

/// Last path component (`C:\a\b` -> `b`); the path itself for roots.
pub fn folderTitle(p: []const u8) []const u8 {
    const clean = str.trimSeps(p);
    if (clean.len == 0) return if (p.len > 0) p else "/";
    const i = str.lastSep(clean) orelse return clean;
    const last = clean[i + 1 ..];
    return if (last.len > 0) last else clean;
}

fn isDriveLetterPrefix(p: []const u8) bool {
    return p.len >= 2 and std.ascii.isAlphabetic(p[0]) and p[1] == ':';
}

/// Length of the root of `p`: `C:\` (3), `\\server\share\` , `/` (1); 0 when relative.
fn rootLen(p: []const u8) usize {
    if (isDriveLetterPrefix(p)) return if (p.len >= 3 and (p[2] == '\\' or p[2] == '/')) 3 else 2;
    if (p.len >= 2 and (p[0] == '\\' or p[0] == '/') and (p[1] == '\\' or p[1] == '/')) {
        var seps: usize = 0;
        var i: usize = 2;
        while (i < p.len) : (i += 1) {
            if (p[i] == '\\' or p[i] == '/') {
                seps += 1;
                if (seps == 2) return i + 1;
            }
        }
        return p.len;
    }
    if (p.len >= 1 and (p[0] == '/' or p[0] == '\\')) return 1;
    return 0;
}

/// The parent folder of `p` (a slice of `p`), null at a root or for virtual paths.
pub fn parentDir(p: []const u8) ?[]const u8 {
    if (isNonDirectoryPath(p)) return null;
    const clean = str.trimSeps(p);
    const root = rootLen(p);
    if (root > 0 and clean.len <= root) return null;
    const i = str.lastSep(clean) orelse return null;
    if (i + 1 <= root) return p[0..root];
    return clean[0..i];
}

/// Joins `dir` and `name` with a backslash (or `/` for POSIX-looking dirs).
pub fn join(gpa: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    const clean = str.trimSeps(dir);
    const sep: u8 = if (dir.len > 0 and dir[0] == '/') '/' else '\\';
    return gpa.print("{s}{c}{s}", .{ clean, sep, name });
}

pub const Segment = types.PathSegment;

/// Breadcrumbs of a real path: `C:\a\b` -> `C:` `a` `b` (slices of `p`).
pub fn segments(gpa: Allocator, p: []const u8) ![]Segment {
    var out: std.ArrayList(Segment) = .empty;
    errdefer out.deinit(gpa);
    const root = rootLen(p);
    if (root > 0) {
        const label = str.trimSeps(p[0..root]);
        try out.append(gpa, .{ .label = if (label.len > 0) label else p[0..root], .path = p[0..root] });
    }
    var i = root;
    while (i < p.len) {
        while (i < p.len and (p[i] == '\\' or p[i] == '/')) i += 1;
        if (i >= p.len) break;
        const start = i;
        while (i < p.len and p[i] != '\\' and p[i] != '/') i += 1;
        try out.append(gpa, .{ .label = p[start..i], .path = p[0..i] });
    }
    return out.toOwnedSlice(gpa);
}

fn hexVal(c: u8) ?u8 {
    return std.fmt.charToDigit(c, 16) catch null;
}

/// Percent-decodes `s`; malformed escapes stay as they are.
pub fn percentDecode(gpa: Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (hexVal(s[i + 1])) |h| if (hexVal(s[i + 2])) |l| {
                try out.append(gpa, h * 16 + l);
                i += 2;
                continue;
            };
        }
        try out.append(gpa, s[i]);
    }
    return out.toOwnedSlice(gpa);
}

fn replaceSlashes(buf: []u8) void {
    for (buf) |*c| if (c.* == '/') {
        c.* = '\\';
    };
}

/// A `file:` URL (or a plain path) to a local path; null for empty or hostless garbage.
pub fn fileUrlToPath(gpa: Allocator, uri: []const u8) !?[]u8 {
    const t = str.trim(uri);
    if (t.len == 0) return null;
    if (!str.startsWithIgnoreCase(t, "file:")) return try gpa.dupe(u8, t);
    var rest = t[5..];
    var host: []const u8 = "";
    if (std.mem.startsWith(u8, rest, "///")) {
        rest = rest[3..];
    } else if (std.mem.startsWith(u8, rest, "//")) {
        const after = rest[2..];
        const slash = std.mem.findScalar(u8, after, '/') orelse return null;
        const h = after[0..slash];
        rest = after[slash + 1 ..];
        if (!str.eqlIgnoreCase(h, "localhost")) host = h;
    } else {
        rest = std.mem.trimStart(u8, rest, "/");
    }
    const decoded = try percentDecode(gpa, rest);
    defer gpa.free(decoded);
    if (host.len > 0) {
        const out = try gpa.print("\\\\{s}\\{s}", .{ host, decoded });
        replaceSlashes(out);
        return out;
    }
    if (isDriveLetterPrefix(decoded)) {
        const out = try gpa.dupe(u8, decoded);
        replaceSlashes(out);
        return out;
    }
    if (decoded.len > 0 and decoded[0] == '/') return try gpa.dupe(u8, decoded);
    return try gpa.print("/{s}", .{decoded});
}

/// Converts and de-duplicates (case-insensitively) a list of `file:` URLs.
pub fn fileUrlsToPaths(gpa: Allocator, uris: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer str.freeList(gpa, &out);
    outer: for (uris) |u| {
        const p = (try fileUrlToPath(gpa, u)) orelse continue;
        for (out.items) |o| if (str.eqlIgnoreCase(o, p)) {
            gpa.free(p);
            continue :outer;
        };
        try out.append(gpa, p);
    }
    return out.toOwnedSlice(gpa);
}

/// A local path to a `file:///` URL (segments percent-encoded, drive kept).
pub fn pathToFileUrl(gpa: Allocator, p: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const leading_slash = p.len > 0 and (p[0] == '/' or p[0] == '\\');
    try out.appendSlice(gpa, if (leading_slash) "file://" else "file:///");
    for (p, 0..) |c0, i| {
        const c = if (c0 == '\\') '/' else c0;
        const keep = std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-_.!~*'()/", c) != null or
            (c == ':' and i == 1 and isDriveLetterPrefix(p));
        if (keep) try out.append(gpa, c) else try out.print(gpa, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(gpa);
}

test "virtual predicates" {
    const t = std.testing;
    try t.expect(isVirtualView("disktree://C:\\"));
    try t.expect(isNonDirectoryPath("tag://red"));
    try t.expect(isTransientPath("archive://x.zip"));
    try t.expect(!isSplitEligiblePath("trash://"));
    try t.expect(isSplitEligiblePath("C:\\x"));
}

test "path keys and parents" {
    const t = std.testing;
    const k = try pathKey(t.allocator, "  C:/Users/Foo\\ ");
    defer t.allocator.free(k);
    try t.expectEqualStrings("c:\\users\\foo", k);
    try t.expect(pathsEqual("C:\\A\\b", "c:/a/B/"));
    try t.expect(!pathsEqual("", ""));
    try t.expect(isSameOrBelow("C:\\a\\b", "c:\\A"));
    try t.expect(!isSameOrBelow("C:\\ab", "c:\\a"));
    try t.expectEqualStrings("C:\\a", parentDir("C:\\a\\b").?);
    try t.expectEqualStrings("C:\\", parentDir("C:\\a").?);
    try t.expect(parentDir("C:\\") == null);
    try t.expectEqualStrings("\\\\srv\\share\\", parentDir("\\\\srv\\share\\x").?);
    try t.expectEqualStrings("/", parentDir("/home").?);
    try t.expect(parentDir("/") == null);
    try t.expect(parentDir("home://") == null);
    try t.expectEqualStrings("b", folderTitle("C:\\a\\b\\"));
    try t.expectEqualStrings("C:", folderTitle("C:\\"));
}

test "segments" {
    const t = std.testing;
    const segs = try segments(t.allocator, "F:\\packs\\x");
    defer t.allocator.free(segs);
    try t.expectEqual(@as(usize, 3), segs.len);
    try t.expectEqualStrings("F:", segs[0].label);
    try t.expectEqualStrings("F:\\", segs[0].path);
    try t.expectEqualStrings("F:\\packs", segs[1].path);
    try t.expectEqualStrings("x", segs[2].label);
}

test "file URLs (format.test.tsx)" {
    const t = std.testing;
    const gpa = t.allocator;
    const a = (try fileUrlToPath(gpa, "file:///C:/Users/Test%20User/%E6%96%87%E6%A1%A3.txt")).?;
    defer gpa.free(a);
    try t.expectEqualStrings("C:\\Users\\Test User\\文档.txt", a);
    const b = (try fileUrlToPath(gpa, "file://fileserver/share/models/benchy%20v2.stl")).?;
    defer gpa.free(b);
    try t.expectEqualStrings("\\\\fileserver\\share\\models\\benchy v2.stl", b);
    const list = try fileUrlsToPaths(gpa, &.{
        "file:///F:/repos/nsh-file-explorer/App.tsx",
        "file:///f:/repos/nsh-file-explorer/App.tsx",
        "",
    });
    defer str.freeSlices(gpa, list);
    try t.expectEqual(@as(usize, 1), list.len);
    try t.expectEqualStrings("F:\\repos\\nsh-file-explorer\\App.tsx", list[0]);
    const url = try pathToFileUrl(gpa, "C:\\a b\\c.txt");
    defer gpa.free(url);
    try t.expectEqualStrings("file:///C:/a%20b/c.txt", url);
}
