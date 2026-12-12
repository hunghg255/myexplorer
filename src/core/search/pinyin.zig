//! Chinese pinyin for file and app names (Rust `pinyin_util.rs`): initials
//! ("展会模型.stl" -> "zhmxstl") and full toneless pinyin
//! ("zhanhuimoxingstl"). The reading table is generated data
//! (pinyin_data.zig, tools/gen_pinyin.zig), the same as the Rust crate's.
const std = @import("std");
const data = @import("pinyin_data.zig");
const Allocator = std.mem.Allocator;

/// CJK Unified Ideographs, Extension A and Compatibility Ideographs.
pub fn isCjk(cp: u21) bool {
    return (cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF) or (cp >= 0xF900 and cp <= 0xFAFF);
}

/// Whether `s` holds a CJK ideograph (UTF-8; invalid bytes are skipped).
pub fn hasCjk(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + n <= s.len) {
            if (std.unicode.utf8Decode(s[i .. i + n])) |cp| {
                if (isCjk(cp)) return true;
            } else |_| {}
        }
        i += n;
    }
    return false;
}

/// The toneless reading of `cp` ("" when it has none), the crate's
/// `to_pinyin().plain()`.
pub fn reading(cp: u21) []const u8 {
    var base: usize = 0;
    for (data.blocks) |b| {
        if (cp < b.start) return "";
        const off = cp - b.start;
        if (off < b.len) {
            const at = (base + off) * 2;
            const idx = std.mem.readInt(u16, data.table[at..][0..2], .little);
            return if (idx == 0) "" else data.syllables[idx - 1];
        }
        base += b.len;
    }
    return "";
}

const Style = enum { initials, full };

fn build(gpa: Allocator, s: []const u8, style: Style) Allocator.Error!?[]u8 {
    if (!hasCjk(s)) return null;
    var out: std.ArrayList(u8) = try .initCapacity(gpa, if (style == .full) s.len * 2 else s.len);
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            if (std.ascii.isAlphanumeric(b)) out.appendAssumeCapacity(std.ascii.toLower(b));
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + n > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
            i += n;
            continue;
        };
        i += n;
        const py = reading(cp);
        if (py.len == 0) continue;
        switch (style) {
            // The first char of a reading is always ASCII.
            .initials => try out.append(gpa, py[0]),
            .full => try out.appendSlice(gpa, py),
        }
    }
    if (out.items.len == 0) {
        out.deinit(gpa);
        return null;
    }
    return try out.toOwnedSlice(gpa);
}

/// Lowercase initials with ASCII letters/digits kept inline, null without CJK.
pub fn initials(gpa: Allocator, s: []const u8) Allocator.Error!?[]u8 {
    return build(gpa, s, .initials);
}

/// Full toneless pinyin with ASCII letters/digits kept inline, null without CJK.
pub fn full(gpa: Allocator, s: []const u8) Allocator.Error!?[]u8 {
    return build(gpa, s, .full);
}

const testing = std.testing;

test "pinyin initials and full match the Rust crate" {
    const gpa = testing.allocator;
    const init = (try initials(gpa, "展会模型.stl")).?;
    defer gpa.free(init);
    try testing.expectEqualStrings("zhmxstl", init);
    const f = (try full(gpa, "展会模型.stl")).?;
    defer gpa.free(f);
    try testing.expect(std.mem.startsWith(u8, f, "zhanhuimoxing"));
    try testing.expectEqual(@as(?[]u8, null), try initials(gpa, "Readme.md"));
    const mixed = (try initials(gpa, "2026展会Model")).?;
    defer gpa.free(mixed);
    try testing.expectEqualStrings("2026zhmodel", mixed);
}

test "pinyin readings: first reading, tones stripped, ü kept" {
    try testing.expectEqualStrings("zhong", reading('中'));
    try testing.expectEqualStrings("lü", reading('绿'));
    try testing.expectEqualStrings("ling", reading(0x3007));
    try testing.expectEqualStrings("", reading('A'));
    try testing.expectEqualStrings("", reading(0x10FFFF));
    try testing.expect(hasCjk("a终端"));
    try testing.expect(!hasCjk("plain ascii é"));
}
