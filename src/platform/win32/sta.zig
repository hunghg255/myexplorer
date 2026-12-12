//! The shell's own thread (VeloFiles' sta.rs): a long-lived OLE
//! single-threaded apartment with a hidden owner window and a message
//! loop. Shell objects (IContextMenu, IExplorerCommand, IShellLinkW) want
//! an STA with a pump, and third-party shell extensions can be slow or
//! crash: they run here, never on the UI thread.
//!
//!     const C = sta.Call(Result, Args);
//!     const c = try C.create(work);          // work(arena, owner, args) Result
//!     c.start(.{ try c.arena().dupe(u8, path) });
//!     defer c.release();
//!     const r = c.wait(8000) orelse return error.Timeout;
//!
//! Arguments and results live in the call's arena, which outlives a
//! timed-out wait: the thread may still finish the work later.
const std = @import("std");
const builtin = @import("builtin");
const w32 = @import("win32.zig");
const api = @import("shell_api.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const HWND = w32.HWND;
const is_windows = builtin.os.tag == .windows;

const WM_RUN = w32.WM_APP + 1;
const WS_POPUP: u32 = 0x80000000;
const WS_EX_TOOLWINDOW: u32 = 0x00000080;
const GET_MODULE_HANDLE_EX_FLAG_PIN: u32 = 0x1;
const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: u32 = 0x4;

/// Futexes are the system's: any `Io` waits on them across threads.
fn lockIo() Io {
    return Io.Threaded.global_single_threaded.io();
}

/// Work for the thread; `run` is called there once with the owner window.
pub const Task = struct {
    run: *const fn (*Task, owner: ?HWND) void,
    next: ?*Task = null,
};

/// Handles the owner window's menu messages (WM_INITMENUPOPUP, WM_DRAWITEM,
/// ...) while a native popup menu is up, for IContextMenu2/3. Thread only.
pub const MenuHook = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, msg: u32, wp: w32.WPARAM, lp: w32.LPARAM) ?w32.LRESULT,
};
pub var menu_hook: ?MenuHook = null;

var mutex: Io.Mutex = .init;
var head: ?*Task = null;
var tail: ?*Task = null;
var started = std.atomic.Value(bool).init(false);
var start_lock: Io.Mutex = .init;
var owner_hwnd: ?HWND = null;
var thread_id = std.atomic.Value(u32).init(0);

/// True on the shell thread.
pub fn onThread() bool {
    if (!is_windows) return false;
    const id = thread_id.load(.acquire);
    return id != 0 and id == api.GetCurrentThreadId();
}

/// The hidden owner window (null until the thread runs).
pub fn owner() ?HWND {
    return owner_hwnd;
}

/// Queues `t` and wakes the thread, starting it first. False off Windows
/// or when it could not start (the caller keeps `t`).
pub fn post(t: *Task) bool {
    if (!is_windows) return false;
    if (!ensureStarted()) return false;
    return enqueue(t);
}

/// As `post`, but only when the thread already runs.
pub fn postIfStarted(t: *Task) bool {
    if (!is_windows or !started.load(.acquire)) return false;
    return enqueue(t);
}

fn enqueue(t: *Task) bool {
    t.next = null;
    mutex.lockUncancelable(lockIo());
    if (tail) |last| last.next = t else head = t;
    tail = t;
    mutex.unlock(lockIo());
    const hwnd = owner_hwnd orelse return false;
    _ = w32.PostMessageW(hwnd, WM_RUN, 0, 0);
    return true;
}

fn pop() ?*Task {
    mutex.lockUncancelable(lockIo());
    defer mutex.unlock(lockIo());
    const t = head orelse return null;
    head = t.next;
    if (head == null) tail = null;
    return t;
}

const Ready = struct { event: Io.Event = .unset, ok: bool = false };

fn ensureStarted() bool {
    if (started.load(.acquire)) return owner_hwnd != null;
    start_lock.lockUncancelable(lockIo());
    defer start_lock.unlock(lockIo());
    if (started.load(.acquire)) return owner_hwnd != null;
    var ready: Ready = .{};
    const th = std.Thread.spawn(.{}, threadMain, .{&ready}) catch return false;
    th.detach();
    ready.event.waitUncancelable(lockIo());
    started.store(true, .release);
    return ready.ok;
}

fn threadMain(ready: *Ready) void {
    if (!is_windows) return;
    thread_id.store(api.GetCurrentThreadId(), .release);
    _ = api.OleInitialize(null);
    const inst = w32.GetModuleHandleW(null);
    const class = std.unicode.utf8ToUtf16LeStringLiteral("myexplorer.ShellOwner");
    _ = w32.RegisterClassExW(&.{ .lpfnWndProc = wndProc, .hInstance = inst, .lpszClassName = class });
    owner_hwnd = w32.CreateWindowExW(WS_EX_TOOLWINDOW, class, std.unicode.utf8ToUtf16LeStringLiteral(""), WS_POPUP, 0, 0, 0, 0, null, null, inst, null);
    ready.ok = owner_hwnd != null;
    ready.event.set(lockIo());
    if (owner_hwnd == null) return;
    var msg: w32.MSG = undefined;
    while (w32.GetMessageW(&msg, null, 0, 0) > 0) {
        _ = w32.TranslateMessage(&msg);
        _ = w32.DispatchMessageW(&msg);
    }
}

fn wndProc(hwnd: HWND, msg: u32, wp: w32.WPARAM, lp: w32.LPARAM) callconv(.winapi) w32.LRESULT {
    if (msg == WM_RUN) {
        while (pop()) |t| t.run(t, hwnd);
        return 0;
    }
    if (menu_hook) |h| if (h.func(h.ctx, msg, wp, lp)) |r| return r;
    return w32.DefWindowProcW(hwnd, msg, wp, lp);
}

/// Pins the DLL that implements COM object `obj` (by its vtable's first
/// method), so a shell extension is never unloaded while its own worker
/// threads still run.
pub fn pinComModule(obj: ?*anyopaque) void {
    if (!is_windows) return;
    const o = obj orelse return;
    const vtbl: *const [*]const ?*const anyopaque = @ptrCast(@alignCast(o));
    const first = vtbl.*[0] orelse return;
    var m: ?api.HMODULE = null;
    _ = api.GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, first, &m);
}

/// A call to run on the thread and wait for, with its own arena.
pub fn Call(comptime R: type, comptime Args: type) type {
    return struct {
        const Self = @This();
        pub const Func = *const fn (arena: Allocator, owner: ?HWND, args: Args) R;

        task: Task = .{ .run = runTask },
        refs: std.atomic.Value(u32) = .init(2),
        done: Io.Event = .unset,
        arena_state: std.heap.ArenaAllocator,
        func: Func,
        args: Args = undefined,
        value: R = undefined,

        pub fn create(func: Func) !*Self {
            const c = try std.heap.page_allocator.create(Self);
            c.* = .{ .arena_state = .init(std.heap.page_allocator), .func = func };
            return c;
        }

        /// For arguments (copy them here) and results.
        pub fn arena(c: *Self) Allocator {
            return c.arena_state.allocator();
        }

        /// Runs the call on the thread (here when already on it). False
        /// when the thread could not take it: then `wait` returns null.
        pub fn start(c: *Self, args: Args) bool {
            c.args = args;
            if (onThread()) {
                c.value = c.func(c.arena(), owner_hwnd, c.args);
                c.done.set(lockIo());
                _ = c.refs.fetchSub(1, .acq_rel);
                return true;
            }
            if (post(&c.task)) return true;
            _ = c.refs.fetchSub(1, .acq_rel);
            return false;
        }

        fn runTask(t: *Task, hwnd: ?HWND) void {
            const c: *Self = @fieldParentPtr("task", t);
            c.value = c.func(c.arena(), hwnd, c.args);
            c.done.set(lockIo());
            c.release();
        }

        /// The result, or null after `timeout_ms` (or when never started).
        pub fn wait(c: *Self, timeout_ms: u32) ?*R {
            const io = lockIo();
            const deadline = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
            while (!c.done.isSet()) {
                if (c.refs.load(.acquire) < 2 and !c.done.isSet()) return null; // never started
                c.done.waitTimeout(io, .{ .deadline = deadline }) catch {
                    if (c.done.isSet()) break;
                    const now = Io.Clock.Timestamp.now(io, .awake);
                    if (now.raw.nanoseconds >= deadline.raw.nanoseconds) return null;
                };
            }
            return &c.value;
        }

        /// Drops the caller's reference (the thread holds the other one).
        pub fn release(c: *Self) void {
            if (c.refs.fetchSub(1, .acq_rel) != 1) return;
            c.arena_state.deinit();
            std.heap.page_allocator.destroy(c);
        }
    };
}

test "a call that cannot start returns no result off Windows" {
    if (is_windows) return error.SkipZigTest;
    const C = Call(u32, struct { u32 });
    const S = struct {
        fn f(_: Allocator, _: ?HWND, a: struct { u32 }) u32 {
            return a[0] + 1;
        }
    };
    const c = try C.create(S.f);
    try std.testing.expect(!c.start(.{41}));
    try std.testing.expect(c.wait(10) == null);
    c.release();
    try std.testing.expect(!onThread());
    pinComModule(null);
}
