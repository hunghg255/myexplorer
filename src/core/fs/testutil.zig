//! Temp-dir helpers for core/fs tests.
const std = @import("std");
const paths = @import("paths.zig");
const jobs = @import("../jobs.zig");

pub const gpa = std.testing.allocator;
pub const io = std.testing.io;

pub const Tmp = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,

    pub fn init() !Tmp {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(root);
        return .{ .tmp = tmp, .root = try gpa.dupe(u8, root), .arena = .init(gpa) };
    }

    pub fn deinit(t: *Tmp) void {
        t.arena.deinit();
        gpa.free(t.root);
        t.tmp.cleanup();
    }

    pub fn a(t: *Tmp) std.mem.Allocator {
        return t.arena.allocator();
    }

    /// The absolute path of `sub` ("/"-separated parts are joined natively).
    pub fn path(t: *Tmp, sub: []const u8) []const u8 {
        var out: []const u8 = t.root;
        var it = std.mem.tokenizeScalar(u8, sub, '/');
        while (it.next()) |part| out = paths.join(t.a(), out, part) catch @panic("oom");
        return out;
    }

    /// Writes `sub`, making its folders first.
    pub fn write(t: *Tmp, sub: []const u8, data: []const u8) !void {
        if (std.mem.findScalarLast(u8, sub, '/')) |i| try t.mkdir(sub[0..i]);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = t.path(sub), .data = data });
    }

    pub fn mkdir(t: *Tmp, sub: []const u8) !void {
        try std.Io.Dir.cwd().createDirPath(io, t.path(sub));
    }

    pub fn read(t: *Tmp, sub: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, t.path(sub), t.a(), .limited(64 << 20));
    }

    pub fn exists(t: *Tmp, sub: []const u8) bool {
        return paths.exists(io, t.path(sub));
    }
};

/// Real workers for job tests (without, `jobs.submit` runs inline).
pub fn startJobs() void {
    jobs.init(io, null);
}

pub fn stopJobs() void {
    jobs.deinit();
}

/// Waits (sleeping 2 ms per turn, at most ~10 s) until `cond(ctx)`.
pub fn waitFor(ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
    var turns: usize = 0;
    while (!cond(ctx)) : (turns += 1) {
        if (turns > 5000) return error.Timeout;
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
}
