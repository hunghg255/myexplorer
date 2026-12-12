//! Logical drives for the sidebar's "This PC" and the Home view: letters,
//! volume labels, total and free bytes (GetLogicalDrives,
//! GetVolumeInformationW, GetDiskFreeSpaceExW). Windows only; callers use
//! `list`, which returns nothing elsewhere.
const std = @import("std");
const builtin = @import("builtin");

pub const Drive = struct {
    /// "C:\\"
    path: []const u8,
    /// "Local Disk", the volume label, or "" when it has none.
    label: []const u8,
    total_bytes: u64,
    free_bytes: u64,
    removable: bool,
};

extern "kernel32" fn GetLogicalDrives() callconv(.winapi) u32;
extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn GetDiskFreeSpaceExW(root: [*:0]const u16, avail: ?*u64, total: ?*u64, free: ?*u64) callconv(.winapi) i32;
extern "kernel32" fn GetVolumeInformationW(root: [*:0]const u16, name: ?[*]u16, name_len: u32, serial: ?*u32, max_comp: ?*u32, flags: ?*u32, fs_name: ?[*]u16, fs_len: u32) callconv(.winapi) i32;
extern "kernel32" fn SetErrorMode(mode: u32) callconv(.winapi) u32;

const DRIVE_REMOVABLE = 2;
const DRIVE_FIXED = 3;
const DRIVE_REMOTE = 4;
const DRIVE_CDROM = 5;
const DRIVE_RAMDISK = 6;
const SEM_FAILCRITICALERRORS = 0x0001;

/// The ready drives, strings in `arena`. Empty off Windows.
pub fn list(arena: std.mem.Allocator) ![]Drive {
    if (builtin.os.tag != .windows) return &.{};
    var out: std.ArrayList(Drive) = .empty;
    // No "insert a disk" dialog for empty card readers.
    const old = SetErrorMode(SEM_FAILCRITICALERRORS);
    defer _ = SetErrorMode(old);
    const mask = GetLogicalDrives();
    var i: u5 = 0;
    while (i < 26) : (i += 1) {
        if (mask & (@as(u32, 1) << i) == 0) continue;
        const letter: u8 = 'A' + @as(u8, i);
        const root = [_:0]u16{ letter, ':', '\\' };
        const kind = GetDriveTypeW(&root);
        if (kind != DRIVE_FIXED and kind != DRIVE_REMOVABLE and kind != DRIVE_REMOTE and kind != DRIVE_RAMDISK and kind != DRIVE_CDROM) continue;
        var total: u64 = 0;
        var free: u64 = 0;
        if (GetDiskFreeSpaceExW(&root, &free, &total, null) == 0) continue;
        var name: [261]u16 = undefined;
        var label: []const u8 = "";
        if (GetVolumeInformationW(&root, &name, name.len, null, null, null, null, 0) != 0) {
            const n = std.mem.indexOfScalar(u16, &name, 0) orelse 0;
            label = std.unicode.utf16LeToUtf8Alloc(arena, name[0..n]) catch "";
        }
        try out.append(arena, .{
            .path = try arena.dupe(u8, &.{ letter, ':', '\\' }),
            .label = label,
            .total_bytes = total,
            .free_bytes = free,
            .removable = kind == DRIVE_REMOVABLE or kind == DRIVE_CDROM,
        });
    }
    return out.items;
}

test "drives list compiles and is empty off Windows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = try list(arena.allocator());
    if (builtin.os.tag != .windows) try std.testing.expectEqual(@as(usize, 0), d.len);
}
