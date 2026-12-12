//! Win32 bindings for a Windows service process: the SCM dispatcher and
//! status reporting, working-set trimming and CreateProcessW (to run
//! sc.exe without a console window). Windows only.
const std = @import("std");

pub const HANDLE = *anyopaque;
pub const BOOL = i32;

pub const SERVICE_WIN32_OWN_PROCESS: u32 = 0x10;
pub const SERVICE_STOPPED: u32 = 1;
pub const SERVICE_START_PENDING: u32 = 2;
pub const SERVICE_STOP_PENDING: u32 = 3;
pub const SERVICE_RUNNING: u32 = 4;
pub const SERVICE_ACCEPT_STOP: u32 = 0x1;
pub const SERVICE_ACCEPT_SHUTDOWN: u32 = 0x4;
pub const SERVICE_CONTROL_STOP: u32 = 1;
pub const SERVICE_CONTROL_INTERROGATE: u32 = 4;
pub const SERVICE_CONTROL_SHUTDOWN: u32 = 5;
pub const NO_ERROR: u32 = 0;

pub const CREATE_NO_WINDOW: u32 = 0x08000000;
pub const CREATE_UNICODE_ENVIRONMENT: u32 = 0x00000400;
pub const INFINITE: u32 = 0xFFFFFFFF;

pub const SERVICE_STATUS = extern struct {
    dwServiceType: u32 = SERVICE_WIN32_OWN_PROCESS,
    dwCurrentState: u32,
    dwControlsAccepted: u32 = 0,
    dwWin32ExitCode: u32 = NO_ERROR,
    dwServiceSpecificExitCode: u32 = 0,
    dwCheckPoint: u32 = 0,
    dwWaitHint: u32 = 0,
};

pub const ServiceMain = *const fn (argc: u32, argv: ?[*]?[*:0]u16) callconv(.winapi) void;
pub const HandlerEx = *const fn (control: u32, event_type: u32, event_data: ?*anyopaque, context: ?*anyopaque) callconv(.winapi) u32;

pub const SERVICE_TABLE_ENTRYW = extern struct {
    lpServiceName: ?[*:0]const u16,
    lpServiceProc: ?ServiceMain,
};

pub const STARTUPINFOW = extern struct {
    cb: u32 = @sizeOf(STARTUPINFOW),
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?HANDLE = null,
    hStdOutput: ?HANDLE = null,
    hStdError: ?HANDLE = null,
};

pub const PROCESS_INFORMATION = extern struct {
    hProcess: ?HANDLE = null,
    hThread: ?HANDLE = null,
    dwProcessId: u32 = 0,
    dwThreadId: u32 = 0,
};

pub extern "advapi32" fn StartServiceCtrlDispatcherW(table: [*]const SERVICE_TABLE_ENTRYW) callconv(.winapi) BOOL;
pub extern "advapi32" fn RegisterServiceCtrlHandlerExW(name: [*:0]const u16, handler: HandlerEx, context: ?*anyopaque) callconv(.winapi) ?HANDLE;
pub extern "advapi32" fn SetServiceStatus(h: HANDLE, status: *const SERVICE_STATUS) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
pub extern "kernel32" fn SetProcessWorkingSetSize(process: HANDLE, min: usize, max: usize) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmd: ?[*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: BOOL, flags: u32, env: ?*anyopaque, dir: ?[*:0]const u16, si: *STARTUPINFOW, pi: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
pub extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: u32) callconv(.winapi) u32;
pub extern "kernel32" fn GetExitCodeProcess(h: HANDLE, code: *u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
pub extern "kernel32" fn CopyFileW(src: [*:0]const u16, dst: [*:0]const u16, fail_if_exists: BOOL) callconv(.winapi) BOOL;
pub extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) BOOL;
pub extern "kernel32" fn RemoveDirectoryW(path: [*:0]const u16) callconv(.winapi) BOOL;
pub extern "kernel32" fn CreateDirectoryW(path: [*:0]const u16, sa: ?*anyopaque) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;

/// Returns the process's pages to the OS (SetProcessWorkingSetSize(-1, -1)).
pub fn trimWorkingSet() void {
    _ = SetProcessWorkingSetSize(GetCurrentProcess(), std.math.maxInt(usize), std.math.maxInt(usize));
}

test "service bindings layout" {
    try std.testing.expectEqual(@as(usize, 28), @sizeOf(SERVICE_STATUS));
    try std.testing.expectEqual(@as(usize, if (@sizeOf(usize) == 8) 104 else 68), @sizeOf(STARTUPINFOW));
}
