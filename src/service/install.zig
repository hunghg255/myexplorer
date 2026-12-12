//! `--install` / `--uninstall` of the service executable (Rust
//! `install_self` / `uninstall_self`), run elevated by the app: copy to
//! `%ProgramData%\MyExplorer\`, register with sc.exe (auto start, restart on
//! failure) and start; or stop, delete and remove the copy. sc.exe runs
//! without a console window. Windows only (`error.Unsupported` elsewhere).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const search = @import("../core/search/search.zig");
const consts = search.consts;
const svc = @import("../platform/win32/service.zig");
const win = @import("../platform/win32/elevation.zig");

const is_windows = builtin.os.tag == .windows;

pub const Error = error{ Unsupported, OutOfMemory, CopyFailed, ScFailed, ScNotStarted };

/// Appends `arg` with the MSVC quoting Rust's `Command` uses: quotes when
/// it is empty or has a space or tab; `"` and the backslashes before it
/// are escaped.
pub fn appendArg(gpa: Allocator, out: *std.ArrayList(u8), arg: []const u8) Allocator.Error!void {
    if (out.items.len > 0) try out.append(gpa, ' ');
    const quote = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t") != null;
    if (quote) try out.append(gpa, '"');
    var backslashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            backslashes += 1;
        } else {
            if (c == '"') try out.appendNTimes(gpa, '\\', backslashes + 1);
            backslashes = 0;
        }
        try out.append(gpa, c);
    }
    if (quote) {
        try out.appendNTimes(gpa, '\\', backslashes);
        try out.append(gpa, '"');
    }
}

pub fn commandLine(gpa: Allocator, args: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendArg(gpa, &out, "sc.exe");
    for (args) |a| try appendArg(gpa, &out, a);
    return out.toOwnedSlice(gpa);
}

/// Runs sc.exe and returns its exit code.
pub fn runSc(gpa: Allocator, args: []const []const u8) Error!u32 {
    if (!is_windows) return error.Unsupported;
    const line = try commandLine(gpa, args);
    defer gpa.free(line);
    const line_w = win.wideZ(gpa, line) catch return error.OutOfMemory;
    defer gpa.free(line_w);
    var si: svc.STARTUPINFOW = .{};
    var pi: svc.PROCESS_INFORMATION = .{};
    if (svc.CreateProcessW(null, line_w.ptr, null, null, 0, svc.CREATE_NO_WINDOW, null, null, &si, &pi) == 0) return error.ScNotStarted;
    defer _ = svc.CloseHandle(pi.hProcess.?);
    if (pi.hThread) |t| _ = svc.CloseHandle(t);
    _ = svc.WaitForSingleObject(pi.hProcess.?, svc.INFINITE);
    var code: u32 = 1;
    _ = svc.GetExitCodeProcess(pi.hProcess.?, &code);
    return code;
}

fn sc(gpa: Allocator, args: []const []const u8) void {
    _ = runSc(gpa, args) catch {};
}

fn sleepMs(io: Io, ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn copyFile(gpa: Allocator, from: []const u8, to: []const u8) bool {
    const from_w = win.wideZ(gpa, from) catch return false;
    defer gpa.free(from_w);
    const to_w = win.wideZ(gpa, to) catch return false;
    defer gpa.free(to_w);
    if (std.fs.path.dirname(to)) |dir| if (win.wideZ(gpa, dir)) |dir_w| {
        defer gpa.free(dir_w);
        _ = svc.CreateDirectoryW(dir_w, null);
    } else |_| {};
    return svc.CopyFileW(from_w, to_w, 0) != 0;
}

/// Copies this executable to ProgramData, registers and starts the service.
pub fn installSelf(gpa: Allocator, io: Io) Error!void {
    if (!is_windows) return error.Unsupported;
    const current = win.exePath(gpa) catch return error.OutOfMemory;
    defer gpa.free(current);
    const target = try search.service_ctl.installedExePath(gpa);
    defer gpa.free(target);

    // Stop a running instance before overwriting it (up to ~6 s).
    sc(gpa, &.{ "stop", consts.service_name });
    var copied = std.ascii.eqlIgnoreCase(current, target);
    var tries: usize = 0;
    while (!copied and tries < 40) : (tries += 1) {
        sleepMs(io, 150);
        copied = copyFile(gpa, current, target);
    }
    if (!copied and !copyFile(gpa, current, target)) return error.CopyFailed;

    sc(gpa, &.{ "delete", consts.service_name });
    sleepMs(io, 250);
    const created = try runSc(gpa, &.{ "create", consts.service_name, "binPath=", target, "start=", "auto", "DisplayName=", consts.service_display_name });
    if (created != 0) return error.ScFailed;
    sc(gpa, &.{ "description", consts.service_name, consts.service_description });
    sc(gpa, &.{ "failure", consts.service_name, "reset=", "86400", "actions=", "restart/5000/restart/15000/\"\"/0" });
    if (try runSc(gpa, &.{ "start", consts.service_name }) != 0) return error.ScFailed;
}

/// Stops and deletes the service and removes the installed copy.
pub fn uninstallSelf(gpa: Allocator, io: Io) Error!void {
    if (!is_windows) return error.Unsupported;
    sc(gpa, &.{ "stop", consts.service_name });
    sleepMs(io, 400);
    sc(gpa, &.{ "delete", consts.service_name });
    const target = try search.service_ctl.installedExePath(gpa);
    defer gpa.free(target);
    if (win.wideZ(gpa, target)) |t| {
        defer gpa.free(t);
        _ = svc.DeleteFileW(t);
    } else |_| {}
    if (std.fs.path.dirname(target)) |dir| if (win.wideZ(gpa, dir)) |d| {
        defer gpa.free(d);
        _ = svc.RemoveDirectoryW(d); // only when empty
    } else |_| {};
}

pub fn errorMessage(err: Error) []const u8 {
    return switch (err) {
        error.Unsupported => "the index service is only supported on Windows",
        error.OutOfMemory => "out of memory",
        error.CopyFailed => "failed to copy the service binary to ProgramData",
        error.ScFailed => "sc.exe reported a failure",
        error.ScNotStarted => "failed to invoke sc.exe",
    };
}

test "sc.exe command lines quote like Rust's Command" {
    const gpa = std.testing.allocator;
    const line = try commandLine(gpa, &.{ "create", "Svc", "binPath=", "C:\\Program Data\\x.exe", "DisplayName=", "My Svc", "" });
    defer gpa.free(line);
    try std.testing.expectEqualStrings("sc.exe create Svc binPath= \"C:\\Program Data\\x.exe\" DisplayName= \"My Svc\" \"\"", line);
    const fail = try commandLine(gpa, &.{ "actions=", "restart/5000/restart/15000/\"\"/0", "a\\b\\" });
    defer gpa.free(fail);
    try std.testing.expectEqualStrings("sc.exe actions= restart/5000/restart/15000/\\\"\\\"/0 a\\b\\", fail);
    if (!is_windows) try std.testing.expectError(error.Unsupported, runSc(gpa, &.{"query"}));
}
