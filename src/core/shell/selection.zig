//! The selection of the Explorer call that launched us (VeloFiles'
//! open_in_folder.rs): when we are the folder handler, "Open file
//! location" ends in SHOpenFolderAndSelectItems, which looks for a shell
//! window showing the folder. For ~3 s we register a cloaked stand-in
//! window (platform/win32/selection_proxy.zig) with IShellWindows and
//! record what it is asked to select. Windows x64/ARM64 only.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");
const w32 = @import("../../platform/win32/win32.zig");
const proxy_mod = @import("../../platform/win32/selection_proxy.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const gpa = std.heap.page_allocator;
// The proxy's shared stubs assume a callee-agnostic stack (not x86).
const supported = builtin.os.tag == .windows and builtin.cpu.arch != .x86;

pub const max_wait_ms: u32 = 3000;
pub const settle_ms: i64 = 160;
pub const tick_ms: u32 = 40;
const SWC_BROWSER: i32 = 1;

/// Paths selected in `folder` by an external caller within ~3 s, in `a`.
pub fn captureShellSelection(a: Allocator, io: Io, folder: []const u8) ![]const []const u8 {
    if (!supported) return &.{};
    const norm = try a.dupe(u8, std.mem.trim(u8, folder, " \t\r\n"));
    std.mem.replaceScalar(u8, norm, '/', '\\');
    if (norm.len == 0 or !fs.isDir(io, norm)) return &.{};
    var out: []const []const u8 = &.{};
    const Worker = struct {
        fn run(dst: *[]const []const u8, a2: Allocator, f: []const u8) void {
            dst.* = runCapture(a2, f, max_wait_ms) catch &.{};
        }
    };
    const t = std.Thread.spawn(.{}, Worker.run, .{ &out, a, norm }) catch return &.{};
    t.join();
    return out;
}

/// Monotonic milliseconds for the capture's settle timer.
fn nowMs() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// folder + child → filesystem path (the proxy's resolver).
fn resolvePath(alloc: Allocator, folder: ?api.PIDL, child: api.PIDL) ?[]u8 {
    const combined = api.ILCombine(folder orelse return null, child) orelse return null;
    defer api.CoTaskMemFree(combined);
    var item: ?com.Object = null;
    if (com.failed(api.SHCreateItemFromIDList(combined, &ids.IID_IShellItem, &item)) or item == null) return null;
    defer com.release(item);
    var name: ?[*:0]u16 = null;
    if (com.failed(com.call(item.?, ids.slot.si_get_display_name, .{ api.SIGDN_FILESYSPATH, &name }))) return null;
    return api.takeCoString(alloc, name);
}

/// SHParseDisplayName's ID list, plus the desktop folder's parse when it
/// differs (FindWindowSW needs an exact match; both forms occur).
fn folderPidls(a: Allocator, folder: []const u8) !std.ArrayList(api.PIDL) {
    var list: std.ArrayList(api.PIDL) = .empty;
    const w = try api.widePath(a, folder);
    var primary: ?api.PIDL = null;
    if (com.failed(api.SHParseDisplayName(w.ptr, null, &primary, 0, null)) or primary == null) return error.ParseFailed;
    try list.append(a, primary.?);
    var desktop: ?com.Object = null;
    if (!com.failed(api.SHGetDesktopFolder(&desktop)) and desktop != null) {
        defer com.release(desktop);
        var other: ?api.PIDL = null;
        const hr = com.call(desktop.?, ids.slot.sf_parse_display_name, .{ @as(?w32.HWND, null), @as(?*anyopaque, null), w.ptr, @as(?*u32, null), &other, @as(?*u32, null) });
        if (!com.failed(hr) and other != null) {
            if (api.ILIsEqual(primary.?, other.?) == 0) try list.append(a, other.?) else api.CoTaskMemFree(other);
        }
    }
    return list;
}

const Registered = struct {
    windows: com.Object,
    hwnd: ?w32.HWND = null,
    proxy: ?com.Object = null,
    pending: ?i32 = null,
    cookie: ?i32 = null,

    fn deinit(r: *Registered) void {
        if (r.cookie) |c| _ = com.call(r.windows, ids.slot.sw_revoke, .{c});
        if (r.pending) |p| if (r.cookie == null or r.cookie.? != p) {
            _ = com.call(r.windows, ids.slot.sw_revoke, .{p});
        };
        com.release(r.proxy);
        if (r.hwnd) |h| _ = w32.DestroyWindow(h);
    }
};

fn locationVariant(pidl: api.PIDL) ?api.VARIANT {
    const size = api.ILGetSize(pidl);
    const sa = api.SafeArrayCreateVector(api.VT_UI1, 0, size) orelse return null;
    var data: ?*anyopaque = null;
    if (com.failed(api.SafeArrayAccessData(sa, &data)) or data == null) return null;
    const dst: [*]u8 = @ptrCast(data.?);
    const src: [*]const u8 = @ptrCast(pidl);
    @memcpy(dst[0..size], src[0..size]);
    _ = api.SafeArrayUnaccessData(sa);
    var v: api.VARIANT = .{ .vt = api.VT_ARRAY | api.VT_UI1 };
    v.data[0] = @intFromPtr(sa);
    return v;
}

fn register(windows: com.Object, pidl: api.PIDL, capture: *proxy_mod.Capture, out: *Registered) !void {
    const class = std.unicode.utf8ToUtf16LeStringLiteral("myexplorer.ShellSelectionProxy");
    const inst = w32.GetModuleHandleW(null);
    const wc: w32.WNDCLASSEXW = .{ .lpfnWndProc = w32.DefWindowProcW, .hInstance = inst, .lpszClassName = class };
    _ = w32.RegisterClassExW(&wc);
    const WS_EX_TOOLWINDOW: u32 = 0x80;
    const WS_EX_NOACTIVATE: u32 = 0x08000000;
    const hwnd = w32.CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, class, std.unicode.utf8ToUtf16LeStringLiteral("myexplorer"), 0, 0, 0, 0, 0, null, null, inst, null) orelse return error.WindowFailed;
    out.hwnd = hwnd;
    const cloak: i32 = 1;
    _ = api.DwmSetWindowAttribute(hwnd, api.DWMWA_CLOAK, &cloak, @sizeOf(i32));
    const p = try proxy_mod.Proxy.create(hwnd, api.ILCombine(pidl, null), capture, resolvePath);
    out.proxy = p.dispatch();
    var loc = locationVariant(pidl) orelse return error.OutOfMemory;
    defer _ = api.VariantClear(&loc);
    var empty: api.VARIANT = .{};
    var pending: i32 = 0;
    const tid: i32 = @bitCast(api.GetCurrentThreadId());
    if (com.failed(com.call(windows, ids.slot.sw_register_pending, .{ tid, &loc, &empty, SWC_BROWSER, &pending }))) return error.RegisterFailed;
    out.pending = pending;
    var cookie: i32 = 0;
    const hwnd_long: i32 = @truncate(@as(isize, @bitCast(@intFromPtr(hwnd))));
    if (com.failed(com.call(windows, ids.slot.sw_register, .{ out.proxy.?, hwnd_long, SWC_BROWSER, &cookie }))) return error.RegisterFailed;
    out.cookie = cookie;
    if (com.failed(com.call(windows, ids.slot.sw_on_navigate, .{ cookie, &loc }))) return error.RegisterFailed;
}

fn runCapture(a: Allocator, folder: []const u8, wait_ms: u32) ![]const []const u8 {
    const hr_init = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED | api.COINIT_DISABLE_OLE1DDE);
    defer if (!com.failed(hr_init)) api.CoUninitialize();
    const pidls = try folderPidls(a, folder);
    defer for (pidls.items) |p| api.CoTaskMemFree(p);
    var sw: ?com.Object = null;
    if (com.failed(api.CoCreateInstance(&ids.CLSID_ShellWindows, null, api.CLSCTX_LOCAL_SERVER, &ids.IID_IShellWindows, &sw)) or sw == null) return &.{};
    defer com.release(sw);
    var capture: proxy_mod.Capture = .{ .gpa = gpa, .now_ms = nowMs };
    defer capture.deinit();
    var regs: std.ArrayList(Registered) = .empty;
    defer for (regs.items) |*r| r.deinit();
    for (pidls.items) |pidl| {
        try regs.append(a, .{ .windows = sw.? });
        register(sw.?, pidl, &capture, &regs.items[regs.items.len - 1]) catch |err| {
            if (regs.items.len == 1) return err;
        };
    }
    const lifetime = w32.SetTimer(null, 0, @max(wait_ms, 200), null);
    const tick = w32.SetTimer(null, 0, tick_ms, null);
    defer _ = w32.KillTimer(null, lifetime);
    defer _ = w32.KillTimer(null, tick);
    var msg: w32.MSG = undefined;
    while (w32.GetMessageW(&msg, null, 0, 0) > 0) {
        if (msg.message == api.WM_TIMER and msg.hwnd == null) {
            const settled = capture.last_ms != 0 and nowMs() - capture.last_ms >= settle_ms;
            if (msg.wParam == lifetime or (msg.wParam == tick and settled)) break;
        }
        _ = w32.TranslateMessage(&msg);
        _ = w32.DispatchMessageW(&msg);
    }
    const out = try a.alloc([]const u8, capture.items.items.len);
    for (capture.items.items, out) |s, *o| o.* = try a.dupe(u8, s);
    return out;
}

test "nothing to capture off Windows or for a missing folder" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try captureShellSelection(arena.allocator(), std.testing.io, "/definitely/missing");
    try std.testing.expectEqual(@as(usize, 0), got.len);
    try std.testing.expect(nowMs() >= 0);
}
