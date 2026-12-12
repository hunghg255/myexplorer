//! Small OS helpers of core/search: environment variables, elevation,
//! launching apps and relaunching elevated (Rust `elevation.rs`,
//! `apps.rs::launch_app`). Windows does the real work; elsewhere the
//! environment comes from libc and the rest is `error.Unsupported`.
const std = @import("std");
const builtin = @import("builtin");
const win = @import("../../platform/win32/elevation.zig");
const Allocator = std.mem.Allocator;

const is_windows = builtin.os.tag == .windows;

/// An environment variable, allocated; null when unset or empty.
pub fn getEnv(gpa: Allocator, name: []const u8) ?[]u8 {
    if (is_windows) return win.getEnv(gpa, name);
    if (!builtin.link_libc) return null;
    var buf: [128]u8 = undefined;
    if (name.len >= buf.len) return null;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const v = std.c.getenv(@ptrCast(&buf)) orelse return null;
    const s = std.mem.span(v);
    if (s.len == 0) return null;
    return gpa.dupe(u8, s) catch null;
}

/// Whether the process runs elevated (always false off Windows).
pub fn isElevated() bool {
    return if (is_windows) win.isElevated() else false;
}

pub const LaunchError = error{ Unsupported, Cancelled, Failed, OutOfMemory, InvalidWtf8 };

/// Opens an `.exe`, `.lnk`, `.url`, `.msc` or shell URI (`ms-settings:`)
/// with its default handler, without a console window.
pub fn launchApp(gpa: Allocator, target: []const u8) LaunchError!void {
    if (!is_windows) return error.Unsupported;
    const t = std.mem.trim(u8, target, &std.ascii.whitespace);
    if (t.len == 0) return error.Failed;
    return win.shellExecute(gpa, null, t, null, null, win.SW_SHOWNORMAL);
}

/// The message the UI shows when `launchApp` fails (Rust wording).
pub fn launchErrorMessage(gpa: Allocator, target: []const u8, err: LaunchError) Allocator.Error![]u8 {
    return gpa.print("Failed to launch “{s}”: {s}", .{ target, @errorName(err) });
}

/// Relaunches this executable elevated (`runas`, same arguments and folder).
/// `error.Cancelled` when UAC was declined.
pub fn relaunchAsAdmin(gpa: Allocator, io: std.Io, args: []const []const u8) LaunchError!void {
    if (!is_windows) return error.Unsupported;
    const exe = win.exePath(gpa) catch return error.Failed;
    defer gpa.free(exe);
    const params = try joinArgs(gpa, args);
    defer gpa.free(params);
    const cwd = std.process.currentPathAlloc(io, gpa) catch null;
    defer if (cwd) |c| gpa.free(c);
    return win.shellExecute(gpa, "runas", exe, if (params.len == 0) null else params, cwd, win.SW_SHOWNORMAL);
}

/// Arguments joined for a command line; ones with blanks are quoted (Rust rule).
pub fn joinArgs(gpa: Allocator, args: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (args, 0..) |a, i| {
        if (i > 0) try out.append(gpa, ' ');
        if (a.len == 0 or std.mem.indexOfAny(u8, a, " \t") != null) {
            try out.append(gpa, '"');
            for (a) |c| {
                if (c == '"') try out.append(gpa, '\\');
                try out.append(gpa, c);
            }
            try out.append(gpa, '"');
        } else try out.appendSlice(gpa, a);
    }
    return out.toOwnedSlice(gpa);
}

test "sys helpers" {
    const gpa = std.testing.allocator;
    const s = try joinArgs(gpa, &.{ "--x", "a b", "", "say\"hi\" there" });
    defer gpa.free(s);
    try std.testing.expectEqualStrings("--x \"a b\" \"\" \"say\\\"hi\\\" there\"", s);
    if (!is_windows) {
        try std.testing.expectError(error.Unsupported, launchApp(gpa, "calc.exe"));
        try std.testing.expect(!isElevated());
    }
    const m = try launchErrorMessage(gpa, "x.exe", error.Failed);
    defer gpa.free(m);
    try std.testing.expectEqualStrings("Failed to launch “x.exe”: Failed", m);
}
