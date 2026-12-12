//! Recycling on Windows (VeloFiles' trash.rs `win_recycle`): a fast
//! preflight against each volume's Recycle Bin policy, then IFileOperation
//! with FOFX_RECYCLEONDELETE and the guard sink that refuses any
//! permanent delete. Outcomes carry the byte-exact `RECYCLE_TOO_LARGE:` /
//! `RECYCLE_UNAVAILABLE:` tags.
const std = @import("std");
const builtin = @import("builtin");
const parse = @import("trash_parse.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const ids = @import("../../platform/win32/shell_guids.zig");
const reg = @import("../../platform/win32/reg.zig");
const sink_mod = @import("../../platform/win32/progress_sink.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

pub const Progress = sink_mod.Progress;

pub const Outcome = union(enum) {
    done,
    cancelled,
    err: []const u8,
};

// shellapi.h / shobjidl_core.h
const FOF_SILENT: u32 = 0x0004;
const FOF_NOCONFIRMATION: u32 = 0x0010;
const FOF_ALLOWUNDO: u32 = 0x0040;
const FOF_NOERRORUI: u32 = 0x0400;
const FOFX_RECYCLEONDELETE: u32 = 0x00080000;
const FOFX_EARLYFAILURE: u32 = 0x00100000;
// winerror.h
const COPYENGINE_E_RECYCLE_UNKNOWN_ERROR: u32 = 0x80270035;
const COPYENGINE_E_RECYCLE_BIN_NOT_FOUND: u32 = 0x80270036;
const COPYENGINE_E_RECYCLE_SIZE_TOO_BIG: u32 = 0x80270037;
const COPYENGINE_E_RECYCLE_FORCE_NUKE: u32 = 0x80270038;
const COPYENGINE_E_RECYCLE_PATH_TOO_LONG: u32 = 0x80270039;
const DRIVE_REMOTE: u32 = 4;
const DRIVE_CDROM: u32 = 5;
const DRIVE_RAMDISK: u32 = 6;

pub const scan_budget_ms: i64 = 120;
pub const budget_check_stride: u32 = 256;

pub const disabled_msg = "RECYCLE_UNAVAILABLE: Recycle Bin is disabled or unavailable on this drive.";
pub const nuke_msg = "RECYCLE_UNAVAILABLE: Item cannot be moved to the Recycle Bin without permanent deletion.";

/// The message of a failed PerformOperations.
pub fn performError(a: Allocator, hr: u32, known_limit: ?u64) ![]const u8 {
    return switch (hr) {
        COPYENGINE_E_RECYCLE_SIZE_TOO_BIG => parse.tooLarge(a, known_limit orelse 0),
        COPYENGINE_E_RECYCLE_BIN_NOT_FOUND, COPYENGINE_E_RECYCLE_FORCE_NUKE, COPYENGINE_E_RECYCLE_UNKNOWN_ERROR, COPYENGINE_E_RECYCLE_PATH_TOO_LONG => a.print("RECYCLE_UNAVAILABLE: Recycle Bin unavailable (0x{X:0>8}).", .{hr}),
        else => a.print("Could not move to Recycle Bin (0x{X:0>8}).", .{hr}),
    };
}

pub const Measure = union(enum) {
    /// Measured within budget.
    bytes: u64,
    /// The budget ran out: leave it to IFileOperation and the guard sink.
    unknown,
    cancelled,
    /// Over the limit: `RECYCLE_TOO_LARGE:<limit>`.
    too_large: u64,
};

/// Total file bytes under `paths` (links not followed), stopping early
/// when over `limit` or past `budget_ms`.
pub fn measureVolumeBytes(a: Allocator, io: Io, paths: []const []const u8, limit: ?u64, cancel: *const std.atomic.Value(bool), budget_ms: i64) !Measure {
    const cwd = Io.Dir.cwd();
    var acc: u64 = 0;
    var stack: std.ArrayList([]const u8) = .empty;
    for (paths) |p| {
        if (cancel.load(.monotonic)) return .cancelled;
        const st = cwd.statFile(io, p, .{ .follow_symlinks = false }) catch continue;
        switch (st.kind) {
            .file => {
                acc +|= st.size;
                if (limit) |l| if (acc > l) return .{ .too_large = l };
            },
            .directory => try stack.append(a, p),
            else => {},
        }
    }
    if (stack.items.len == 0) return .{ .bytes = acc };
    const started = nowMs(io);
    var visited: u32 = 0;
    while (stack.pop()) |dir_path| {
        if (cancel.load(.monotonic)) return .cancelled;
        if (nowMs(io) - started >= budget_ms) return .unknown;
        var d = cwd.openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch continue;
        defer d.close(io);
        var it = d.iterate();
        while (it.next(io) catch null) |e| {
            visited +%= 1;
            if (visited % budget_check_stride == 0) {
                if (cancel.load(.monotonic)) return .cancelled;
                if (nowMs(io) - started >= budget_ms) return .unknown;
            }
            switch (e.kind) {
                .file => {
                    const st = d.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
                    acc +|= st.size;
                    if (limit) |l| if (acc > l) return .{ .too_large = l };
                },
                .directory => try stack.append(a, try std.fs.path.join(a, &.{ dir_path, e.name })),
                else => {},
            }
        }
    }
    return .{ .bytes = acc };
}

fn nowMs(io: Io) i64 {
    return @intCast(@divTrunc(Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

const Policy = struct { key: []const u8, nuke: bool, max_bytes: ?u64 };

fn volumePolicy(a: Allocator, path: []const u8) ?Policy {
    if (!is_windows) return null;
    if (std.mem.startsWith(u8, path, "\\\\") and !std.mem.startsWith(u8, path, "\\\\?\\"))
        return .{ .key = "unc", .nuke = true, .max_bytes = null };
    const wp = api.widePath(a, path) catch return null;
    var mount: [260 + 16]u16 = undefined;
    if (api.GetVolumePathNameW(wp.ptr, &mount, mount.len) == 0) return null;
    const mount_len = std.mem.indexOfScalar(u16, &mount, 0) orelse return null;
    if (mount_len == 0) return null;
    mount[mount_len] = 0;
    const mount_z: [*:0]const u16 = @ptrCast(&mount);
    const mount_str = api.fromWide(a, mount[0..mount_len]) catch return null;
    switch (api.GetDriveTypeW(mount_z)) {
        DRIVE_REMOTE, DRIVE_CDROM, DRIVE_RAMDISK => return .{ .key = mount_str, .nuke = true, .max_bytes = null },
        else => {},
    }
    var vol: [128]u16 = undefined;
    if (api.GetVolumeNameForVolumeMountPointW(mount_z, &vol, vol.len) == 0) return null;
    const vol_len = std.mem.indexOfScalar(u16, &vol, 0) orelse return null;
    const vol_str = api.fromWide(a, vol[0..vol_len]) catch return null;
    const guid = parse.extractVolumeGuid(vol_str) orelse return null;
    const key = a.print("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\BitBucket\\Volume\\{s}", .{guid}) catch return null;
    const nuke = (reg.readDword(reg.HKEY_CURRENT_USER, key, "NukeOnDelete") orelse 0) != 0;
    const mb = reg.readDword(reg.HKEY_CURRENT_USER, key, "MaxCapacity") orelse 0;
    return .{ .key = guid, .nuke = nuke, .max_bytes = if (mb > 0) @as(u64, mb) * 1024 * 1024 else null };
}

const Preflight = union(enum) { limit: ?u64, outcome: Outcome };

fn preflight(a: Allocator, io: Io, abs: []const []const u8, progress: *Progress) !Preflight {
    const Group = struct { policy: Policy, paths: std.ArrayList([]const u8) = .empty };
    var groups: std.StringArrayHashMapUnmanaged(Group) = .empty;
    var known: ?u64 = null;
    for (abs) |p| {
        if (progress.cancel.load(.monotonic)) return .{ .outcome = .cancelled };
        const pol = volumePolicy(a, p) orelse continue;
        if (pol.nuke) return .{ .outcome = .{ .err = disabled_msg } };
        if (pol.max_bytes) |cap| known = if (known) |k| @min(k, cap) else cap;
        const gop = try groups.getOrPut(a, pol.key);
        if (!gop.found_existing) gop.value_ptr.* = .{ .policy = pol };
        try gop.value_ptr.paths.append(a, p);
    }
    var total: u64 = 0;
    var all = true;
    for (groups.values()) |g| {
        switch (try measureVolumeBytes(a, io, g.paths.items, g.policy.max_bytes, &progress.cancel, scan_budget_ms)) {
            .bytes => |b| total +|= b,
            .unknown => {
                all = false;
                break;
            },
            .cancelled => return .{ .outcome = .cancelled },
            .too_large => |l| return .{ .outcome = .{ .err = try parse.tooLarge(a, l) } },
        }
    }
    progress.total_bytes.store(if (all) total else 0, .monotonic);
    return .{ .limit = known };
}

/// Absolute, backslashed paths (relative ones against the current folder).
pub fn absolutePaths(a: Allocator, io: Io, paths: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, paths.len);
    var cwd: ?[]const u8 = null;
    for (paths, out) |p, *o| {
        const full: []u8 = if (std.fs.path.isAbsolute(p)) try a.dupe(u8, p) else blk: {
            if (cwd == null) cwd = std.process.currentPathAlloc(io, a) catch ".";
            break :blk try std.fs.path.join(a, &.{ cwd.?, p });
        };
        if (is_windows) std.mem.replaceScalar(u8, full, '/', '\\');
        o.* = full;
    }
    return out;
}

/// Recycles `paths` (which exist), reporting into `progress`.
pub fn recycle(a: Allocator, io: Io, paths: []const []const u8, progress: *Progress) Outcome {
    return recycleInner(a, io, paths, progress) catch .{ .err = "Out of memory." };
}

fn recycleInner(a: Allocator, io: Io, paths: []const []const u8, progress: *Progress) !Outcome {
    if (!is_windows) return error.Unsupported;
    const abs = try absolutePaths(a, io, paths);
    const known_limit = switch (try preflight(a, io, abs, progress)) {
        .limit => |l| l,
        .outcome => |o| return o,
    };
    if (progress.cancel.load(.monotonic)) return .cancelled;

    const hr_init = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED);
    if (hr_init == api.RPC_E_CHANGED_MODE) {
        // An MTA thread: IFileOperation with a non-agile sink needs an STA.
        var result: Outcome = .{ .err = "Recycle Bin STA worker failed." };
        const Worker = struct {
            fn run(out: *Outcome, a2: Allocator, io2: Io, p: []const []const u8, pr: *Progress) void {
                out.* = recycle(a2, io2, p, pr);
            }
        };
        const t = std.Thread.spawn(.{}, Worker.run, .{ &result, a, io, paths, progress }) catch |err|
            return .{ .err = try a.print("Could not spawn Recycle Bin STA thread: {s}", .{@errorName(err)}) };
        t.join();
        return result;
    }
    if (com.failed(hr_init)) return .{ .err = try a.print("Could not initialize COM for Recycle Bin (0x{X:0>8}).", .{@as(u32, @bitCast(hr_init))}) };
    defer api.CoUninitialize();

    var op_raw: ?com.Object = null;
    var hr = api.CoCreateInstance(&ids.CLSID_FileOperation, null, api.CLSCTX_ALL, &ids.IID_IFileOperation, &op_raw);
    if (com.failed(hr) or op_raw == null) return .{ .err = try a.print("Could not create IFileOperation: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) };
    const op = op_raw.?;
    defer com.release(op);

    const flags = FOF_ALLOWUNDO | FOFX_RECYCLEONDELETE | FOFX_EARLYFAILURE | FOF_SILENT | FOF_NOCONFIRMATION | FOF_NOERRORUI;
    hr = com.call(op, ids.slot.fo_set_operation_flags, .{flags});
    if (com.failed(hr)) return .{ .err = try a.print("Could not configure Recycle Bin flags: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) };

    progress.nuke_blocked.store(false, .seq_cst);
    const sink = try sink_mod.Sink.create(progress);
    defer com.release(sink.object());
    var cookie: u32 = 0;
    hr = com.call(op, ids.slot.fo_advise, .{ sink.object(), &cookie });
    if (com.failed(hr)) return .{ .err = try a.print("Could not attach Recycle Bin guard sink: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) };

    for (abs) |p| {
        if (progress.cancel.load(.monotonic)) {
            _ = com.call(op, ids.slot.fo_unadvise, .{cookie});
            return .cancelled;
        }
        const w = try api.widePath(a, p);
        var item: ?com.Object = null;
        hr = api.SHCreateItemFromParsingName(w.ptr, null, &ids.IID_IShellItem, &item);
        if (com.failed(hr) or item == null) {
            _ = com.call(op, ids.slot.fo_unadvise, .{cookie});
            return .{ .err = try a.print("Could not resolve “{s}” for Recycle Bin: 0x{X:0>8}", .{ p, @as(u32, @bitCast(hr)) }) };
        }
        hr = com.call(op, ids.slot.fo_delete_item, .{ item.?, @as(?*anyopaque, null) });
        com.release(item);
        if (com.failed(hr)) {
            _ = com.call(op, ids.slot.fo_unadvise, .{cookie});
            return .{ .err = try a.print("Could not queue item for Recycle Bin: 0x{X:0>8}", .{@as(u32, @bitCast(hr))}) };
        }
    }

    const perf = com.call(op, ids.slot.fo_perform_operations, .{});
    var aborted: api.BOOL = 0;
    if (com.failed(com.call(op, ids.slot.fo_get_any_operations_aborted, .{&aborted}))) aborted = 0;
    _ = com.call(op, ids.slot.fo_unadvise, .{cookie});

    if (progress.cancel.load(.monotonic)) return .cancelled;
    if (progress.nuke_blocked.load(.seq_cst)) return .{ .err = nuke_msg };
    if (com.failed(perf)) return .{ .err = try performError(a, @bitCast(perf), known_limit) };
    if (aborted != 0) return .{ .err = "Could not move to Recycle Bin (operation aborted)." };
    const tb = progress.total_bytes.load(.monotonic);
    if (tb > 0) progress.processed_bytes.store(tb, .monotonic);
    return .done;
}

test "perform errors map to the UI's tags" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("RECYCLE_TOO_LARGE:0", try performError(a, COPYENGINE_E_RECYCLE_SIZE_TOO_BIG, null));
    try std.testing.expectEqualStrings("RECYCLE_TOO_LARGE:5", try performError(a, COPYENGINE_E_RECYCLE_SIZE_TOO_BIG, 5));
    try std.testing.expectEqualStrings("RECYCLE_UNAVAILABLE: Recycle Bin unavailable (0x80270038).", try performError(a, COPYENGINE_E_RECYCLE_FORCE_NUKE, null));
    try std.testing.expectEqualStrings("Could not move to Recycle Bin (0x80004005).", try performError(a, 0x80004005, null));
}

test "measuring volume bytes enforces the limit and the budget" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "d/e");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/e/f.bin", .data = "0123456789" });
    try tmp.dir.writeFile(io, .{ .sub_path = "top.bin", .data = "abc" });
    const paths: []const []const u8 = &.{ try std.fs.path.join(a, &.{ root, "d" }), try std.fs.path.join(a, &.{ root, "top.bin" }) };
    var cancel: std.atomic.Value(bool) = .init(false);
    try std.testing.expectEqual(Measure{ .bytes = 13 }, try measureVolumeBytes(a, io, paths, null, &cancel, 10_000));
    try std.testing.expectEqual(Measure{ .too_large = 2 }, try measureVolumeBytes(a, io, paths, 2, &cancel, 10_000));
    try std.testing.expectEqual(Measure{ .too_large = 12 }, try measureVolumeBytes(a, io, paths, 12, &cancel, 10_000));
    try std.testing.expectEqual(Measure.unknown, try measureVolumeBytes(a, io, paths, 100, &cancel, 0));
    cancel.store(true, .monotonic);
    try std.testing.expectEqual(Measure.cancelled, try measureVolumeBytes(a, io, paths, null, &cancel, 10_000));
    const abs = try absolutePaths(a, io, &.{"rel"});
    try std.testing.expect(std.fs.path.isAbsolute(abs[0]));
}
