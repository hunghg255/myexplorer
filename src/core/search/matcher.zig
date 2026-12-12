//! Candidate scoring (Rust `matcher.rs::score_candidate`), allocation free:
//! exact name 1000, exact stem 960, prefix 820, substring 620 (+110 at a
//! word boundary, -3 per byte of offset up to 40), pinyin initials
//! 760/700/560-4·pos, full pinyin 650/510-2·pos, keyword 540, then the
//! acronym / CamelCase matcher. Every token must match; the total loses
//! min(len, 120)/3 so shorter names win ties.
const std = @import("std");
const query = @import("query.zig");
const lower = @import("lower.zig");

/// The score of `name` for all `tokens` (lowercase), or null if one misses.
/// `keywords_lower`: app keywords ("" for files); pinyin strings when the
/// name holds CJK.
pub fn scoreCandidate(name: []const u8, keywords_lower: []const u8, pinyin_init: ?[]const u8, pinyin_all: ?[]const u8, tokens: []const []const u8) ?i32 {
    if (tokens.len == 0) return 0;
    var total: i32 = 0;
    for (tokens) |tok| total += scoreToken(name, keywords_lower, pinyin_init, pinyin_all, tok) orelse return null;
    const len_penalty: i32 = @intCast(@min(name.len, 120) / 3);
    return total - len_penalty;
}

fn scoreToken(name: []const u8, keywords_lower: []const u8, pinyin_init: ?[]const u8, pinyin_all: ?[]const u8, tok: []const u8) ?i32 {
    if (query.eqlCi(name, tok)) return 1000;
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (dot > 0 and query.eqlCi(name[0..dot], tok)) return 960;
    }
    if (query.startsWithCi(name, tok)) return 820;
    if (query.findCi(name, tok)) |pos| {
        const bonus: i32 = if (isWordBoundary(name, pos)) 110 else 0;
        return 620 + bonus - @as(i32, @intCast(@min(pos, 40))) * 3;
    }
    if (pinyin_init) |py| {
        if (std.mem.eql(u8, py, tok)) return 760;
        if (std.mem.startsWith(u8, py, tok)) return 700;
        if (std.mem.indexOf(u8, py, tok)) |pos| return 560 - @as(i32, @intCast(@min(pos, 20))) * 4;
    }
    if (pinyin_all) |py| {
        if (std.mem.startsWith(u8, py, tok)) return 650;
        if (std.mem.indexOf(u8, py, tok)) |pos| return 510 - @as(i32, @intCast(@min(pos, 30))) * 2;
    }
    if (keywords_lower.len > 0 and std.mem.indexOf(u8, keywords_lower, tok) != null) return 540;
    // A typed file name with an extension never matches as scattered letters.
    if (lower.isAscii(tok) and std.mem.indexOfScalar(u8, tok, '.') == null and tok.len >= 2 and tok.len <= 16) {
        if (acronym(name, tok)) |s| return s;
    }
    return null;
}

fn isWordBoundary(s: []const u8, i: usize) bool {
    if (i == 0) return true;
    return switch (s[i - 1]) {
        ' ', '_', '-', '.', '\\', '/', '(', '[' => true,
        else => false,
    };
}

/// Word-initial / CamelCase acronym ("qlm" -> "QuickLookModal.tsx", "vs" ->
/// "Visual Studio"). Each matched char is a boundary or right after the
/// previous match, so "preset" does not hit "Strawberry Perl Release Notes".
fn acronym(name: []const u8, tok: []const u8) ?i32 {
    if (tok.len > name.len) return null;
    var ti: usize = 0;
    var score: i32 = 280;
    var prev: ?usize = null;
    var boundary_hits: usize = 0;
    var adjacent_hits: usize = 0;
    for (name, 0..) |ob, ni| {
        if (std.ascii.toLower(ob) != tok[ti]) continue;
        const is_boundary = ni == 0 or switch (name[ni - 1]) {
            ' ', '_', '-', '.', '(', '[' => true,
            else => false,
        } or (std.ascii.isUpper(ob) and !std.ascii.isUpper(name[ni - 1]));
        const is_adjacent = if (prev) |p| ni == p + 1 else false;
        if (!is_boundary and !is_adjacent) continue;
        if (is_boundary) {
            score += 55;
            boundary_hits += 1;
        }
        if (is_adjacent) {
            score += 32;
            adjacent_hits += 1;
        } else if (prev) |p| {
            score -= @as(i32, @intCast(@min(ni - p, 12))) * 2;
        } else if (ni == 0) {
            score += 40;
        }
        prev = ni;
        ti += 1;
        if (ti == tok.len) {
            const starts_at_zero = std.ascii.toLower(name[0]) == tok[0];
            if (boundary_hits == tok.len) return @max(score + @as(i32, if (starts_at_zero) 300 else 180), 120);
            if (boundary_hits >= 2 and boundary_hits + adjacent_hits >= tok.len) return @max(score + @as(i32, if (starts_at_zero) 120 else 0), 100);
            return null;
        }
    }
    return null;
}

const testing = std.testing;

fn one(name: []const u8, tok: []const u8) ?i32 {
    return scoreCandidate(name, "", null, null, &.{tok});
}

test "acronyms, noise rejection and pinyin (Rust vectors)" {
    try testing.expect(one("QuickLookModal.tsx", "qlm") != null);
    try testing.expect(one("StripDuplicateBenchmark.cpp", "plater.cpp") == null);
    try testing.expect(one("Strawberry Perl Release Notes", "preset") == null);
    for ([_][]const u8{ "vcode", "vscode", "vsc", "code", "vs" }) |alias| {
        try testing.expect(one("Visual Studio Code", alias) != null);
    }
    const vs_main = one("Visual Studio", "vs").?;
    const vs_shell = one("Developer PowerShell for VS", "vs").?;
    try testing.expect(vs_main > vs_shell);
    try testing.expect(scoreCandidate("展会模型.stl", "", "zhmxstl", "zhanhuimoxingstl", &.{"zhmx"}) != null);
    try testing.expect(scoreCandidate("展会模型.stl", "", "zhmxstl", "zhanhuimoxingstl", &.{"huimo"}) != null);
}

test "score tiers are identical to Rust" {
    // len penalty: min(len,120)/3.
    try testing.expectEqual(@as(?i32, 1000 - 1), one("App", "app"));
    try testing.expectEqual(@as(?i32, 960 - 2), one("App.tsx", "app"));
    try testing.expectEqual(@as(?i32, 820 - 1), one("Apple", "app"));
    // "my_app": substring at 3, boundary after '_' -> 620 + 110 - 9.
    try testing.expectEqual(@as(?i32, 721 - 2), one("my_app", "app"));
    try testing.expectEqual(@as(?i32, 620 - 6 - 1), one("xyapp", "app"));
    try testing.expectEqual(@as(?i32, 760 - 4), scoreCandidate("展会模型", "", "zhmx", "zhanhuimoxing", &.{"zhmx"}));
    try testing.expectEqual(@as(?i32, 700 - 4), scoreCandidate("展会模型", "", "zhmx", "zhanhuimoxing", &.{"zhm"}));
    try testing.expectEqual(@as(?i32, 556 - 4), scoreCandidate("展会模型", "", "zhmx", "zhanhuimoxing", &.{"hmx"}));
    try testing.expectEqual(@as(?i32, 650 - 4), scoreCandidate("展会模型", "", "zhmx", "zhanhuimoxing", &.{"zhanhui"}));
    try testing.expectEqual(@as(?i32, 502 - 4), scoreCandidate("展会模型", "", "zhmx", "zhanhuimoxing", &.{"huimo"}));
    try testing.expectEqual(@as(?i32, 540 - 1), scoreCandidate("cmd", "dos console", null, null, &.{"console"}));
    // "qlm" on QuickLookModal.tsx: 280 + 3·55 + 40 - 2·5 - 2·4 + 300, minus 18/3.
    try testing.expectEqual(@as(?i32, 767 - 6), one("QuickLookModal.tsx", "qlm"));
    try testing.expectEqual(@as(?i32, 0), scoreCandidate("x", "", null, null, &.{}));
    try testing.expect(scoreCandidate("Visual Studio", "", null, null, &.{ "vis", "zzz" }) == null);
}
