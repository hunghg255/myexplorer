//! The Windows version label (VeloFiles' os_info.rs): build >= 22000 is
//! Windows 11 (ProductName still says 10 on many 11 builds).
const std = @import("std");
const builtin = @import("builtin");
const reg = @import("../../platform/win32/reg.zig");

const Allocator = std.mem.Allocator;

/// "Windows 11 24H2 (Build 26100)"; null for build 0.
pub fn formatWindowsVersionLabel(a: Allocator, build: u32, display_version: ?[]const u8) !?[]const u8 {
    if (build == 0) return null;
    const family = if (build >= 22000) "Windows 11" else if (build >= 10240) "Windows 10" else "Windows";
    const dv = if (display_version) |d| std.mem.trim(u8, d, " \t\r\n") else "";
    if (dv.len > 0) return try a.print("{s} {s} (Build {d})", .{ family, dv, build });
    return try a.print("{s} (Build {d})", .{ family, build });
}

/// The host's label from HKLM CurrentVersion; null off Windows.
pub fn osVersionLabel(a: Allocator) !?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    const k = reg.open(reg.HKEY_LOCAL_MACHINE, "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion", reg.KEY_QUERY_VALUE) orelse return null;
    defer k.close();
    const build_str = readSz(a, k, "CurrentBuildNumber") orelse readSz(a, k, "CurrentBuild") orelse return null;
    const build = std.fmt.parseInt(u32, build_str, 10) catch return null;
    return formatWindowsVersionLabel(a, build, readSz(a, k, "DisplayVersion") orelse readSz(a, k, "ReleaseId"));
}

fn readSz(a: Allocator, k: reg.Key, name: []const u8) ?[]const u8 {
    var kind: u32 = 0;
    const v = k.stringKind(a, name, &kind) orelse return null;
    if (kind != reg.REG_SZ) return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len == 0) null else t;
}

test "Windows 11 and 10 by build number" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Windows 11 24H2 (Build 26100)", (try formatWindowsVersionLabel(a, 26100, "24H2")).?);
    try std.testing.expectEqualStrings("Windows 11 (Build 22000)", (try formatWindowsVersionLabel(a, 22000, null)).?);
    try std.testing.expectEqualStrings("Windows 10 22H2 (Build 19045)", (try formatWindowsVersionLabel(a, 19045, "22H2")).?);
    try std.testing.expectEqualStrings("Windows (Build 9600)", (try formatWindowsVersionLabel(a, 9600, "  ")).?);
    try std.testing.expect((try formatWindowsVersionLabel(a, 0, "24H2")) == null);
    const host = try osVersionLabel(a);
    if (builtin.os.tag == .windows) try std.testing.expect(std.mem.startsWith(u8, host.?, "Windows")) else try std.testing.expect(host == null);
}
