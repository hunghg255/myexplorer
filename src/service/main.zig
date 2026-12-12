//! MyExplorerIndexService.exe: the Windows service that keeps a live
//! NTFS MFT + USN index of every fixed drive as LocalSystem and serves the
//! non-elevated app over `\\.\pipe\myexplorer-index-v1` (see
//! core/search/protocol.zig).
//!
//!     (no args)     Service Control Manager entry point
//!     --install     copy to %ProgramData%\MyExplorer, register, start
//!     --uninstall   stop, delete, remove the copy
//!     --console     run the index and pipe server in the foreground
const std = @import("std");
const builtin = @import("builtin");
const scm = @import("scm.zig");
const install = @import("install.zig");

pub fn main(init: std.process.Init) void {
    if (builtin.os.tag != .windows) {
        std.debug.print("MyExplorerIndexService is only supported on Windows.\n", .{});
        return;
    }
    const gpa = init.gpa;
    const io = init.io;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch &.{};
    const has = struct {
        fn f(list: []const [:0]const u8, flag: []const u8) bool {
            for (list[@min(1, list.len)..]) |a| if (std.mem.eql(u8, a, flag)) return true;
            return false;
        }
    }.f;
    if (has(args, "--install")) {
        install.installSelf(gpa, io) catch |err| {
            std.debug.print("Install failed: {s}\n", .{install.errorMessage(err)});
            std.process.exit(1);
        };
        return;
    }
    if (has(args, "--uninstall")) {
        install.uninstallSelf(gpa, io) catch |err| {
            std.debug.print("Uninstall failed: {s}\n", .{install.errorMessage(err)});
            std.process.exit(1);
        };
        return;
    }
    if (has(args, "--console")) {
        std.debug.print("Running MyExplorer Index Service in console mode…\n", .{});
        scm.runServerLoop(gpa, io, .{}) catch std.process.exit(1);
        return;
    }
    scm.runAsService(gpa, io, .{}) catch |err| {
        std.debug.print("StartServiceCtrlDispatcherW failed: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}
