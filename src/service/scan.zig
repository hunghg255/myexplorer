//! The service's full index build (Rust `trigger_scan` worker): every
//! selected fixed drive in parallel (NTFS through the MFT, others by a
//! walk); per-drive failures are joined into one error message. With
//! `roots` (tests, diagnostics) those trees are walked instead.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const search = @import("../core/search/search.zig");
const ntfs = search.ntfs;
const VolumeIndex = search.VolumeIndex;

pub const Result = struct {
    volumes: std.ArrayList(VolumeIndex) = .empty,
    non_ntfs: [26][3]u8 = undefined,
    non_ntfs_len: usize = 0,
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,

    pub fn errText(r: *const Result) ?[]const u8 {
        return if (r.err_len > 0) r.err_buf[0..r.err_len] else null;
    }

    pub fn deinit(r: *Result, gpa: Allocator) void {
        for (r.volumes.items) |*v| v.deinit();
        r.volumes.deinit(gpa);
    }
};

const Job = struct {
    gpa: Allocator,
    io: Io,
    drives: []const ntfs.FixedDrive,
    results: []?VolumeIndex,
    errors: []?ntfs.ScanError,
    cancel: *const std.atomic.Value(bool),
    next: std.atomic.Value(usize) = .init(0),

    fn work(j: *Job) void {
        while (true) {
            const i = j.next.fetchAdd(1, .monotonic);
            if (i >= j.drives.len) return;
            j.results[i] = ntfs.scanFixedVolume(j.gpa, j.io, j.drives[i], j.cancel) catch |err| blk: {
                j.errors[i] = err;
                break :blk null;
            };
        }
    }
};

pub fn run(gpa: Allocator, io: Io, roots: ?[]const []const u8, include: []const []const u8, cancel: *const std.atomic.Value(bool)) Allocator.Error!Result {
    var out: Result = .{};
    errdefer out.deinit(gpa);
    if (roots) |list| {
        for (list) |root| {
            var v = try search.walk.scanTree(gpa, io, root, cancel);
            out.volumes.append(gpa, v) catch |err| {
                v.deinit();
                return err;
            };
        }
        return out;
    }
    const drives = try ntfs.listFixedDrives(gpa, include);
    defer gpa.free(drives);
    if (drives.len == 0) return out;
    const results = try gpa.alloc(?VolumeIndex, drives.len);
    defer gpa.free(results);
    const errors = try gpa.alloc(?ntfs.ScanError, drives.len);
    defer gpa.free(errors);
    @memset(results, null);
    @memset(errors, null);
    var job: Job = .{ .gpa = gpa, .io = io, .drives = drives, .results = results, .errors = errors, .cancel = cancel };
    search.walk.runWorkers(io, drives.len, Job.work, &job);

    var w: std.Io.Writer = .fixed(&out.err_buf);
    var n_err: usize = 0;
    for (drives, results, errors, 0..) |d, *r, err, i| {
        if (!d.is_ntfs) {
            out.non_ntfs[out.non_ntfs_len] = d.root;
            out.non_ntfs_len += 1;
        }
        if (r.*) |v| {
            r.* = null;
            out.volumes.append(gpa, v) catch |e| {
                var vv = v;
                vv.deinit();
                for (results[i + 1 ..]) |*rest| if (rest.*) |*z| z.deinit();
                return e;
            };
        }
        if (err) |x| {
            w.print("{s}Could not index {s} ({s})", .{ if (n_err > 0) "; " else "", &d.root, @errorName(x) }) catch {};
            n_err += 1;
        }
    }
    out.err_len = w.end;
    return out;
}
