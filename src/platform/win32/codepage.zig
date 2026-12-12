//! Legacy code-page text to UTF-8 (kernel32 MultiByteToWideChar), for ZIP
//! names written without the UTF-8 flag by Chinese/Japanese tools:
//! GB18030 (54936), Big5 (950), Shift-JIS (932), strict decoding.
const std = @import("std");
const builtin = @import("builtin");

const MB_ERR_INVALID_CHARS: u32 = 0x8;

extern "kernel32" fn MultiByteToWideChar(code_page: u32, flags: u32, src: [*]const u8, src_len: i32, dst: ?[*]u16, dst_len: i32) callconv(.winapi) i32;

/// `raw` decoded with `code_page` (strict), as UTF-8 owned by `gpa`; null
/// when the bytes are invalid in that code page or off Windows.
pub fn toUtf8(gpa: std.mem.Allocator, code_page: u32, raw: []const u8) ?[]u8 {
    if (builtin.os.tag != .windows or raw.len == 0 or raw.len > std.math.maxInt(i32)) return null;
    const len = MultiByteToWideChar(code_page, MB_ERR_INVALID_CHARS, raw.ptr, @intCast(raw.len), null, 0);
    if (len <= 0) return null;
    const wide = gpa.alloc(u16, @intCast(len)) catch return null;
    defer gpa.free(wide);
    if (MultiByteToWideChar(code_page, MB_ERR_INVALID_CHARS, raw.ptr, @intCast(raw.len), wide.ptr, len) != len) return null;
    return std.unicode.utf16LeToUtf8Alloc(gpa, wide) catch null;
}

/// VeloFiles' fallback order for non-UTF-8 ZIP names.
pub fn legacyToUtf8(gpa: std.mem.Allocator, raw: []const u8) ?[]u8 {
    for ([_]u32{ 54936, 950, 932 }) |cp| if (toUtf8(gpa, cp, raw)) |s| return s;
    return null;
}

test "legacy names off Windows" {
    if (builtin.os.tag == .windows) {
        const s = legacyToUtf8(std.testing.allocator, "\xc4\xe3\xba\xc3").?; // "你好" in GBK
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("你好", s);
    } else {
        try std.testing.expect(legacyToUtf8(std.testing.allocator, "\xc4\xe3") == null);
    }
}
