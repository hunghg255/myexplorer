//! One recursive directory watcher: overlapped ReadDirectoryChangesW on
//! a core/jobs worker. `stop` releases the folder handle before it returns
//! (deletes of the repository must succeed right after). Elsewhere `start`
//! returns null (no OS watcher; the debounce logic is still testable).
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("../jobs.zig");
const w32 = @import("../../platform/win32/fs.zig");
const disk = @import("../../platform/win32/diskio.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
/// WaitForMultipleObjects: the time ran out.
const wait_timeout: u32 = 0x102;

pub const Hooks = struct {
    ctx: *anyopaque,
    /// True when a change at `rel` (relative to the watched folder) is noise.
    ignore: *const fn (ctx: *anyopaque, rel: []const u8) bool,
    /// Something relevant changed.
    dirty: *const fn (ctx: *anyopaque) void,
};

/// Parses FILE_NOTIFY_INFORMATION records from `buf[0..transferred]` into
/// UTF-8 names allocated in `out`.
pub fn parseNotifyNames(out: Allocator, buf: []const u8, transferred: usize) ![]const []const u8 {
    const limit = @min(transferred, buf.len);
    var names: std.ArrayList([]const u8) = .empty;
    var offset: usize = 0;
    while (offset + 12 <= limit) {
        const next = std.mem.readInt(u32, buf[offset..][0..4], .little);
        const name_bytes = std.mem.readInt(u32, buf[offset + 8 ..][0..4], .little);
        const start = offset + 12;
        const end = start +| name_bytes;
        if (end <= limit and name_bytes >= 2) {
            const count = name_bytes / 2;
            const wide = try out.alloc(u16, count);
            for (wide, 0..) |*w, i| w.* = std.mem.readInt(u16, buf[start + i * 2 ..][0..2], .little);
            if (std.unicode.wtf16LeToWtf8Alloc(out, wide)) |n| {
                if (n.len > 0) try names.append(out, n);
            } else |_| {}
        }
        if (next == 0) break;
        offset += next;
    }
    return names.items;
}

pub const Subtree = struct {
    gpa: Allocator,
    io: Io,
    job: jobs.Job = .{ .run = run, .done = done },
    refs: std.atomic.Value(u32) = .init(2),
    hooks: Hooks,
    dir_handle: usize,
    io_event: w32.HANDLE,
    stop_event: w32.HANDLE,
    stop_flag: std.atomic.Value(bool) = .init(false),
    exited: Io.Event = .unset,

    /// Opens `dir_path` and starts watching its subtree; null if that fails
    /// (or off Windows).
    pub fn start(gpa: Allocator, io: Io, dir_path: []const u8, hooks: Hooks) ?*Subtree {
        // Without workers the job would run inline and loop forever.
        if (!is_windows or !jobs.hasWorkers()) return null;
        const wide = w32.widePath(gpa, dir_path) catch return null;
        defer gpa.free(wide);
        const h = disk.CreateFileW(wide, disk.FILE_LIST_DIRECTORY, disk.FILE_SHARE_ALL, null, disk.OPEN_EXISTING, disk.FILE_FLAG_BACKUP_SEMANTICS | disk.FILE_FLAG_OVERLAPPED, null);
        if (h == disk.INVALID_HANDLE_VALUE) return null;
        const io_ev = w32.CreateEventW(null, 1, 0, null) orelse {
            _ = w32.CloseHandle(@ptrFromInt(h));
            return null;
        };
        const stop_ev = w32.CreateEventW(null, 1, 0, null) orelse {
            _ = w32.CloseHandle(io_ev);
            _ = w32.CloseHandle(@ptrFromInt(h));
            return null;
        };
        const s = gpa.create(Subtree) catch {
            _ = w32.CloseHandle(io_ev);
            _ = w32.CloseHandle(stop_ev);
            _ = w32.CloseHandle(@ptrFromInt(h));
            return null;
        };
        s.* = .{ .gpa = gpa, .io = io, .hooks = hooks, .dir_handle = h, .io_event = io_ev, .stop_event = stop_ev };
        jobs.submit(&s.job);
        return s;
    }

    fn unref(s: *Subtree) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        if (is_windows) _ = w32.CloseHandle(s.stop_event);
        s.gpa.destroy(s);
    }

    /// Stops the watch; with `wait`, returns after the folder handle is closed.
    pub fn stop(s: *Subtree, wait: bool) void {
        s.stop_flag.store(true, .release);
        if (is_windows) _ = w32.SetEvent(s.stop_event);
        if (wait) s.exited.waitUncancelable(s.io);
        s.unref();
    }

    fn done(j: *jobs.Job) void {
        const s: *Subtree = @fieldParentPtr("job", j);
        s.unref();
    }

    fn run(j: *jobs.Job) void {
        const s: *Subtree = @fieldParentPtr("job", j);
        defer s.exited.set(s.io);
        if (!is_windows) return;
        const dir: w32.HANDLE = @ptrFromInt(s.dir_handle);
        defer {
            _ = w32.CloseHandle(s.io_event);
            _ = w32.CloseHandle(dir);
        }
        const filter = disk.FILE_NOTIFY_CHANGE_FILE_NAME | disk.FILE_NOTIFY_CHANGE_DIR_NAME | disk.FILE_NOTIFY_CHANGE_SIZE | disk.FILE_NOTIFY_CHANGE_LAST_WRITE;
        // A 32 KB DWORD-aligned buffer: fewer overflows on bulk checkouts.
        var buf: [8 * 1024]u32 align(4) = undefined;
        var ov: disk.OVERLAPPED = .{};
        // The stop event first: a flood of changes never delays a stop.
        const handles = [_]w32.HANDLE{ s.stop_event, s.io_event };
        while (!s.stop_flag.load(.acquire)) {
            ov = .{ .hEvent = s.io_event };
            _ = disk.ResetEvent(s.io_event);
            if (disk.ReadDirectoryChangesW(dir, &buf, @sizeOf(@TypeOf(buf)), 1, filter, null, &ov, null) == 0) break;
            // Bounded waits: a watcher nobody stopped still quits once the
            // jobs shut down (`jobs.shouldStop`), so the app never hangs at exit.
            const r = while (true) {
                const got = w32.WaitForMultipleObjects(2, &handles, 0, jobs.poll_ms);
                if (got != wait_timeout) break got;
                if (s.stop_flag.load(.acquire) or jobs.shouldStop(j)) break disk.WAIT_OBJECT_0;
            };
            if (r == disk.WAIT_OBJECT_0 + 1 and !s.stop_flag.load(.acquire)) {
                var transferred: u32 = 0;
                if (disk.GetOverlappedResult(dir, &ov, &transferred, 0) == 0) {
                    s.hooks.dirty(s.hooks.ctx);
                    break;
                }
                if (transferred == 0) {
                    s.hooks.dirty(s.hooks.ctx); // kernel buffer overflow: refresh anyway
                } else s.handle(std.mem.sliceAsBytes(&buf), transferred);
            } else {
                _ = disk.CancelIoEx(dir, &ov);
                var transferred: u32 = 0;
                _ = disk.GetOverlappedResult(dir, &ov, &transferred, 1);
                break;
            }
        }
    }

    fn handle(s: *Subtree, bytes: []const u8, transferred: u32) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const names = parseNotifyNames(arena.allocator(), bytes, transferred) catch {
            s.hooks.dirty(s.hooks.ctx);
            return;
        };
        var relevant = names.len == 0;
        for (names) |n| if (!s.hooks.ignore(s.hooks.ctx, n)) {
            relevant = true;
            break;
        };
        if (relevant) s.hooks.dirty(s.hooks.ctx);
    }
};
