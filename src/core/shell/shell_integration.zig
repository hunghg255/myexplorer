//! Per-user Windows shell integration (VeloFiles' default_handler.rs):
//! default folder handler and Win+E through HKCU (no UAC, reversible),
//! launch arguments, and launch at login (HKCU Run). A dev or test host
//! (exe stem nsh, nsh-*, nsh_*, cargo, or containing test/runner) is
//! never registered.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const api = @import("../../platform/win32/shell_api.zig");
const reg = @import("../../platform/win32/reg.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

pub const folder_cmd_key = "Software\\Classes\\Folder\\shell\\open\\command";
pub const folder_explore_cmd_key = "Software\\Classes\\Folder\\shell\\explore\\command";
pub const directory_cmd_key = "Software\\Classes\\Directory\\shell\\open\\command";
const win_e_clsid_key = "Software\\Classes\\CLSID\\{52205fd8-5dfb-447d-801a-d0b52f2e83e1}";
pub const win_e_cmd_key = win_e_clsid_key ++ "\\shell\\opennewwindow\\command";
pub const run_key = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
pub const run_value = "myexplorer";

pub const unavailable_msg = "UNAVAILABLE: packaged release build required";
const windows_only_msg = "UNAVAILABLE: Windows only";

const SHCNE_ASSOCCHANGED: i32 = 0x08000000;
const SHCNF_IDLIST: u32 = 0;

/// True for an exe stem of a development or test host.
pub fn isDevHost(stem_any_case: []const u8) bool {
    var buf: [256]u8 = undefined;
    if (stem_any_case.len > buf.len) return false;
    const stem = std.ascii.lowerString(&buf, stem_any_case);
    return stem.len == 0 or std.mem.eql(u8, stem, "nsh") or std.mem.startsWith(u8, stem, "nsh-") or
        std.mem.startsWith(u8, stem, "nsh_") or std.mem.eql(u8, stem, "cargo") or
        std.mem.indexOf(u8, stem, "test") != null or std.mem.indexOf(u8, stem, "runner") != null;
}

/// The stem of a path ("C:\\x\\myexplorer.exe" → "myexplorer").
pub fn exeStem(path: []const u8) []const u8 {
    const base = std.fs.path.basenameWindows(path);
    const ext = std.fs.path.extension(base);
    return if (ext.len > 0 and ext.len < base.len) base[0 .. base.len - ext.len] else base;
}

/// True when `cmd` names `exe_path` (case-insensitive).
pub fn commandMatchesExe(cmd: ?[]const u8, exe_path: []const u8) bool {
    if (exe_path.len == 0) return false;
    const c = cmd orelse return false;
    return std.ascii.findIgnoreCase(c, exe_path) != null;
}

const ExeInfo = struct { available: bool, path: []const u8 };

fn exeInfo(a: Allocator, io: Io) ExeInfo {
    const path = std.process.executablePathAlloc(io, a) catch return .{ .available = false, .path = "" };
    if (isDevHost(exeStem(path))) return .{ .available = false, .path = path };
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return .{ .available = false, .path = path };
    return .{ .available = st.kind == .file, .path = path };
}

/// The integration state (all false off Windows).
pub fn status(a: Allocator, io: Io) types.ShellIntegrationStatus {
    if (!is_windows) return .{};
    const info = exeInfo(a, io);
    return .{
        .available = info.available,
        .exe_path = info.path,
        .default_folder_handler = commandMatchesExe(readDefault(a, folder_cmd_key), info.path),
        .win_e_handler = commandMatchesExe(readDefault(a, win_e_cmd_key), info.path),
    };
}

/// True when this exe is the default folder handler (cheap; Windows only).
pub fn isDefaultFolderHandler(a: Allocator, io: Io) bool {
    return status(a, io).default_folder_handler;
}

/// `argv[1..]` for the packaged exe; nothing in a dev host or off Windows.
pub fn launchArgs(a: Allocator, io: Io, argv: []const []const u8) []const []const u8 {
    if (!is_windows or !exeInfo(a, io).available or argv.len == 0) return &.{};
    return argv[1..];
}

fn readDefault(a: Allocator, sub: []const u8) ?[]const u8 {
    const k = reg.open(reg.HKEY_CURRENT_USER, sub, reg.KEY_QUERY_VALUE) orelse return null;
    defer k.close();
    var kind: u32 = 0;
    const v = k.stringKind(a, null, &kind) orelse return null;
    return if (kind == reg.REG_SZ) v else null;
}

fn writeCommandKey(a: Allocator, sub: []const u8, command: []const u8) !?[]const u8 {
    const k = reg.create(reg.HKEY_CURRENT_USER, sub) catch |err|
        return try a.print("Failed to create registry key {s}: {s}", .{ sub, @errorName(err) });
    defer k.close();
    k.setString(a, null, command) catch |err|
        return try a.print("Failed to set command value for {s}: {s}", .{ sub, @errorName(err) });
    // An empty DelegateExecute makes the shell run the command instead of Explorer.
    k.setString(a, "DelegateExecute", "") catch |err|
        return try a.print("Failed to set DelegateExecute for {s}: {s}", .{ sub, @errorName(err) });
    return null;
}

fn notifyAssocChanged() void {
    if (is_windows) api.SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, null, null);
}

fn deleteKeys(keys: []const []const u8) void {
    // RegDeleteKeyW only deletes empty keys: parents with other entries stay.
    for (keys) |k| reg.deleteKey(reg.HKEY_CURRENT_USER, k);
}

/// Makes this exe the folder handler (or undoes it); the new state.
pub fn setDefaultFolderHandler(a: Allocator, io: Io, enabled: bool) !types.Result(bool) {
    if (!is_windows) return .{ .err = windows_only_msg };
    const info = exeInfo(a, io);
    if (enabled) {
        if (!info.available) return .{ .err = unavailable_msg };
        const cmd = try a.print("\"{s}\" \"%1\"", .{info.path});
        for ([_][]const u8{ folder_cmd_key, folder_explore_cmd_key, directory_cmd_key }) |key| {
            if (try writeCommandKey(a, key, cmd)) |msg| return .{ .err = msg };
        }
        notifyAssocChanged();
        return .{ .ok = true };
    }
    deleteKeys(&.{
        folder_cmd_key,                        "Software\\Classes\\Folder\\shell\\open",
        folder_explore_cmd_key,                "Software\\Classes\\Folder\\shell\\explore",
        "Software\\Classes\\Folder\\shell",    "Software\\Classes\\Folder",
        directory_cmd_key,                     "Software\\Classes\\Directory\\shell\\open",
        "Software\\Classes\\Directory\\shell", "Software\\Classes\\Directory",
    });
    notifyAssocChanged();
    return .{ .ok = false };
}

/// Routes Win+E to this exe (or undoes it); the new state.
pub fn setWinEHandler(a: Allocator, io: Io, enabled: bool) !types.Result(bool) {
    if (!is_windows) return .{ .err = windows_only_msg };
    const info = exeInfo(a, io);
    if (enabled) {
        if (!info.available) return .{ .err = unavailable_msg };
        if (try writeCommandKey(a, win_e_cmd_key, try a.print("\"{s}\"", .{info.path}))) |msg| return .{ .err = msg };
        notifyAssocChanged();
        return .{ .ok = true };
    }
    deleteKeys(&.{ win_e_cmd_key, win_e_clsid_key ++ "\\shell\\opennewwindow", win_e_clsid_key ++ "\\shell", win_e_clsid_key });
    notifyAssocChanged();
    return .{ .ok = false };
}

/// True when HKCU Run starts this exe at login.
pub fn launchAtLogin(a: Allocator, io: Io) bool {
    if (!is_windows) return false;
    const v = reg.readString(a, reg.HKEY_CURRENT_USER, run_key, run_value) orelse return false;
    return commandMatchesExe(v, exeInfo(a, io).path);
}

/// Adds or removes the HKCU Run entry (`"<exe>" <args>`); the new state.
pub fn setLaunchAtLogin(a: Allocator, io: Io, enabled: bool, args: []const u8) !types.Result(bool) {
    if (!is_windows) return .{ .err = windows_only_msg };
    if (!enabled) {
        if (reg.open(reg.HKEY_CURRENT_USER, run_key, reg.KEY_SET_VALUE)) |k| {
            defer k.close();
            k.deleteValue(run_value);
        }
        return .{ .ok = false };
    }
    const info = exeInfo(a, io);
    if (!info.available) return .{ .err = unavailable_msg };
    const k = reg.create(reg.HKEY_CURRENT_USER, run_key) catch |err|
        return .{ .err = try a.print("Failed to open {s}: {s}", .{ run_key, @errorName(err) }) };
    defer k.close();
    const cmd = if (args.len > 0) try a.print("\"{s}\" {s}", .{ info.path, args }) else try a.print("\"{s}\"", .{info.path});
    k.setString(a, run_value, cmd) catch |err|
        return .{ .err = try a.print("Failed to set {s}: {s}", .{ run_value, @errorName(err) }) };
    return .{ .ok = true };
}

test "dev hosts, stems and command matching" {
    for ([_][]const u8{ "nsh", "NSH-dev", "nsh_x", "cargo", "my-test-bin", "TestRunner", "runner2", "" }) |s|
        try std.testing.expect(isDevHost(s));
    for ([_][]const u8{ "myexplorer", "VeloFiles", "explorer" }) |s|
        try std.testing.expect(!isDevHost(s));
    try std.testing.expectEqualStrings("myexplorer", exeStem("C:\\Apps\\myexplorer.exe"));
    try std.testing.expectEqualStrings("myexplorer", exeStem("/usr/bin/myexplorer"));
    try std.testing.expect(commandMatchesExe("\"C:\\APPS\\MyExplorer.exe\" \"%1\"", "C:\\Apps\\myexplorer.exe"));
    try std.testing.expect(!commandMatchesExe(null, "C:\\a.exe"));
    try std.testing.expect(!commandMatchesExe("x", ""));
}

test "off Windows nothing is registered" {
    if (is_windows) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    try std.testing.expect(!status(a, io).available);
    try std.testing.expectEqual(@as(usize, 0), launchArgs(a, io, &.{ "x", "y" }).len);
    try std.testing.expectEqualStrings(windows_only_msg, (try setDefaultFolderHandler(a, io, true)).err);
    try std.testing.expectEqualStrings(windows_only_msg, (try setWinEHandler(a, io, false)).err);
    try std.testing.expect(!launchAtLogin(a, io));
}
