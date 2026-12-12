//! Test helpers for core/archive: temp dirs and the generated contents the
//! fixtures in testdata/ were made from (see testdata/gen_fixtures.py).
const std = @import("std");
const fs = @import("../fs/fs.zig");
const jobs = @import("../jobs.zig");

pub const gpa = std.testing.allocator;
pub const io = std.testing.io;

/// `gen(n)` of gen_fixtures.py: text lines mixed with x86-call-like and random bytes.
pub fn gen(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var x: u32 = 12345;
    var i: u64 = 0;
    while (out.items.len < n) : (i += 1) {
        if (i % 3 != 2) {
            var b: [64]u8 = undefined;
            try out.appendSlice(alloc, try std.fmt.bufPrint(&b, "line {d} lorem ipsum {d}\n", .{ i, i * 7 % 13 }));
        } else {
            try out.append(alloc, 0xE8);
            var w: [4]u8 = undefined;
            std.mem.writeInt(u32, &w, @intCast((i * 16) & 0xFFFF), .little);
            try out.appendSlice(alloc, &w);
            for (0..6) |_| {
                x = (x *% 1103515245 +% 12345) & 0x7FFF_FFFF;
                try out.append(alloc, @truncate(x >> 16));
            }
        }
    }
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(alloc);
}

/// `text(n)` of gen_fixtures.py: the text lines only.
pub fn text(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var i: u64 = 0;
    while (out.items.len < n) : (i += 1) {
        var b: [64]u8 = undefined;
        try out.appendSlice(alloc, try std.fmt.bufPrint(&b, "line {d} lorem ipsum {d}\n", .{ i, i * 7 % 13 }));
    }
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(alloc);
}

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
        while (it.next()) |part| out = fs.joinPath(t.a(), out, part) catch @panic("oom");
        return out;
    }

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
        return fs.exists(io, t.path(sub));
    }

    pub fn isDir(t: *Tmp, sub: []const u8) bool {
        return fs.isDir(io, t.path(sub));
    }

    /// Copies an embedded fixture to `sub` and returns its path.
    pub fn fixture(t: *Tmp, sub: []const u8, data: []const u8) ![]const u8 {
        try t.write(sub, data);
        return t.path(sub);
    }
};

/// Real workers for job tests (without, `jobs.submit` runs inline).
pub fn startJobs() void {
    jobs.init(io, null);
}

pub fn stopJobs() void {
    jobs.deinit();
}

/// Waits (2 ms per turn, at most ~10 s) until `cond(ctx)`.
pub fn waitFor(ctx: anytype, comptime cond: fn (@TypeOf(ctx)) bool) !void {
    var turns: usize = 0;
    while (!cond(ctx)) : (turns += 1) {
        if (turns > 5000) return error.Timeout;
        io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
}

test "generators match the fixture script" {
    const g = try gen(gpa, 100);
    defer gpa.free(g);
    try std.testing.expect(std.mem.startsWith(u8, g, "line 0 lorem ipsum 0\nline 1 lorem ipsum 7\n\xe8\x20\x00\x00\x00"));
    const t = try text(gpa, 10);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("line 0 lor", t);
}
