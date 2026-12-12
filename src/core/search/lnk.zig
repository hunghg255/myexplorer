//! `.lnk` triage for the app scanner (Rust `apps.rs::is_app_lnk_bytes`):
//! reads the MS-SHLLINK header and LinkInfo by hand (no COM) and rejects
//! shortcuts to folders and documents, keeping executables and UWP /
//! AppUserModelID shortcuts that have no local LinkInfo.
const std = @import("std");

const lnk_clsid = [16]u8{ 0x01, 0x14, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46 };
const flag_has_id_list: u32 = 1 << 0;
const flag_has_link_info: u32 = 1 << 1;
const attr_directory: u32 = 0x10;

const app_exts = [_][]const u8{ "exe", "com", "bat", "cmd", "msc", "cpl", "ps1", "vbs", "wsf", "msi", "jar", "appref-ms", "lnk" };

fn u32At(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

pub const Verdict = union(enum) {
    app,
    not_app,
    /// Decided by the target: `targetIsApp` once it is known whether it is a folder.
    target: []const u8,
};

/// Whether the shortcut in `bytes` launches an app, without touching the disk.
pub fn isAppLnkBytes(bytes: []const u8) bool {
    var buf: [1024]u8 = undefined;
    return switch (classify(bytes, &buf)) {
        .app => true,
        .not_app => false,
        .target => |t| targetIsApp(t, false),
    };
}

/// A folder target is no app; else its extension decides.
pub fn targetIsApp(target: []const u8, is_dir: bool) bool {
    if (is_dir) return false;
    const ext = pathExtension(target) orelse return false;
    for (app_exts) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// Reads the header and LinkInfo; a target path is decoded into `wide_buf`.
pub fn classify(bytes: []const u8, wide_buf: []u8) Verdict {
    if (bytes.len < 76) return .app;
    if (u32At(bytes, 0) != 0x4C or !std.mem.eql(u8, bytes[4..20], &lnk_clsid)) return .app;
    if (u32At(bytes, 24) & attr_directory != 0) return .not_app;
    const flags = u32At(bytes, 20);
    var pos: usize = 76;
    if (flags & flag_has_id_list != 0) {
        if (pos + 2 > bytes.len) return .app;
        pos += 2 + std.mem.readInt(u16, bytes[pos..][0..2], .little);
    }
    if (flags & flag_has_link_info == 0 or pos + 28 > bytes.len) return .app;
    const info_size = u32At(bytes, pos);
    const info_header = u32At(bytes, pos + 4);
    const info_flags = u32At(bytes, pos + 8);
    if (info_size < 28 or pos + info_size > bytes.len or info_flags & 1 == 0) return .app;
    const info = bytes[pos .. pos + info_size];
    var target: ?[]const u8 = null;
    if (info_header >= 0x24 and info.len >= 32) target = readUtf16Z(info, u32At(info, 28), wide_buf);
    if (target == null) target = readAnsiZ(info, u32At(info, 16));
    const t = std.mem.trim(u8, target orelse return .app, &std.ascii.whitespace);
    if (t.len == 0) return .app;
    if (t[t.len - 1] == '\\' or t[t.len - 1] == '/') return .not_app;
    return .{ .target = t };
}

/// Rust `Path::extension` for Windows paths: after the last dot of the file name.
pub fn pathExtension(path: []const u8) ?[]const u8 {
    const start = if (std.mem.lastIndexOfAny(u8, path, "\\/")) |i| i + 1 else 0;
    const file = path[start..];
    const dot = std.mem.lastIndexOfScalar(u8, file, '.') orelse return null;
    if (dot == 0) return null;
    return file[dot + 1 ..];
}

fn readAnsiZ(buf: []const u8, offset: usize) ?[]const u8 {
    if (offset == 0 or offset >= buf.len) return null;
    const s = buf[offset..];
    const end = std.mem.indexOfScalar(u8, s, 0) orelse s.len;
    return if (end == 0) null else s[0..end];
}

fn readUtf16Z(buf: []const u8, offset: usize, out: []u8) ?[]const u8 {
    if (offset == 0 or offset + 2 > buf.len) return null;
    var units: [512]u16 = undefined;
    var n: usize = 0;
    var i = offset;
    while (i + 1 < buf.len and n < units.len) : (i += 2) {
        const u = std.mem.readInt(u16, buf[i..][0..2], .little);
        if (u == 0) break;
        units[n] = u;
        n += 1;
    }
    if (n == 0) return null;
    const len = std.unicode.utf16LeToUtf8(out, units[0..n]) catch return null;
    return out[0..len];
}

const testing = std.testing;

fn buildLnk(buf: *std.ArrayList(u8), attrs: u32, local_path: ?[]const u8) ![]const u8 {
    const gpa = testing.allocator;
    try buf.appendNTimes(gpa, 0, 76);
    std.mem.writeInt(u32, buf.items[0..4], 0x4C, .little);
    @memcpy(buf.items[4..20], &lnk_clsid);
    std.mem.writeInt(u32, buf.items[20..24], if (local_path != null) flag_has_link_info else 0, .little);
    std.mem.writeInt(u32, buf.items[24..28], attrs, .little);
    if (local_path) |p| {
        const start = buf.items.len;
        try buf.appendNTimes(gpa, 0, 28);
        try buf.appendSlice(gpa, p);
        try buf.append(gpa, 0);
        const info = buf.items[start..];
        std.mem.writeInt(u32, info[0..4], @intCast(info.len), .little);
        std.mem.writeInt(u32, info[4..8], 28, .little);
        std.mem.writeInt(u32, info[8..12], 1, .little);
        std.mem.writeInt(u32, info[16..20], 28, .little);
    }
    return buf.items;
}

test "filters folder and document lnk shortcuts from apps (Rust vectors)" {
    const cases = [_]struct { u32, ?[]const u8, bool }{
        .{ 0x10, "E:\\3mf", false },
        .{ 0x00, "E:\\3mf\\", false },
        .{ 0x20, "D:\\docs\\manual.pdf", false },
        .{ 0x20, "C:\\Program Files\\Orca\\orca-slicer.exe", true },
        .{ 0x00, null, true },
        .{ 0x20, "C:\\Tools\\noext", false },
    };
    for (cases) |c| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(testing.allocator);
        try testing.expectEqual(c[2], isAppLnkBytes(try buildLnk(&buf, c[0], c[1])));
    }
    try testing.expect(isAppLnkBytes("short"));
    try testing.expectEqualStrings("exe", pathExtension("C:\\a.b\\x.exe").?);
    try testing.expect(pathExtension("C:\\a.b\\.hidden") == null);
}
