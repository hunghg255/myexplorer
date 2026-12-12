//! Case folding for search: ASCII fast paths plus the common non-ASCII
//! letters (Latin-1, Latin Extended-A, Greek, Cyrillic). The Rust engine
//! used `str::to_lowercase`; these ranges cover what file names hold in
//! practice (CJK has no case).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn lowerCp(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xD6, 0xD8...0xDE => cp + 32,
        0x100...0x137, 0x14A...0x177 => cp | 1,
        0x139...0x148, 0x179...0x17E => if (cp & 1 == 1) cp + 1 else cp,
        0x178 => 0xFF,
        0x391...0x3A1, 0x3A3...0x3AB => cp + 32,
        0x410...0x42F => cp + 32,
        0x400...0x40F => cp + 80,
        else => cp,
    };
}

/// Appends the lowercase of `s` to `out` (invalid UTF-8 bytes are copied).
pub fn appendLower(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const b = s[i];
        if (b < 0x80) {
            out.appendAssumeCapacity(std.ascii.toLower(b));
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch 1;
        const end = @min(s.len, i + n);
        const cp = std.unicode.utf8Decode(s[i..end]) catch {
            try out.appendSlice(gpa, s[i..end]);
            i = end;
            continue;
        };
        const low = lowerCp(cp);
        if (low == cp) {
            try out.appendSlice(gpa, s[i..end]);
        } else {
            var tmp: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(low, &tmp) catch unreachable;
            try out.appendSlice(gpa, tmp[0..len]);
        }
        i = end;
    }
}

/// The lowercase of `s`, owned by the caller.
pub fn lowerAlloc(gpa: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendLower(gpa, &out, s);
    return out.toOwnedSlice(gpa);
}

pub fn isAscii(s: []const u8) bool {
    for (s) |b| if (b >= 0x80) return false;
    return true;
}

test "lower folds ASCII and common non-ASCII letters" {
    const gpa = std.testing.allocator;
    const s = try lowerAlloc(gpa, "ÄÖÜ Straße ΑΒΓ ПРИВЕТ Ł 展会 ABC");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("äöü straße αβγ привет ł 展会 abc", s);
}
