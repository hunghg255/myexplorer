//! Win32 bindings for the NTFS index of core/search: fixed drives and file
//! systems, raw volume handles, MFT enumeration (FSCTL_ENUM_USN_DATA), the
//! USN journal (FSCTL_QUERY_USN_JOURNAL, FSCTL_READ_USN_JOURNAL) and
//! ReadDirectoryChangesW for other file systems. Windows only.
const std = @import("std");

pub const HANDLE = *anyopaque;
pub const BOOL = i32;
pub const INVALID_HANDLE_VALUE: usize = std.math.maxInt(usize);

pub const DRIVE_FIXED: u32 = 3;
pub const GENERIC_READ: u32 = 0x80000000;
pub const FILE_LIST_DIRECTORY: u32 = 0x1;
pub const FILE_SHARE_ALL: u32 = 0x7;
pub const OPEN_EXISTING: u32 = 3;
pub const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x02000000;
pub const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
pub const FILE_NOTIFY_CHANGE_FILE_NAME: u32 = 0x1;
pub const FILE_NOTIFY_CHANGE_DIR_NAME: u32 = 0x2;
pub const FILE_ACTION_ADDED: u32 = 1;
pub const FILE_ACTION_REMOVED: u32 = 2;
pub const FILE_ACTION_RENAMED_OLD_NAME: u32 = 4;
pub const FILE_ACTION_RENAMED_NEW_NAME: u32 = 5;
pub const SEM_FAILCRITICALERRORS: u32 = 0x0001;

pub const FSCTL_ENUM_USN_DATA: u32 = 0x000900B3;
pub const FSCTL_READ_USN_JOURNAL: u32 = 0x000900BB;
pub const FSCTL_QUERY_USN_JOURNAL: u32 = 0x000900F4;

pub const USN_REASON_FILE_CREATE: u32 = 0x00000100;
pub const USN_REASON_FILE_DELETE: u32 = 0x00000200;
pub const USN_REASON_RENAME_OLD_NAME: u32 = 0x00001000;
pub const USN_REASON_RENAME_NEW_NAME: u32 = 0x00002000;
pub const USN_REASON_CLOSE: u32 = 0x80000000;

pub const MFT_ENUM_DATA_V0 = extern struct {
    StartFileReferenceNumber: u64,
    LowUsn: i64,
    HighUsn: i64,
};

pub const USN_JOURNAL_DATA_V0 = extern struct {
    UsnJournalID: u64 = 0,
    FirstUsn: i64 = 0,
    NextUsn: i64 = 0,
    LowestValidUsn: i64 = 0,
    MaxUsn: i64 = 0,
    MaximumSize: u64 = 0,
    AllocationDelta: u64 = 0,
};

pub const READ_USN_JOURNAL_DATA_V0 = extern struct {
    StartUsn: i64,
    ReasonMask: u32,
    ReturnOnlyOnClose: u32,
    Timeout: u64,
    BytesToWaitFor: u64,
    UsnJournalID: u64,
};

pub const USN_RECORD_V2 = extern struct {
    RecordLength: u32,
    MajorVersion: u16,
    MinorVersion: u16,
    FileReferenceNumber: u64,
    ParentFileReferenceNumber: u64,
    Usn: i64,
    TimeStamp: i64,
    Reason: u32,
    SourceInfo: u32,
    SecurityId: u32,
    FileAttributes: u32,
    FileNameLength: u16,
    FileNameOffset: u16,
    // FileName: [FileNameLength / 2]u16 at FileNameOffset.
};

pub const FILE_NOTIFY_INFORMATION = extern struct {
    NextEntryOffset: u32,
    Action: u32,
    FileNameLength: u32,
    // FileName: [FileNameLength / 2]u16 follows.
};

pub extern "kernel32" fn GetLogicalDriveStringsW(len: u32, buf: [*]u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetDriveTypeW(root: [*:0]const u16) callconv(.winapi) u32;
pub extern "kernel32" fn GetVolumeInformationW(root: [*:0]const u16, name: ?[*]u16, name_len: u32, serial: ?*u32, max_comp: ?*u32, flags: ?*u32, fs_name: ?[*]u16, fs_len: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetErrorMode(mode: u32) callconv(.winapi) u32;
pub extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, sa: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) usize;
pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn DeviceIoControl(h: HANDLE, code: u32, in_buf: ?*const anyopaque, in_len: u32, out_buf: ?*anyopaque, out_len: u32, returned: ?*u32, ov: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn ReadDirectoryChangesW(h: HANDLE, buf: *anyopaque, len: u32, subtree: BOOL, filter: u32, returned: ?*u32, ov: ?*anyopaque, completion: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn CancelIoEx(h: HANDLE, ov: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;

pub fn handle(raw: usize) ?HANDLE {
    if (raw == INVALID_HANDLE_VALUE or raw == 0) return null;
    return @ptrFromInt(raw);
}

comptime {
    std.debug.assert(@sizeOf(MFT_ENUM_DATA_V0) == 24);
    std.debug.assert(@sizeOf(USN_JOURNAL_DATA_V0) == 56);
    std.debug.assert(@sizeOf(READ_USN_JOURNAL_DATA_V0) == 40);
    std.debug.assert(@offsetOf(USN_RECORD_V2, "FileNameLength") == 56);
    std.debug.assert(@sizeOf(USN_RECORD_V2) == 64);
}

test "usn structs match the Windows SDK layout" {
    try std.testing.expectEqual(@as(usize, 58), @offsetOf(USN_RECORD_V2, "FileNameOffset"));
}
