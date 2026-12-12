//! OS lists every window shares (VeloFiles' tabsHelpers.ts globals): drives,
//! cloud drives, WSL distributions, quick access, and change counters.
//! The app refreshes them from jobs and calls the `set*` functions, which
//! bump a counter only when the list really changed.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const Allocator = std.mem.Allocator;

pub const Drive = struct { path: []const u8, label: []const u8, total_bytes: u64 = 0, free_bytes: u64 = 0 };
pub const CloudDrive = struct { path: []const u8, label: []const u8, provider: []const u8 = "" };
pub const WslDistro = struct { name: []const u8, path: []const u8, version: u8 = 2, is_default: bool = false };

pub const Shared = struct {
    arena: std.heap.ArenaAllocator,
    drives: []const Drive = &.{},
    cloud_drives: []const CloudDrive = &.{},
    wsl: []const WslDistro = &.{},
    drives_version: u32 = 0,
    wsl_version: u32 = 0,
    trash_version: u32 = 0,
    /// Last drive refresh, for the 2 s minimum interval on focus.
    last_drives_refresh_ms: i64 = 0,

    pub fn init(gpa: Allocator) Shared {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(s: *Shared) void {
        s.arena.deinit();
    }

    fn dupeAll(s: *Shared, comptime T: type, list: []const T) ![]const T {
        const a = s.arena.allocator();
        const out = try a.alloc(T, list.len);
        for (list, out) |x, *o| {
            o.* = x;
            inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |n, FT| {
                if (FT == []const u8) @field(o, n) = try a.dupe(u8, @field(x, n));
            }
        }
        return out;
    }

    /// Stores the drive list; true when it changed.
    pub fn setDrives(s: *Shared, list: []const Drive, now_ms: i64) !bool {
        s.last_drives_refresh_ms = now_ms;
        if (eqlList(Drive, s.drives, list)) return false;
        s.drives = try s.dupeAll(Drive, list);
        s.drives_version +%= 1;
        return true;
    }

    pub fn setCloudDrives(s: *Shared, list: []const CloudDrive) !bool {
        if (eqlList(CloudDrive, s.cloud_drives, list)) return false;
        s.cloud_drives = try s.dupeAll(CloudDrive, list);
        s.drives_version +%= 1;
        return true;
    }

    pub fn setWsl(s: *Shared, list: []const WslDistro) !bool {
        if (eqlList(WslDistro, s.wsl, list)) return false;
        s.wsl = try s.dupeAll(WslDistro, list);
        s.wsl_version +%= 1;
        return true;
    }

    /// Whether a drive refresh on window focus is due (at most every 2 s).
    pub fn drivesRefreshDue(s: *const Shared, now_ms: i64, min_interval_ms: i64) bool {
        return s.last_drives_refresh_ms == 0 or now_ms - s.last_drives_refresh_ms >= min_interval_ms;
    }

    pub fn bumpTrash(s: *Shared) void {
        s.trash_version +%= 1;
    }

    /// The WSL distribution `path` belongs to.
    pub fn wslDistroFor(s: *const Shared, path: []const u8) ?WslDistro {
        if (str.trim(path).len == 0) return null;
        for (s.wsl) |d| if (paths.isSameOrBelow(path, d.path)) return d;
        return null;
    }

    pub fn isWslRoot(s: *const Shared, path: []const u8) bool {
        for (s.wsl) |d| if (paths.pathsEqual(d.path, path)) return true;
        return false;
    }
};

fn eqlList(comptime T: type, a: []const T, b: []const T) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |n, FT| {
            if (FT == []const u8) {
                if (!std.mem.eql(u8, @field(x, n), @field(y, n))) return false;
            } else if (@field(x, n) != @field(y, n)) return false;
        }
    }
    return true;
}

test "shared lists change detection" {
    const t = std.testing;
    var s = Shared.init(t.allocator);
    defer s.deinit();
    try t.expect(try s.setDrives(&.{.{ .path = "C:\\", .label = "OS", .total_bytes = 10 }}, 5));
    try t.expect(!(try s.setDrives(&.{.{ .path = "C:\\", .label = "OS", .total_bytes = 10 }}, 6)));
    try t.expectEqual(@as(u32, 1), s.drives_version);
    try t.expect(!s.drivesRefreshDue(1000, 2000));
    try t.expect(s.drivesRefreshDue(2006, 2000));
    try t.expect(try s.setWsl(&.{.{ .name = "Ubuntu", .path = "\\\\wsl.localhost\\Ubuntu" }}));
    try t.expect(s.isWslRoot("\\\\wsl.localhost\\ubuntu\\"));
    try t.expectEqualStrings("Ubuntu", s.wslDistroFor("\\\\wsl.localhost\\Ubuntu\\home").?.name);
}
