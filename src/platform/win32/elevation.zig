//! Win32 bindings for core/search and the index service: token elevation,
//! ShellExecuteExW (open, `runas`), the executable path and environment
//! variables. Windows only; callers check `builtin.os.tag`.
const std = @import("std");

pub const HANDLE = *anyopaque;
pub const BOOL = i32;

pub const TOKEN_QUERY: u32 = 0x0008;
pub const TokenElevation: i32 = 20;
pub const SW_HIDE: i32 = 0;
pub const SW_SHOWNORMAL: i32 = 1;
pub const SEE_MASK_NOCLOSEPROCESS: u32 = 0x00000040;
pub const SEE_MASK_FLAG_NO_UI: u32 = 0x00000400;
pub const SEE_MASK_NOASYNC: u32 = 0x00000100;
pub const ERROR_CANCELLED: u32 = 1223;

pub const SHELLEXECUTEINFOW = extern struct {
    cbSize: u32 = @sizeOf(SHELLEXECUTEINFOW),
    fMask: u32 = 0,
    hwnd: ?*anyopaque = null,
    lpVerb: ?[*:0]const u16 = null,
    lpFile: ?[*:0]const u16 = null,
    lpParameters: ?[*:0]const u16 = null,
    lpDirectory: ?[*:0]const u16 = null,
    nShow: i32 = SW_SHOWNORMAL,
    hInstApp: ?*anyopaque = null,
    lpIDList: ?*anyopaque = null,
    lpClass: ?[*:0]const u16 = null,
    hkeyClass: ?*anyopaque = null,
    dwHotKey: u32 = 0,
    hIconOrMonitor: ?*anyopaque = null,
    hProcess: ?HANDLE = null,
};

pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
pub extern "kernel32" fn GetModuleFileNameW(module: ?*anyopaque, buf: [*]u16, size: u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: ?[*]u16, size: u32) callconv(.winapi) u32;
pub extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) BOOL;
pub extern "advapi32" fn GetTokenInformation(token: HANDLE, class: i32, info: ?*anyopaque, len: u32, ret_len: *u32) callconv(.winapi) BOOL;
pub extern "shell32" fn ShellExecuteExW(info: *SHELLEXECUTEINFOW) callconv(.winapi) BOOL;

/// Whether this process runs elevated (TokenElevation).
pub fn isElevated() bool {
    var token: HANDLE = undefined;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return false;
    defer _ = CloseHandle(token);
    var elevated: u32 = 0;
    var len: u32 = 0;
    if (GetTokenInformation(token, TokenElevation, &elevated, @sizeOf(u32), &len) == 0) return false;
    return elevated != 0;
}

/// UTF-16 of `s`, null-terminated, allocated.
pub fn wideZ(gpa: std.mem.Allocator, s: []const u8) ![:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(gpa, s);
}

pub const ExecError = error{ Cancelled, Failed, OutOfMemory, InvalidWtf8 };

/// ShellExecuteExW: `verb` null opens with the default handler, "runas" elevates.
pub fn shellExecute(gpa: std.mem.Allocator, verb: ?[]const u8, file: []const u8, params: ?[]const u8, dir: ?[]const u8, show: i32) ExecError!void {
    const file_w = try wideZ(gpa, file);
    defer gpa.free(file_w);
    const verb_w = if (verb) |v| try wideZ(gpa, v) else null;
    defer if (verb_w) |v| gpa.free(v);
    const params_w = if (params) |p| try wideZ(gpa, p) else null;
    defer if (params_w) |p| gpa.free(p);
    const dir_w = if (dir) |d| try wideZ(gpa, d) else null;
    defer if (dir_w) |d| gpa.free(d);
    var info: SHELLEXECUTEINFOW = .{
        .fMask = SEE_MASK_NOASYNC,
        .lpVerb = if (verb_w) |v| v.ptr else null,
        .lpFile = file_w.ptr,
        .lpParameters = if (params_w) |p| p.ptr else null,
        .lpDirectory = if (dir_w) |d| d.ptr else null,
        .nShow = show,
    };
    if (ShellExecuteExW(&info) != 0) return;
    return if (GetLastError() == ERROR_CANCELLED) error.Cancelled else error.Failed;
}

/// The running executable's path (UTF-8, allocated).
pub fn exePath(gpa: std.mem.Allocator) ![]u8 {
    var buf: [32768]u16 = undefined;
    const n = GetModuleFileNameW(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return error.Unexpected;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..n]);
}

/// An environment variable (UTF-8, allocated), null when unset or empty.
pub fn getEnv(gpa: std.mem.Allocator, name: []const u8) ?[]u8 {
    var name_buf: [128]u16 = undefined;
    const n = std.unicode.wtf8ToWtf16Le(name_buf[0 .. name_buf.len - 1], name) catch return null;
    name_buf[n] = 0;
    var buf: [32768]u16 = undefined;
    const len = GetEnvironmentVariableW(@ptrCast(&name_buf), &buf, buf.len);
    if (len == 0 or len >= buf.len) return null;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..len]) catch null;
}

test "elevation bindings compile" {
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 8) 112 else 60), @sizeOf(SHELLEXECUTEINFOW));
}
