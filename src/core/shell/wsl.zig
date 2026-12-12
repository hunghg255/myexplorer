//! WSL distributions from HKCU\...\Lxss (VeloFiles' cloud_wsl.rs): read
//! from the registry only, so a stopped VM is never woken. Installed
//! (State 1) entries, Docker/Rancher data distros skipped, default first.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const reg = @import("../../platform/win32/reg.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
const lxss = "Software\\Microsoft\\Windows\\CurrentVersion\\Lxss";

pub fn shouldSkip(name: []const u8) bool {
    const t = std.mem.trim(u8, name, " \t\r\n");
    if (t.len == 0 or std.mem.indexOfAny(u8, t, "\\/\x00") != null) return true;
    return std.ascii.eqlIgnoreCase(t, "docker-desktop") or std.ascii.eqlIgnoreCase(t, "docker-desktop-data") or
        (t.len >= 20 and std.ascii.eqlIgnoreCase(t[0..20], "rancher-desktop-data"));
}

/// `\\wsl.localhost\<name>`
pub fn uncPath(a: Allocator, name: []const u8) ![]const u8 {
    return a.print("\\\\wsl.localhost\\{s}", .{std.mem.trim(u8, name, " \t\r\n")});
}

/// WSL 1 or 2 from the `Version` value, else bit 0x8 of `Flags`.
pub fn versionOf(version: ?u32, flags: ?u32) u32 {
    if (version) |v| {
        if (v == 1) return 1;
        if (v >= 2) return v;
    }
    return if ((flags orelse 0) & 0x8 != 0) 2 else 1;
}

fn lessThan(_: void, a: types.WslDistroItem, b: types.WslDistroItem) bool {
    if (a.is_default != b.is_default) return a.is_default;
    return std.ascii.lessThanIgnoreCase(a.name, b.name);
}

pub fn sort(items: []types.WslDistroItem) void {
    std.mem.sort(types.WslDistroItem, items, {}, lessThan);
}

/// The installed distributions, strings in `arena`; empty off Windows.
pub fn list(arena: Allocator) ![]types.WslDistroItem {
    if (!is_windows) return &.{};
    const root = reg.open(reg.HKEY_CURRENT_USER, lxss, reg.KEY_QUERY_VALUE | reg.KEY_ENUMERATE_SUB_KEYS) orelse return &.{};
    defer root.close();
    const default_guid = std.mem.trim(u8, root.string(arena, "DefaultDistribution") orelse "", " \t");
    var out: std.ArrayList(types.WslDistroItem) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (try root.subkeys(arena)) |guid| {
        const k = reg.open(reg.HKEY_CURRENT_USER, try arena.print("{s}\\{s}", .{ lxss, guid }), reg.KEY_QUERY_VALUE) orelse continue;
        defer k.close();
        if (k.dword("State")) |st| if (st != 1) continue;
        const raw = k.string(arena, "DistributionName") orelse continue;
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (shouldSkip(name)) continue;
        const lower = try std.ascii.allocLowerString(arena, name);
        if ((try seen.getOrPut(arena, lower)).found_existing) continue;
        try out.append(arena, .{
            .name = name,
            .path = try uncPath(arena, name),
            .version = versionOf(k.dword("Version"), k.dword("Flags")),
            .is_default = default_guid.len > 0 and std.ascii.eqlIgnoreCase(guid, default_guid),
        });
    }
    sort(out.items);
    return out.items;
}

test "distro names, paths and versions" {
    try std.testing.expect(shouldSkip("docker-desktop"));
    try std.testing.expect(shouldSkip("Rancher-Desktop-Data-2"));
    try std.testing.expect(shouldSkip("a/b"));
    try std.testing.expect(shouldSkip("  "));
    try std.testing.expect(!shouldSkip("Ubuntu-24.04"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("\\\\wsl.localhost\\Ubuntu", try uncPath(arena.allocator(), " Ubuntu "));
    try std.testing.expectEqual(@as(u32, 1), versionOf(1, 0x8));
    try std.testing.expectEqual(@as(u32, 2), versionOf(null, 0x8));
    try std.testing.expectEqual(@as(u32, 2), versionOf(2, null));
    try std.testing.expectEqual(@as(u32, 1), versionOf(0, 0));
    var items = [_]types.WslDistroItem{
        .{ .name = "debian", .path = "", .version = 2, .is_default = false },
        .{ .name = "Ubuntu", .path = "", .version = 2, .is_default = true },
        .{ .name = "Alpine", .path = "", .version = 1, .is_default = false },
    };
    sort(&items);
    try std.testing.expectEqualStrings("Ubuntu", items[0].name);
    try std.testing.expectEqualStrings("Alpine", items[1].name);
    if (!is_windows) try std.testing.expectEqual(@as(usize, 0), (try list(arena.allocator())).len);
}
