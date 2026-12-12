//! Text encodings of previewed files: BOMs (UTF-8, UTF-16 LE/BE), UTF-16
//! without a BOM, UTF-8, and the legacy CJK code pages VeloFiles' users
//! meet (GB18030, Big5, Shift-JIS). Legacy text is decoded by Windows
//! (`MultiByteToWideChar`); elsewhere it is sniffed but decoded lossily.
const std = @import("std");
const builtin = @import("builtin");
const codepage = @import("../../platform/win32/codepage.zig");
const Encoding = @import("types.zig").Encoding;

const Allocator = std.mem.Allocator;

pub const Decoded = struct { text: []u8, encoding: Encoding };

/// The encoding of `raw` (the head of a file, maybe cut mid-character).
pub fn detect(raw: []const u8) Encoding {
    if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF")) return .utf8_bom;
    if (std.mem.startsWith(u8, raw, "\xFF\xFE")) return .utf16le;
    if (std.mem.startsWith(u8, raw, "\xFE\xFF")) return .utf16be;
    if (utf16WithoutBom(raw)) |e| return e;
    if (std.unicode.utf8ValidateSlice(trimPartialUtf8(raw))) return .utf8;
    return sniffLegacy(raw) orelse .lossy;
}

/// Mostly ASCII text in UTF-16: zeros in every other byte.
fn utf16WithoutBom(raw: []const u8) ?Encoding {
    const n = @min(raw.len, 4096) & ~@as(usize, 1);
    if (n < 8) return null;
    var even: usize = 0;
    var odd: usize = 0;
    var i: usize = 0;
    while (i < n) : (i += 2) {
        if (raw[i] == 0) even += 1;
        if (raw[i + 1] == 0) odd += 1;
    }
    const half = n / 2;
    if (odd * 10 >= half * 7 and even * 20 <= half) return .utf16le;
    if (even * 10 >= half * 7 and odd * 20 <= half) return .utf16be;
    return null;
}

/// `raw` without a UTF-8 sequence cut at its end.
pub fn trimPartialUtf8(raw: []const u8) []const u8 {
    var back: usize = 0;
    while (back < 4 and back < raw.len) : (back += 1) {
        const b = raw[raw.len - 1 - back];
        if (b & 0xC0 != 0x80) {
            const need = std.unicode.utf8ByteSequenceLength(b) catch return raw;
            return if (need > back + 1) raw[0 .. raw.len - 1 - back] else raw;
        }
    }
    return raw;
}

const Score = struct { valid: bool, pairs: usize, common: usize };

/// The legacy CJK code page `raw` most likely is, by the shape of its
/// double-byte characters and how many fall in the common ranges.
pub fn sniffLegacy(raw: []const u8) ?Encoding {
    const gb = score(raw, .gb18030);
    const big5 = score(raw, .big5);
    const sjis = score(raw, .shift_jis);
    var best: ?Encoding = null;
    var best_ratio: f32 = -1;
    for ([_]struct { e: Encoding, s: Score }{ .{ .e = .gb18030, .s = gb }, .{ .e = .big5, .s = big5 }, .{ .e = .shift_jis, .s = sjis } }) |c| {
        if (!c.s.valid or c.s.pairs == 0) continue;
        const ratio = @as(f32, @floatFromInt(c.s.common)) / @as(f32, @floatFromInt(c.s.pairs));
        if (ratio > best_ratio + 0.05) {
            best = c.e;
            best_ratio = ratio;
        }
    }
    return best;
}

fn score(raw: []const u8, e: Encoding) Score {
    var s: Score = .{ .valid = true, .pairs = 0, .common = 0 };
    var i: usize = 0;
    const end = raw.len;
    while (i < end) {
        const b = raw[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        if (e == .shift_jis and b >= 0xA1 and b <= 0xDF) { // half-width katakana
            i += 1;
            s.pairs += 1;
            continue;
        }
        if (i + 1 >= end) break; // cut at the end of the read
        const tr = raw[i + 1];
        switch (e) {
            .gb18030 => {
                if (b < 0x81 or b > 0xFE) return .{ .valid = false, .pairs = 0, .common = 0 };
                if (tr >= 0x30 and tr <= 0x39) { // four-byte sequence
                    i += 4;
                    s.pairs += 1;
                    continue;
                }
                if (tr < 0x40 or tr == 0x7F or tr == 0xFF) return .{ .valid = false, .pairs = 0, .common = 0 };
                if (b >= 0xB0 and b <= 0xF7 and tr >= 0xA1) s.common += 1;
                if (b >= 0xA1 and b <= 0xA3 and tr >= 0xA1) s.common += 1; // punctuation
            },
            .big5 => {
                if (b < 0x81 or b > 0xFE) return .{ .valid = false, .pairs = 0, .common = 0 };
                if (!((tr >= 0x40 and tr <= 0x7E) or (tr >= 0xA1 and tr <= 0xFE))) return .{ .valid = false, .pairs = 0, .common = 0 };
                if ((b >= 0xA4 and b <= 0xC6) or (b >= 0xC9 and b <= 0xF9) or (b >= 0xA1 and b <= 0xA3)) s.common += 1;
            },
            .shift_jis => {
                if (!((b >= 0x81 and b <= 0x9F) or (b >= 0xE0 and b <= 0xFC))) return .{ .valid = false, .pairs = 0, .common = 0 };
                if (!((tr >= 0x40 and tr <= 0x7E) or (tr >= 0x80 and tr <= 0xFC))) return .{ .valid = false, .pairs = 0, .common = 0 };
                if ((b == 0x82 and tr >= 0x9F) or (b == 0x83 and tr <= 0x96) or (b >= 0x88 and b <= 0x9F) or (b >= 0xE0 and b <= 0xEA) or b == 0x81) s.common += 1;
            },
            else => unreachable,
        }
        s.pairs += 1;
        i += 2;
    }
    return s;
}

/// `raw` as UTF-8 (owned by `gpa`), in the encoding `detect` finds.
pub fn decode(gpa: Allocator, raw: []const u8) !Decoded {
    const e = detect(raw);
    return .{ .text = try decodeAs(gpa, raw, e), .encoding = if (isLegacy(e) and builtin.os.tag != .windows) .lossy else e };
}

fn isLegacy(e: Encoding) bool {
    return e == .gb18030 or e == .big5 or e == .shift_jis;
}

pub fn decodeAs(gpa: Allocator, raw: []const u8, e: Encoding) ![]u8 {
    return switch (e) {
        .utf8 => lossyUtf8(gpa, trimPartialUtf8(raw)),
        .utf8_bom => lossyUtf8(gpa, trimPartialUtf8(raw[3..])),
        .utf16le => utf16(gpa, raw[if (std.mem.startsWith(u8, raw, "\xFF\xFE")) 2 else 0..], .little),
        .utf16be => utf16(gpa, raw[if (std.mem.startsWith(u8, raw, "\xFE\xFF")) 2 else 0..], .big),
        .gb18030, .big5, .shift_jis => legacy(gpa, raw, e),
        .lossy => lossyUtf8(gpa, raw),
    };
}

fn legacy(gpa: Allocator, raw: []const u8, e: Encoding) ![]u8 {
    const cp: u32 = switch (e) {
        .gb18030 => 54936,
        .big5 => 950,
        else => 932,
    };
    // A double-byte character cut at the end would fail strict decoding.
    var n = raw.len;
    var tries: usize = 0;
    while (tries < 4 and n > 0) : (tries += 1) {
        if (codepage.toUtf8(gpa, cp, raw[0..n])) |s| return s;
        n -= 1;
    }
    return lossyUtf8(gpa, raw);
}

fn utf16(gpa: Allocator, raw: []const u8, endian: std.lang.Endian) ![]u8 {
    const n = raw.len / 2;
    const units = try gpa.alloc(u16, n);
    defer gpa.free(units);
    for (units, 0..) |*u, i| u.* = std.mem.readInt(u16, raw[i * 2 ..][0..2], endian);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, n);
    var i: usize = 0;
    while (i < n) {
        var cp: u21 = units[i];
        i += 1;
        if (cp >= 0xD800 and cp <= 0xDBFF) {
            if (i < n and units[i] >= 0xDC00 and units[i] <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (units[i] - 0xDC00);
                i += 1;
            } else if (i >= n) break else cp = 0xFFFD;
        } else if (cp >= 0xDC00 and cp <= 0xDFFF) cp = 0xFFFD;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch 3;
        try out.appendSlice(gpa, buf[0..len]);
    }
    return out.toOwnedSlice(gpa);
}

/// `raw` with invalid UTF-8 replaced by U+FFFD.
pub fn lossyUtf8(gpa: Allocator, raw: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return gpa.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, raw.len + 16);
    var i: usize = 0;
    while (i < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        if (len > 0 and i + len <= raw.len) {
            if (std.unicode.utf8Decode(raw[i..][0..len])) |_| {
                try out.appendSlice(gpa, raw[i..][0..len]);
                i += len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(gpa, "\u{FFFD}");
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

/// Lines as Rust's `str::lines().count()` counts them.
pub fn countLines(text: []const u8) u32 {
    if (text.len == 0) return 0;
    var n: u32 = @intCast(std.mem.count(u8, text, "\n"));
    if (text[text.len - 1] != '\n') n += 1;
    return n;
}

const t = std.testing;

test "BOMs and UTF-16" {
    try t.expectEqual(Encoding.utf8_bom, detect("\xEF\xBB\xBFhi"));
    try t.expectEqual(Encoding.utf16le, detect("\xFF\xFEh\x00i\x00"));
    try t.expectEqual(Encoding.utf16be, detect("\xFE\xFF\x00h\x00i"));
    try t.expectEqual(Encoding.utf16le, detect("h\x00e\x00l\x00l\x00o\x00 \x00w\x00o\x00"));
    const d = try decode(t.allocator, "\xFF\xFEh\x00\xe9\x00=\xd8\x00\xde");
    defer t.allocator.free(d.text);
    try t.expectEqualStrings("hé😀", d.text);
    const be = try decodeAs(t.allocator, "\xFE\xFF\x00a\x4e\x2d", .utf16be);
    defer t.allocator.free(be);
    try t.expectEqualStrings("a中", be);
}

test "UTF-8, a cut character, lossy bytes" {
    try t.expectEqual(Encoding.utf8, detect("plain ascii"));
    try t.expectEqual(Encoding.utf8, detect("中文\xe4\xb8")); // cut at the end
    const d = try decode(t.allocator, "中文\xe4\xb8");
    defer t.allocator.free(d.text);
    try t.expectEqualStrings("中文", d.text);
    const l = try lossyUtf8(t.allocator, "a\xffb");
    defer t.allocator.free(l);
    try t.expectEqualStrings("a\u{FFFD}b", l);
}

test "legacy CJK sniffing" {
    // "你好，世界" in GBK, "中文測試" in Big5, "こんにちは" in Shift-JIS.
    try t.expectEqual(Encoding.gb18030, detect("\xc4\xe3\xba\xc3\xa3\xac\xca\xc0\xbd\xe7"));
    try t.expectEqual(Encoding.big5, sniffLegacy("\xa4\xa4\xa4\xe5\xb4\xfa\xb8\xd5").?);
    try t.expectEqual(Encoding.shift_jis, detect("\x82\xb1\x82\xf1\x82\xc9\x82\xbf\x82\xcd"));
    try t.expect(sniffLegacy("\xff\xff") == null);
    const d = try decode(t.allocator, "\xc4\xe3\xba\xc3");
    defer t.allocator.free(d.text);
    if (builtin.os.tag == .windows) try t.expectEqualStrings("你好", d.text) else try t.expectEqual(Encoding.lossy, d.encoding);
}

test "line counts as Rust's lines()" {
    try t.expectEqual(@as(u32, 0), countLines(""));
    try t.expectEqual(@as(u32, 2), countLines("a\nb"));
    try t.expectEqual(@as(u32, 1), countLines("a\n"));
    try t.expectEqual(@as(u32, 2), countLines("a\n\n"));
}
