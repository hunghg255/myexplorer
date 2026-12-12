//! IFileOperationProgressSink for the Recycle Bin (VeloFiles'
//! RecycleGuardSink, after myzig's trash.zig): PreDeleteItem refuses any
//! delete Windows would do for good instead of recycling
//! (TSF_DELETE_RECYCLE_IF_POSSIBLE clear) and honours cancel; progress
//! goes to a `Progress` the caller owns, which outlives the operation.
const std = @import("std");
const builtin = @import("builtin");
const com = @import("com.zig");
const api = @import("shell_api.zig");
const ids = @import("shell_guids.zig");

const HRESULT = com.HRESULT;
const is_windows = builtin.os.tag == .windows;

pub const TSF_DELETE_RECYCLE_IF_POSSIBLE: u32 = 0x80;

/// Shared with the job polling it.
pub const Progress = struct {
    cancel: std.atomic.Value(bool) = .init(false),
    nuke_blocked: std.atomic.Value(bool) = .init(false),
    total_bytes: std.atomic.Value(u64) = .init(0),
    processed_bytes: std.atomic.Value(u64) = .init(0),
    processed_items: std.atomic.Value(u32) = .init(0),
    /// Called with each item's display name (UTF-16, valid for the call).
    on_name: ?*const fn (ctx: ?*anyopaque, name: []const u16) void = null,
    name_ctx: ?*anyopaque = null,
};

pub const Sink = extern struct {
    vtbl: *const Vtbl = &vtbl_shared,
    refs: std.atomic.Value(u32) = .init(1),
    progress: *Progress,

    const P = ?*anyopaque;
    const Vtbl = extern struct {
        query: *const fn (*Sink, *const com.GUID, *?*anyopaque) callconv(.winapi) HRESULT = query,
        add_ref: *const fn (*Sink) callconv(.winapi) u32 = addRef,
        release: *const fn (*Sink) callconv(.winapi) u32 = release,
        start_operations: *const fn (*Sink) callconv(.winapi) HRESULT = ok0,
        finish_operations: *const fn (*Sink, HRESULT) callconv(.winapi) HRESULT = ok1h,
        pre_rename_item: *const fn (*Sink, u32, P, P) callconv(.winapi) HRESULT = ok3,
        post_rename_item: *const fn (*Sink, u32, P, P, HRESULT, P) callconv(.winapi) HRESULT = ok5,
        pre_move_item: *const fn (*Sink, u32, P, P, P) callconv(.winapi) HRESULT = ok4,
        post_move_item: *const fn (*Sink, u32, P, P, P, HRESULT, P) callconv(.winapi) HRESULT = ok6,
        pre_copy_item: *const fn (*Sink, u32, P, P, P) callconv(.winapi) HRESULT = ok4,
        post_copy_item: *const fn (*Sink, u32, P, P, P, HRESULT, P) callconv(.winapi) HRESULT = ok6,
        pre_delete_item: *const fn (*Sink, u32, P) callconv(.winapi) HRESULT = preDelete,
        post_delete_item: *const fn (*Sink, u32, P, HRESULT, P) callconv(.winapi) HRESULT = postDelete,
        pre_new_item: *const fn (*Sink, u32, P, P) callconv(.winapi) HRESULT = ok3,
        post_new_item: *const fn (*Sink, u32, P, P, P, u32, HRESULT, P) callconv(.winapi) HRESULT = ok7,
        update_progress: *const fn (*Sink, u32, u32) callconv(.winapi) HRESULT = updateProgress,
        reset_timer: *const fn (*Sink) callconv(.winapi) HRESULT = ok0,
        pause_timer: *const fn (*Sink) callconv(.winapi) HRESULT = ok0,
        resume_timer: *const fn (*Sink) callconv(.winapi) HRESULT = ok0,
    };
    const vtbl_shared: Vtbl = .{};

    pub fn create(progress: *Progress) !*Sink {
        const s = try std.heap.page_allocator.create(Sink);
        s.* = .{ .progress = progress };
        return s;
    }

    pub fn object(s: *Sink) com.Object {
        return @ptrCast(s);
    }

    fn query(s: *Sink, iid: *const com.GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
        if (iid.eql(ids.IID_IUnknown) or iid.eql(ids.IID_IFileOperationProgressSink)) {
            out.* = s;
            _ = addRef(s);
            return com.S_OK;
        }
        out.* = null;
        return com.E_NOINTERFACE;
    }
    fn addRef(s: *Sink) callconv(.winapi) u32 {
        return s.refs.fetchAdd(1, .monotonic) + 1;
    }
    fn release(s: *Sink) callconv(.winapi) u32 {
        const left = s.refs.fetchSub(1, .acq_rel) - 1;
        if (left == 0) std.heap.page_allocator.destroy(s);
        return left;
    }
    fn preDelete(s: *Sink, flags: u32, item: P) callconv(.winapi) HRESULT {
        const p = s.progress;
        if (p.cancel.load(.monotonic)) return api.E_ABORT;
        if (flags & TSF_DELETE_RECYCLE_IF_POSSIBLE == 0) {
            p.nuke_blocked.store(true, .seq_cst);
            return api.E_ABORT;
        }
        if (is_windows) if (item) |it| if (p.on_name) |f| {
            var name: ?[*:0]u16 = null;
            if (!com.failed(com.call(it, ids.slot.si_get_display_name, .{ api.SIGDN_NORMALDISPLAY, &name }))) {
                if (name) |n| {
                    f(p.name_ctx, std.mem.span(n));
                    api.CoTaskMemFree(n);
                }
            }
        };
        return com.S_OK;
    }
    fn postDelete(s: *Sink, _: u32, _: P, hr: HRESULT, _: P) callconv(.winapi) HRESULT {
        if (!com.failed(hr)) _ = s.progress.processed_items.fetchAdd(1, .monotonic);
        return com.S_OK;
    }
    fn updateProgress(s: *Sink, total: u32, so_far: u32) callconv(.winapi) HRESULT {
        const p = s.progress;
        if (p.cancel.load(.monotonic)) return api.E_ABORT;
        if (total > 0) {
            const tb = p.total_bytes.load(.monotonic);
            if (tb > 0) {
                const done: u64 = @intCast(@as(u128, tb) * so_far / total);
                p.processed_bytes.store(@min(done, tb), .monotonic);
            }
        }
        return com.S_OK;
    }
    fn ok0(_: *Sink) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
    fn ok1h(_: *Sink, _: HRESULT) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
    fn ok3(_: *Sink, _: u32, _: P, _: P) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
    fn ok4(_: *Sink, _: u32, _: P, _: P, _: P) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
    fn ok5(_: *Sink, _: u32, _: P, _: P, _: HRESULT, _: P) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
    fn ok6(_: *Sink, _: u32, _: P, _: P, _: P, _: HRESULT, _: P) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
    fn ok7(_: *Sink, _: u32, _: P, _: P, _: P, _: u32, _: HRESULT, _: P) callconv(.winapi) HRESULT {
        return com.S_OK;
    }
};

test "the guard refuses permanent deletes, honours cancel and scales progress" {
    var p: Progress = .{};
    const s = try Sink.create(&p);
    const o = s.object();
    try std.testing.expectEqual(@as(usize, 19), @sizeOf(Sink.Vtbl) / @sizeOf(usize));
    try std.testing.expectEqual(com.S_OK, com.call(o, 11, .{ TSF_DELETE_RECYCLE_IF_POSSIBLE, @as(?*anyopaque, null) }));
    try std.testing.expect(!p.nuke_blocked.load(.seq_cst));
    try std.testing.expectEqual(api.E_ABORT, com.call(o, 11, .{ @as(u32, 0), @as(?*anyopaque, null) }));
    try std.testing.expect(p.nuke_blocked.load(.seq_cst));
    try std.testing.expectEqual(com.S_OK, com.call(o, 12, .{ @as(u32, 0), @as(?*anyopaque, null), com.S_OK, @as(?*anyopaque, null) }));
    try std.testing.expectEqual(@as(u32, 1), p.processed_items.load(.monotonic));
    p.total_bytes.store(1000, .monotonic);
    try std.testing.expectEqual(com.S_OK, com.call(o, 15, .{ @as(u32, 4), @as(u32, 1) }));
    try std.testing.expectEqual(@as(u64, 250), p.processed_bytes.load(.monotonic));
    p.cancel.store(true, .monotonic);
    try std.testing.expectEqual(api.E_ABORT, com.call(o, 15, .{ @as(u32, 4), @as(u32, 2) }));
    try std.testing.expectEqual(api.E_ABORT, com.call(o, 11, .{ TSF_DELETE_RECYCLE_IF_POSSIBLE, @as(?*anyopaque, null) }));
    com.release(o);
}
