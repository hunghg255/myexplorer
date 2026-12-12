//! Query parsing (Rust `matcher.rs::parse_query`) and the small allocation
//! free helpers of the hot search loop.
//!
//! Tokens are whitespace separated and lowercased. `ext:stl,3mf` and
//! `*.tsx` become extension filters; a token with `\` or `/` turns on path
//! mode; `= expr` or a pure math expression yields a calculator result.
//! Leading prefixes pick a scope for this query: `a:` apps, `f:` files,
//! `d:` folders, `in:` the current folder. `tag:` is passed through (the
//! app's tag mode handles it; the tokens stay as typed) and `>` marks a
//! command line, which searches nothing.
const std = @import("std");
const calc = @import("calc.zig");
const lower = @import("lower.zig");
const Allocator = std.mem.Allocator;

pub const Scope = enum {
    all,
    apps,
    files,
    /// Descendants of the current folder (UI scope "folder", prefix `in:`).
    folder,
    /// Folders only (prefix `d:`).
    folders,

    /// The UI scope names; anything else is `all`.
    pub fn parse(s: []const u8) Scope {
        if (std.mem.eql(u8, s, "apps")) return .apps;
        if (std.mem.eql(u8, s, "files")) return .files;
        if (std.mem.eql(u8, s, "folder")) return .folder;
        if (std.mem.eql(u8, s, "folders")) return .folders;
        return .all;
    }

    pub fn includesApps(s: Scope) bool {
        return s == .all or s == .apps;
    }

    pub fn includesFiles(s: Scope) bool {
        return s != .apps;
    }
};

pub const Parsed = struct {
    scope: Scope,
    tokens: []const []const u8,
    ext_filters: []const []const u8,
    path_mode: bool,
    calc_result: ?[]const u8,
    /// The text after `tag:` when the query starts with it.
    tag: ?[]const u8 = null,
    /// The text after `>` when the query starts with it (no search runs).
    command: ?[]const u8 = null,

    /// Whether the file index is consulted (Rust `want_files_now`).
    pub fn wantsFiles(q: Parsed) bool {
        if (q.command != null or !q.scope.includesFiles()) return false;
        return q.tokens.len > 0 or q.ext_filters.len > 0 or q.scope == .folder;
    }

    pub fn wantsApps(q: Parsed) bool {
        return q.command == null and q.scope.includesApps() and q.ext_filters.len == 0;
    }
};

const prefixes = [_]struct { []const u8, Scope }{
    .{ "a:", .apps }, .{ "f:", .files }, .{ "d:", .folders }, .{ "in:", .folder },
};

/// Parses `raw` for the UI scope `ui_scope`; everything lives in `arena`.
pub fn parse(arena: Allocator, raw: []const u8, ui_scope: []const u8) Allocator.Error!Parsed {
    var calc_buf: [64]u8 = undefined;
    const calc_result: ?[]const u8 = if (calc.evalQuery(raw, &calc_buf)) |r| try arena.dupe(u8, r) else null;
    var scope = Scope.parse(ui_scope);
    var rest = std.mem.trim(u8, raw, &std.ascii.whitespace);
    var tag: ?[]const u8 = null;

    if (rest.len > 0 and rest[0] == '>') {
        return .{ .scope = scope, .tokens = &.{}, .ext_filters = &.{}, .path_mode = false, .calc_result = calc_result, .command = std.mem.trim(u8, rest[1..], &std.ascii.whitespace) };
    }
    if (std.ascii.startsWithIgnoreCase(rest, "tag:")) {
        tag = std.mem.trim(u8, rest[4..], &std.ascii.whitespace);
    } else for (prefixes) |p| {
        // "d:\repos" is a drive path, not the folders prefix.
        const drive_path = rest.len > p[0].len and (rest[p[0].len] == '\\' or rest[p[0].len] == '/');
        if (std.ascii.startsWithIgnoreCase(rest, p[0]) and !drive_path) {
            scope = p[1];
            rest = std.mem.trim(u8, rest[p[0].len..], &std.ascii.whitespace);
            break;
        }
    }

    var tokens: std.ArrayList([]const u8) = .empty;
    var exts: std.ArrayList([]const u8) = .empty;
    var path_mode = false;
    var it = std.mem.tokenizeAny(u8, rest, &std.ascii.whitespace);
    while (it.next()) |part| {
        const low = try lower.lowerAlloc(arena, part);
        if (std.mem.startsWith(u8, low, "ext:")) {
            var es = std.mem.splitScalar(u8, low[4..], ',');
            while (es.next()) |e| {
                const clean = std.mem.trimStart(u8, std.mem.trim(u8, e, &std.ascii.whitespace), ".");
                if (clean.len > 0) try exts.append(arena, clean);
            }
            continue;
        }
        if (std.mem.startsWith(u8, low, "*.")) {
            const clean = std.mem.trimStart(u8, std.mem.trim(u8, low[2..], &std.ascii.whitespace), ".");
            if (clean.len > 0) {
                try exts.append(arena, clean);
                continue;
            }
        }
        if (std.mem.indexOfAny(u8, low, "\\/") != null) path_mode = true;
        try tokens.append(arena, low);
    }
    return .{
        .scope = scope,
        .tokens = tokens.items,
        .ext_filters = exts.items,
        .path_mode = path_mode,
        .calc_result = calc_result,
        .tag = tag,
    };
}

/// Whether `ext` passes the filters (ASCII case-insensitive; no filter passes all).
pub fn matchesExtFilter(ext: []const u8, filters: []const []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |f| if (std.ascii.eqlIgnoreCase(f, ext)) return true;
    return false;
}

/// The extension of `name` without the dot ("" for folders, dotfiles, "a.").
pub fn extFromName(name: []const u8, is_dir: bool) []const u8 {
    if (is_dir) return "";
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0 or dot + 1 >= name.len) return "";
    return name[dot + 1 ..];
}

/// Byte offset of `tok` (already lowercase) in `hay`, case-insensitively.
pub fn findCi(hay: []const u8, tok: []const u8) ?usize {
    if (tok.len == 0) return 0;
    if (tok.len > hay.len) return null;
    if (lower.isAscii(tok)) return std.ascii.findIgnoreCase(hay, tok);
    if (std.mem.indexOf(u8, hay, tok)) |p| return p;
    if (lower.isAscii(hay)) return null;
    // Rare: non-ASCII letters that differ in case. Small stack buffer, no heap.
    var buf: [1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const low = lower.lowerAlloc(fba.allocator(), hay) catch return null;
    return std.mem.indexOf(u8, low, tok);
}

pub fn startsWithCi(hay: []const u8, tok: []const u8) bool {
    if (tok.len > hay.len) return false;
    if (lower.isAscii(tok)) return std.ascii.eqlIgnoreCase(hay[0..tok.len], tok);
    return std.mem.startsWith(u8, hay, tok);
}

pub fn eqlCi(hay: []const u8, tok: []const u8) bool {
    if (hay.len != tok.len) return false;
    if (lower.isAscii(tok)) return std.ascii.eqlIgnoreCase(hay, tok);
    return std.mem.eql(u8, hay, tok);
}

const testing = std.testing;

fn expectStrings(expected: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expectEqualStrings(e, g);
}

test "parses scopes and extension filters (Rust vectors)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const q = try parse(a, "ext:stl,3mf trump", "files");
    try testing.expectEqual(Scope.files, q.scope);
    try expectStrings(&.{ "stl", "3mf" }, q.ext_filters);
    try expectStrings(&.{"trump"}, q.tokens);
    const q2 = try parse(a, "terminal", "apps");
    try testing.expectEqual(Scope.apps, q2.scope);
    try expectStrings(&.{"terminal"}, q2.tokens);
    const q3 = try parse(a, "*.tsx Modal", "all");
    try expectStrings(&.{"tsx"}, q3.ext_filters);
    try expectStrings(&.{"modal"}, q3.tokens);
    try testing.expect(!q3.path_mode);
    const q4 = try parse(a, "src\\ui main", "weird");
    try testing.expectEqual(Scope.all, q4.scope);
    try testing.expect(q4.path_mode);
    const q5 = try parse(a, "= 2*3", "all");
    try testing.expectEqualStrings("6", q5.calc_result.?);
}

test "parses filter prefixes and passthroughs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const qa = try parse(a, "a:vscode", "all");
    try testing.expectEqual(Scope.apps, qa.scope);
    try expectStrings(&.{"vscode"}, qa.tokens);
    const qd = try parse(a, "D: repos", "all");
    try testing.expectEqual(Scope.folders, qd.scope);
    try testing.expect(!qd.wantsApps());
    const qi = try parse(a, "in:", "all");
    try testing.expectEqual(Scope.folder, qi.scope);
    try testing.expect(qi.wantsFiles());
    const qt = try parse(a, "tag:red report", "all");
    try testing.expectEqualStrings("red report", qt.tag.?);
    try expectStrings(&.{ "tag:red", "report" }, qt.tokens);
    const qc = try parse(a, "> ping host", "all");
    try testing.expectEqualStrings("ping host", qc.command.?);
    try testing.expect(!qc.wantsFiles() and !qc.wantsApps());
    const qp = try parse(a, "D:\\Repos app", "all");
    try testing.expectEqual(Scope.all, qp.scope);
    try testing.expect(qp.path_mode);
    const qe = try parse(a, "", "files");
    try testing.expect(!qe.wantsFiles());
}

test "helpers: ext, find, prefix" {
    try testing.expectEqualStrings("tsx", extFromName("App.tsx", false));
    try testing.expectEqualStrings("", extFromName(".gitignore", false));
    try testing.expectEqualStrings("", extFromName("dir.d", true));
    try testing.expectEqual(@as(?usize, 5), findCi("QuickLookModal", "lookm"));
    try testing.expectEqual(@as(?usize, 0), findCi("展会模型.stl", "展会"));
    try testing.expectEqual(@as(?usize, 0), findCi("ÄRGER", "ärg"));
    try testing.expect(matchesExtFilter("STL", &.{"stl"}));
    try testing.expect(!matchesExtFilter("obj", &.{"stl"}));
    try testing.expect(startsWithCi("Visual", "vis"));
    try testing.expect(eqlCi("APP", "app"));
}
