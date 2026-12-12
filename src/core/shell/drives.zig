//! Mounted drives (VeloFiles' drives.rs): every logical drive letter with
//! its label ("Data (D:)", "Local Disk (C:)" without one), total and free
//! bytes (0 when the drive is not ready). Elsewhere: "/" and the block
//! devices of /proc/mounts.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const api = @import("../../platform/win32/shell_api.zig");

const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;

/// "Data (D:)" or "Local Disk (D:)".
pub fn driveLabel(a: Allocator, volume: []const u8, letter: u8) ![]const u8 {
    const v = std.mem.trim(u8, volume, " \t");
    if (v.len == 0) return a.print("Local Disk ({c}:)", .{letter});
    return a.print("{s} ({c}:)", .{ v, letter });
}

/// The drives, strings in `arena`.
pub fn list(arena: Allocator, io: std.Io) ![]types.DriveInfo {
    if (is_windows) return listWindows(arena);
    return listMounts(arena, io);
}

fn listWindows(arena: Allocator) ![]types.DriveInfo {
    var out: std.ArrayList(types.DriveInfo) = .empty;
    // No "insert a disk" dialog for empty card readers.
    const old = api.SetErrorMode(0x0001);
    defer _ = api.SetErrorMode(old);
    const mask = api.GetLogicalDrives();
    for (0..26) |bit| {
        if (mask & (@as(u32, 1) << @intCast(bit)) == 0) continue;
        const letter: u8 = 'A' + @as(u8, @intCast(bit));
        const root = [_:0]u16{ letter, ':', '\\' };
        var avail: u64 = 0;
        var total: u64 = 0;
        var free: u64 = 0;
        const ok = api.GetDiskFreeSpaceExW(&root, &avail, &total, &free) != 0;
        var name: [261]u16 = @splat(0);
        var vol: []const u8 = "";
        if (api.GetVolumeInformationW(&root, &name, name.len, null, null, null, null, 0) != 0) {
            vol = api.fromWide(arena, &name) catch "";
        }
        try out.append(arena, .{
            .label = try driveLabel(arena, vol, letter),
            .path = try arena.dupe(u8, &.{ letter, ':', '\\' }),
            .total_bytes = if (ok) total else 0,
            .free_bytes = if (ok) avail else 0,
            .volume_label = std.mem.trim(u8, vol, " \t"),
            .kind = kindOf(api.GetDriveTypeW(&root)),
        });
    }
    return out.items;
}

fn kindOf(t: u32) types.DriveKind {
    return switch (t) {
        2 => .removable,
        3 => .fixed,
        4 => .remote,
        5 => .cdrom,
        6 => .ramdisk,
        else => .unknown,
    };
}

fn listMounts(arena: Allocator, io: std.Io) ![]types.DriveInfo {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, "/proc/mounts", arena, .limited(1 << 20)) catch "";
    return parseMounts(arena, raw);
}

/// "/" first, then each `/dev/...` mount point once (octal escapes decoded).
pub fn parseMounts(arena: Allocator, raw: []const u8) ![]types.DriveInfo {
    var out: std.ArrayList(types.DriveInfo) = .empty;
    try out.append(arena, .{ .label = "Root", .path = "/", .total_bytes = 0, .free_bytes = 0, .kind = .fixed });
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const dev = f.next() orelse continue;
        const mnt_raw = f.next() orelse continue;
        if (!std.mem.startsWith(u8, dev, "/dev/") or std.mem.startsWith(u8, dev, "/dev/loop")) continue;
        const mnt = try unescapeMount(arena, mnt_raw);
        if (std.mem.eql(u8, mnt, "/") or std.mem.startsWith(u8, mnt, "/boot") or std.mem.startsWith(u8, mnt, "/snap")) continue;
        var seen = false;
        for (out.items) |d| if (std.mem.eql(u8, d.path, mnt)) {
            seen = true;
        };
        if (seen) continue;
        const name = std.fs.path.basename(mnt);
        try out.append(arena, .{ .label = if (name.len > 0) name else mnt, .path = mnt, .total_bytes = 0, .free_bytes = 0, .volume_label = name, .kind = if (std.mem.startsWith(u8, mnt, "/media") or std.mem.startsWith(u8, mnt, "/run/media")) .removable else .fixed });
    }
    return out.items;
}

fn unescapeMount(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 4 <= s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8)) |c| {
                try out.append(a, c);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    return out.items;
}

test "drive labels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Local Disk (C:)", try driveLabel(a, "  ", 'C'));
    try std.testing.expectEqualStrings("Data (D:)", try driveLabel(a, " Data ", 'D'));
}

test "mounts parse to drives" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const raw =
        \\proc /proc proc rw 0 0
        \\/dev/sda1 / ext4 rw 0 0
        \\/dev/sdb1 /media/me/USB\040Stick vfat rw 0 0
        \\/dev/loop3 /snap/x squashfs ro 0 0
        \\/dev/sdc1 /data ext4 rw 0 0
        \\/dev/sdc1 /data ext4 rw 0 0
    ;
    const d = try parseMounts(arena.allocator(), raw);
    try std.testing.expectEqual(@as(usize, 3), d.len);
    try std.testing.expectEqualStrings("/", d[0].path);
    try std.testing.expectEqualStrings("/media/me/USB Stick", d[1].path);
    try std.testing.expectEqual(types.DriveKind.removable, d[1].kind);
    try std.testing.expectEqualStrings("data", d[2].label);
}
