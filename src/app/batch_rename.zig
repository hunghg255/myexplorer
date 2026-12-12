//! Batch rename planner (VeloFiles' batchRename.ts): find/replace, prefix and
//! suffix, numbering, case and extension, with collision and validity preview.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const FileEntry = types.FileEntry;
const Allocator = std.mem.Allocator;

pub const Mode = enum { replace, affix, number, case };
pub const CaseTransform = enum { keep, lower, upper, title, kebab, snake };
pub const Status = enum { unchanged, ready, conflict, invalid };
/// Why an item cannot be renamed (i18n `batchRename.err*`).
pub const Reason = enum { empty, invalid, trailing, invalid_chars, duplicate_batch, already_exists };

pub const Options = struct {
    mode: Mode = .replace,
    find: []const u8 = "",
    replace: []const u8 = "",
    case_sensitive: bool = false,
    include_extension: bool = false,
    prefix: []const u8 = "",
    suffix: []const u8 = "",
    base_name: []const u8 = "",
    start_number: i64 = 1,
    pad_digits: i64 = 2,
    number_position: enum { suffix, prefix } = .suffix,
    separator: []const u8 = "_",
    case_transform: CaseTransform = .lower,
    new_extension: []const u8 = "",
};

pub const Item = struct {
    entry: FileEntry,
    next_name: []const u8,
    status: Status,
    reason: ?Reason = null,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,
    changed_count: usize,
    error_count: usize,

    pub fn deinit(p: *Plan) void {
        p.arena.deinit();
    }
};

fn isSep(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '_' or c == '-';
}

/// Applies a casing style to a file name stem.
pub fn applyCase(gpa: Allocator, text: []const u8, mode: CaseTransform) ![]u8 {
    switch (mode) {
        .keep => return gpa.dupe(u8, text),
        .lower => return std.ascii.allocLowerString(gpa, text),
        .upper => return std.ascii.allocUpperString(gpa, text),
        .title => {
            const out = try gpa.dupe(u8, text);
            var at_start = true;
            for (out) |*c| {
                if (isSep(c.*)) {
                    at_start = true;
                } else {
                    if (at_start) c.* = std.ascii.toUpper(c.*);
                    at_start = false;
                }
            }
            return out;
        },
        .kebab, .snake => {
            const joiner: u8 = if (mode == .kebab) '-' else '_';
            var spaced: std.ArrayList(u8) = .empty;
            defer spaced.deinit(gpa);
            for (text, 0..) |c, i| {
                if (i > 0 and std.ascii.isUpper(c) and (std.ascii.isLower(text[i - 1]) or std.ascii.isDigit(text[i - 1])))
                    try spaced.append(gpa, ' ');
                try spaced.append(gpa, c);
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            var start: usize = 0;
            var i: usize = 0;
            const s = spaced.items;
            while (i <= s.len) : (i += 1) {
                if (i == s.len or isSep(s[i])) {
                    if (i > start) {
                        if (out.items.len > 0) try out.append(gpa, joiner);
                        for (s[start..i]) |c| try out.append(gpa, std.ascii.toLower(c));
                    }
                    start = i + 1;
                }
            }
            if (out.items.len == 0) {
                out.deinit(gpa);
                return std.ascii.allocLowerString(gpa, text);
            }
            return out.toOwnedSlice(gpa);
        },
    }
}

/// Windows file name validity: null when valid.
pub fn validateName(name: []const u8) ?Reason {
    if (name.len == 0) return .empty;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return .invalid;
    const last = name[name.len - 1];
    if (last == ' ' or last == '.') return .trailing;
    if (std.mem.findAny(u8, name, "\\/:*?\"<>|\x00") != null) return .invalid_chars;
    return null;
}

fn replaceLiteral(gpa: Allocator, src: []const u8, find: []const u8, repl: []const u8, case_sensitive: bool) ![]u8 {
    if (find.len == 0) return gpa.dupe(u8, src);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var pos: usize = 0;
    while (pos < src.len) {
        const idx = if (case_sensitive)
            std.mem.findPos(u8, src, pos, find)
        else
            std.ascii.findIgnoreCasePos(src, pos, find);
        const i = idx orelse {
            try out.appendSlice(gpa, src[pos..]);
            break;
        };
        try out.appendSlice(gpa, src[pos..i]);
        try out.appendSlice(gpa, repl);
        pos = i + find.len;
    }
    return out.toOwnedSlice(gpa);
}

fn target(a: Allocator, e: FileEntry, idx: usize, o: Options, pad: usize, start: u64) ![]const u8 {
    const parts = str.splitName(e.name, e.is_dir);
    switch (o.mode) {
        .replace => {
            if (o.find.len == 0) return e.name;
            if (o.include_extension or e.is_dir) return replaceLiteral(a, e.name, o.find, o.replace, o.case_sensitive);
            const stem = try replaceLiteral(a, parts.stem, o.find, o.replace, o.case_sensitive);
            return a.print("{s}{s}", .{ stem, parts.ext });
        },
        .affix => return a.print("{s}{s}{s}{s}", .{ o.prefix, parts.stem, o.suffix, parts.ext }),
        .number => {
            var nb: [32]u8 = undefined;
            const digits = std.fmt.bufPrint(&nb, "{d}", .{start + idx}) catch unreachable;
            var num: std.ArrayList(u8) = .empty;
            for (0..pad -| digits.len) |_| try num.append(a, '0');
            try num.appendSlice(a, digits);
            const core = if (o.base_name.len > 0) o.base_name else parts.stem;
            return if (o.number_position == .prefix)
                a.print("{s}{s}{s}{s}", .{ num.items, o.separator, core, parts.ext })
            else
                a.print("{s}{s}{s}{s}", .{ core, o.separator, num.items, parts.ext });
        },
        .case => {
            const stem = try applyCase(a, parts.stem, o.case_transform);
            const clean = std.mem.trimStart(u8, str.trim(o.new_extension), ".");
            if (!e.is_dir and clean.len > 0) return a.print("{s}.{s}", .{ stem, clean });
            return a.print("{s}{s}", .{ stem, parts.ext });
        },
    }
}

fn countKey(names: []const []const u8, key: []const u8) usize {
    var n: usize = 0;
    for (names) |x| if (str.eqlIgnoreCase(x, key)) {
        n += 1;
    };
    return n;
}

/// Computes new names and per-item status. `siblings` are the other names in the folder.
pub fn plan(gpa: Allocator, entries: []const FileEntry, o: Options, siblings: []const []const u8) !Plan {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const pad: usize = @intCast(std.math.clamp(if (o.pad_digits == 0) 1 else o.pad_digits, 1, 6));
    const start: u64 = @intCast(@max(0, o.start_number));
    const targets = try a.alloc([]const u8, entries.len);
    for (entries, 0..) |e, i| targets[i] = try target(a, e, i, o, pad, start);

    const items = try a.alloc(Item, entries.len);
    var changed: usize = 0;
    var errors: usize = 0;
    for (entries, targets, items) |e, next, *it| {
        it.* = .{ .entry = e, .next_name = next, .status = .ready };
        if (validateName(next)) |r| {
            it.status = .invalid;
            it.reason = r;
        } else if (countKey(targets, next) > 1) {
            it.status = .conflict;
            it.reason = .duplicate_batch;
        } else if (isExternal(entries, siblings, next)) {
            it.status = .conflict;
            it.reason = .already_exists;
        } else if (std.mem.eql(u8, next, e.name)) {
            it.status = .unchanged;
        }
        switch (it.status) {
            .invalid, .conflict => errors += 1,
            .ready => changed += 1,
            .unchanged => {},
        }
    }
    return .{ .arena = arena, .items = items, .changed_count = changed, .error_count = errors };
}

fn isExternal(entries: []const FileEntry, siblings: []const []const u8, key: []const u8) bool {
    for (siblings) |s| {
        if (!str.eqlIgnoreCase(s, key)) continue;
        for (entries) |e| {
            if (str.eqlIgnoreCase(e.name, s)) break;
        } else return true;
    }
    return false;
}

fn mk(comptime name: []const u8) FileEntry {
    var e = str.testEntry("C:\\tmp", name, false);
    e.size = 10;
    return e;
}

fn expectNames(p: Plan, want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, p.items.len);
    for (want, p.items) |w, it| try std.testing.expectEqualStrings(w, it.next_name);
}

test "batchRename.test.tsx" {
    const t = std.testing;
    const gpa = t.allocator;
    const sample = [_]FileEntry{ mk("Report_Alpha.txt"), mk("Report_Beta.txt") };

    var replaced = try plan(gpa, &sample, .{ .mode = .replace, .find = "Report", .replace = "Summary" }, &.{});
    defer replaced.deinit();
    try t.expectEqual(@as(usize, 0), replaced.error_count);
    try t.expectEqual(@as(usize, 2), replaced.changed_count);
    try expectNames(replaced, &.{ "Summary_Alpha.txt", "Summary_Beta.txt" });

    var affixed = try plan(gpa, &sample, .{ .mode = .affix, .prefix = "2026_", .suffix = "_v2" }, &.{});
    defer affixed.deinit();
    try expectNames(affixed, &.{ "2026_Report_Alpha_v2.txt", "2026_Report_Beta_v2.txt" });

    var numbered = try plan(gpa, &sample, .{ .mode = .number, .base_name = "Doc", .start_number = 5, .pad_digits = 3, .separator = "-" }, &.{});
    defer numbered.deinit();
    try expectNames(numbered, &.{ "Doc-005.txt", "Doc-006.txt" });

    var cased = try plan(gpa, &sample, .{ .mode = .case, .case_transform = .kebab, .new_extension = "md" }, &.{});
    defer cased.deinit();
    try expectNames(cased, &.{ "report-alpha.md", "report-beta.md" });

    var same = try plan(gpa, &sample, .{ .mode = .affix }, &.{});
    defer same.deinit();
    try t.expectEqual(@as(usize, 0), same.changed_count);

    const dups = [_]FileEntry{ mk("a_1.txt"), mk("b_1.txt") };
    var dup = try plan(gpa, &dups, .{ .mode = .replace, .find = "a_", .replace = "b_" }, &.{});
    defer dup.deinit();
    try t.expectEqual(@as(usize, 2), dup.error_count);
    try t.expectEqual(Status.conflict, dup.items[0].status);

    var invalid = try plan(gpa, &sample, .{ .mode = .affix, .prefix = "bad:" }, &.{});
    defer invalid.deinit();
    try t.expectEqual(@as(usize, 2), invalid.error_count);
    try t.expectEqual(Status.invalid, invalid.items[0].status);
}

test "case transforms, siblings, case-insensitive replace" {
    const t = std.testing;
    const gpa = t.allocator;
    const cases = [_]struct { m: CaseTransform, in: []const u8, out: []const u8 }{
        .{ .m = .title, .in = "hello big_world-x", .out = "Hello Big_World-X" },
        .{ .m = .snake, .in = "myFileName v2", .out = "my_file_name_v2" },
        .{ .m = .kebab, .in = "--", .out = "--" },
        .{ .m = .upper, .in = "abc", .out = "ABC" },
    };
    for (cases) |c| {
        const r = try applyCase(gpa, c.in, c.m);
        defer gpa.free(r);
        try t.expectEqualStrings(c.out, r);
    }
    const one = [_]FileEntry{mk("Photo.JPG")};
    var p = try plan(gpa, &one, .{ .find = "photo", .replace = "pic" }, &.{ "pic.JPG", "Photo.JPG" });
    defer p.deinit();
    try t.expectEqualStrings("pic.JPG", p.items[0].next_name);
    try t.expectEqual(Reason.already_exists, p.items[0].reason.?);
    try t.expectEqual(Reason.trailing, validateName("a.").?);
    try t.expect(validateName("ok.txt") == null);
}
