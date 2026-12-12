//! Win32 bindings for core/disktree and core/git: compressed file sizes,
//! heap compaction, drive types and overlapped directory change reads.
const std = @import("std");
const fs = @import("fs.zig");

pub const HANDLE = fs.HANDLE;
pub const BOOL = fs.BOOL;

pub const FILE_ATTRIBUTE_SPARSE_FILE: u32 = 0x200;
pub const FILE_ATTRIBUTE_COMPRESSED: u32 = 0x800;
pub const FILE_ATTRIBUTE_RECALL_ON_OPEN: u32 = 0x40000;
pub const FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS: u32 = 0x400000;

pub const DRIVE_FIXED: u32 = 3;
pub const DRIVE_RAMDISK: u32 = 6;

pub const FILE_LIST_DIRECTORY: u32 = 0x1;
pub const FILE_SHARE_ALL: u32 = 0x7;
pub const OPEN_EXISTING: u32 = 3;
pub const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x02000000;
pub const FILE_FLAG_OVERLAPPED: u32 = 0x40000000;
pub const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x1;
pub const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x2;
pub const FILE_NOTIFY_CHANGE_SIZE: u32 = 0x8;
pub const FILE_NOTIFY_CHANGE_LAST_WRITE: u32 = 0x10;
pub const ERROR_OPERATION_ABORTED: u32 = 995;
pub const ERROR_IO_PENDING: u32 = 997;
pub const WAIT_OBJECT_0: u32 = 0;
pub const INVALID_HANDLE_VALUE: usize = std.math.maxInt(usize);

pub const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?HANDLE = null,
};

pub const FILE_NOTIFY_INFORMATION = extern struct {
    NextEntryOffset: u32,
    Action: u32,
    FileNameLength: u32,
    // FileName: [FileNameLength / 2]u16 follows.
};

pub extern "kernel32" fn GetCompressedFileSizeW(name: [*:0]const u16, high: *u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetProcessHeap() callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn HeapCompact(heap: HANDLE, flags: u32) callconv(.winapi) usize;
pub extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) usize;
pub extern "kernel32" fn ReadDirectoryChangesW(h: HANDLE, buf: *anyopaque, len: u32, subtree: BOOL, filter: u32, returned: ?*u32, ov: *OVERLAPPED, completion: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*OVERLAPPED) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetOverlappedResult(h: HANDLE, ov: *OVERLAPPED, transferred: *u32, wait: BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn ResetEvent(h: HANDLE) callconv(.winapi) BOOL;

/// The size a file takes on disk when it is sparse or compressed, else null.
pub fn compressedSize(path_w: [*:0]const u16) ?u64 {
    var high: u32 = 0;
    const low = GetCompressedFileSizeW(path_w, &high);
    if (low == std.math.maxInt(u32) and fs.GetLastError() != 0) return null;
    return (@as(u64, high) << 32) | low;
}

/// Gives freed heap pages back after a big tree is released.
pub fn compactHeap() void {
    if (GetProcessHeap()) |h| _ = HeapCompact(h, 0);
}

/// True for fixed and RAM drives of a `C:\...` path (UNC and others: false).
pub fn isLocalFixedDrive(path: []const u8) bool {
    var p = path;
    if (std.mem.startsWith(u8, p, "\\\\?\\") or std.mem.startsWith(u8, p, "\\\\.\\")) p = p[4..];
    if (p.len < 2 or !std.ascii.isAlphabetic(p[0]) or p[1] != ':') return false;
    const root = [_:0]u16{ std.ascii.toUpper(p[0]), ':', '\\', 0 };
    const kind = GetDriveTypeW(&root);
    return kind == DRIVE_FIXED or kind == DRIVE_RAMDISK;
}
