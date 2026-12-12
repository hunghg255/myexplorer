//! The Service Control Manager side (Rust `run_as_windows_service`,
//! `service_main`, `service_ctrl_handler`): StartServiceCtrlDispatcherW,
//! START_PENDING then RUNNING, STOP/SHUTDOWN set the stop flag and unblock
//! the pipe acceptors, STOPPED when the server loop returns. Windows only.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const consts = @import("../core/search/consts.zig");
const svc = @import("../platform/win32/service.zig");
const server = @import("server.zig");
const pipe_server = @import("pipe_server.zig");
const Server = server.Server;

/// What `serviceMain` (called on an SCM thread) runs the server with.
var ctx: struct { gpa: Allocator, io: Io, config: server.Config } = undefined;
var status_handle: ?svc.HANDLE = null;
var stop_requested: std.atomic.Value(bool) = .init(false);
var active: std.atomic.Value(?*Server) = .init(null);

/// Runs the pipe server and on-demand indexer until stopped (Rust
/// `run_server_loop`); also the `--console` mode.
pub fn runServerLoop(gpa: Allocator, io: Io, config: server.Config) Allocator.Error!void {
    const s = try Server.create(gpa, io, config);
    defer s.destroy();
    active.store(s, .release);
    defer active.store(null, .release);
    if (stop_requested.load(.acquire)) return;
    if (builtin.os.tag == .windows) svc.trimWorkingSet();
    s.spawn(Server.watchdogLoop, .{s}, false);
    pipe_server.run(s);
}

fn setState(state: u32, check_point: u32) void {
    const h = status_handle orelse return;
    const status: svc.SERVICE_STATUS = .{
        .dwCurrentState = state,
        .dwControlsAccepted = if (state == svc.SERVICE_RUNNING) svc.SERVICE_ACCEPT_STOP | svc.SERVICE_ACCEPT_SHUTDOWN else 0,
        .dwCheckPoint = check_point,
        .dwWaitHint = if (state == svc.SERVICE_RUNNING or state == svc.SERVICE_STOPPED) 0 else 3000,
    };
    _ = svc.SetServiceStatus(h, &status);
}

/// Called by the SCM: on stop or shutdown, report STOP_PENDING, set the
/// stop flag and connect to the pipe once per acceptor to unblock them.
pub fn requestStop() void {
    stop_requested.store(true, .release);
    if (active.load(.acquire)) |s| s.stop.store(true, .release);
    pipe_server.wakeAcceptors();
}

fn ctrlHandler(control: u32, event_type: u32, event_data: ?*anyopaque, context: ?*anyopaque) callconv(.winapi) u32 {
    _ = event_type;
    _ = event_data;
    _ = context;
    if (control == svc.SERVICE_CONTROL_STOP or control == svc.SERVICE_CONTROL_SHUTDOWN) {
        setState(svc.SERVICE_STOP_PENDING, 1);
        requestStop();
    }
    return svc.NO_ERROR;
}

fn serviceMain(argc: u32, argv: ?[*]?[*:0]u16) callconv(.winapi) void {
    _ = argc;
    _ = argv;
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral(consts.service_name);
    status_handle = svc.RegisterServiceCtrlHandlerExW(name_w, ctrlHandler, null) orelse return;
    setState(svc.SERVICE_START_PENDING, 1);
    setState(svc.SERVICE_RUNNING, 0);
    runServerLoop(ctx.gpa, ctx.io, ctx.config) catch {};
    setState(svc.SERVICE_STOPPED, 0);
}

pub const DispatchError = error{ Unsupported, DispatcherFailed };

/// Hands the process to the SCM; returns when the service has stopped.
/// Fails when not started by the SCM (run with `--console` instead).
pub fn runAsService(gpa: Allocator, io: Io, config: server.Config) DispatchError!void {
    if (builtin.os.tag != .windows) return error.Unsupported;
    ctx = .{ .gpa = gpa, .io = io, .config = config };
    const name_w = std.unicode.utf8ToUtf16LeStringLiteral(consts.service_name);
    const table = [_]svc.SERVICE_TABLE_ENTRYW{
        .{ .lpServiceName = name_w, .lpServiceProc = serviceMain },
        .{ .lpServiceName = null, .lpServiceProc = null },
    };
    if (svc.StartServiceCtrlDispatcherW(&table) == 0) return error.DispatcherFailed;
}

test "scm entry points are unsupported off Windows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectError(error.Unsupported, runAsService(std.testing.allocator, std.testing.io, .{}));
}
