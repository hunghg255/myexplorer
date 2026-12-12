//! Win32 bindings for core/fs: directory enumeration with attributes,
//! attribute queries, known folders and change notifications.
const std = @import("std");
const com = @import("com.zig");

pub const BOOL = i32;
pub const HANDLE = *anyopaque;
pub const INVALID_HANDLE: usize = std.math.maxInt(usize);

pub const FILETIME = extern struct { lo: u32 = 0, hi: u32 = 0 };

pub const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    dwReserved0: u32,
    dwReserved1: u32,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};

pub const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};

pub const FILE_ATTRIBUTE_READONLY: u32 = 0x1;
pub const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
pub const FILE_ATTRIBUTE_SYSTEM: u32 = 0x4;
pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
pub const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
pub const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
pub const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFF_FFFF;

pub const FindExInfoBasic: i32 = 1;
pub const FindExSearchNameMatch: i32 = 0;
pub const FIND_FIRST_EX_LARGE_FETCH: u32 = 2;
pub const GetFileExInfoStandard: i32 = 0;

pub const ERROR_FILE_NOT_FOUND: u32 = 2;
pub const ERROR_PATH_NOT_FOUND: u32 = 3;
pub const ERROR_ACCESS_DENIED: u32 = 5;
pub const ERROR_NO_MORE_FILES: u32 = 18;
pub const ERROR_DIRECTORY: u32 = 267;

pub const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x1;
pub const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x2;
pub const FILE_NOTIFY_CHANGE_ATTRIBUTES: u32 = 0x4;
pub const FILE_NOTIFY_CHANGE_SIZE: u32 = 0x8;
pub const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x10;
pub const INFINITE: u32 = 0xFFFF_FFFF;

pub extern "kernel32" fn FindFirstFileExW(name: [*:0]const u16, info_level: i32, data: *WIN32_FIND_DATAW, search_op: i32, filter: ?*anyopaque, flags: u32) callconv(.winapi) usize;
pub extern "kernel32" fn FindNextFileW(h: HANDLE, data: *WIN32_FIND_DATAW) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindClose(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileAttributesExW(name: [*:0]const u16, level: i32, data: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn SetFileAttributesW(name: [*:0]const u16, attrs: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: ?[*]u16, size: u32) callconv(.winapi) u32;

pub extern "kernel32" fn FindFirstChangeNotificationW(dir: [*:0]const u16, subtree: BOOL, filter: u32) callconv(.winapi) usize;
pub extern "kernel32" fn FindNextChangeNotification(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn FindCloseChangeNotification(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateEventW(attrs: ?*anyopaque, manual: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn SetEvent(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn WaitForMultipleObjects(n: u32, handles: [*]const HANDLE, all: BOOL, ms: u32) callconv(.winapi) u32;

pub extern "shell32" fn SHGetKnownFolderPath(id: *const com.GUID, flags: u32, token: ?HANDLE, path: *?[*:0]u16) callconv(.winapi) com.HRESULT;
pub extern "ole32" fn CoTaskMemFree(p: ?*anyopaque) callconv(.winapi) void;

pub const FOLDERID_Profile = com.GUID.parse("5E6C858F-0E22-4760-9AFE-EA3317B67173");
pub const FOLDERID_Desktop = com.GUID.parse("B4BFCC3A-DB2C-424C-B029-7FE99A87C641");
pub const FOLDERID_Downloads = com.GUID.parse("374DE290-123F-4565-9164-39C4925E467B");
pub const FOLDERID_Documents = com.GUID.parse("FDD39AD0-238F-46AF-ADB4-6C85480369C7");
pub const FOLDERID_Pictures = com.GUID.parse("33E28130-4E1E-4676-835A-98395C3BC3BB");
pub const FOLDERID_Music = com.GUID.parse("4BD8D571-6D19-48D3-BE97-422220080E43");
pub const FOLDERID_Videos = com.GUID.parse("18989B1D-99B5-455B-841C-AB7C74E4DDFC");

/// FILETIME (100 ns since 1601) to milliseconds since the Unix epoch; 0 for unset.
pub fn filetimeToUnixMs(ft: FILETIME) i64 {
    const v: u64 = (@as(u64, ft.hi) << 32) | ft.lo;
    if (v == 0) return 0;
    const unix_100ns: i64 = @as(i64, @intCast(v)) - 116_444_736_000_000_000;
    return @divFloor(unix_100ns, 10_000);
}

/// `path` as a null-terminated UTF-16 string for Win32, with the `\\?\`
/// prefix when it is long (240 units or more), as VeloFiles does.
pub fn widePath(gpa: std.mem.Allocator, path: []const u8) ![:0]u16 {
    const long = path.len >= 240 and !std.mem.startsWith(u8, path, "\\\\?\\") and !std.mem.startsWith(u8, path, "\\\\.\\");
    if (!long) return std.unicode.wtf8ToWtf16LeAllocZ(gpa, path);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    if (std.mem.startsWith(u8, path, "\\\\")) {
        try buf.appendSlice(gpa, "\\\\?\\UNC\\");
        try buf.appendSlice(gpa, path[2..]);
    } else if (path.len > 1 and path[1] == ':') {
        try buf.appendSlice(gpa, "\\\\?\\");
        try buf.appendSlice(gpa, path);
    } else {
        try buf.appendSlice(gpa, path);
    }
    for (buf.items) |*c| if (c.* == '/') {
        c.* = '\\';
    };
    return std.unicode.wtf8ToWtf16LeAllocZ(gpa, buf.items);
}

test "filetime converts to unix ms" {
    // 2000-01-01T00:00:00Z = 946684800000 ms.
    const v: u64 = 116_444_736_000_000_000 + 946_684_800_000 * 10_000;
    try std.testing.expectEqual(@as(i64, 946_684_800_000), filetimeToUnixMs(.{ .lo = @truncate(v), .hi = @intCast(v >> 32) }));
    try std.testing.expectEqual(@as(i64, 0), filetimeToUnixMs(.{}));
}
