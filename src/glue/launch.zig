//! The command line: `myexplorer [path] [/select,path]`, for the first
//! launch and for later ones handed over by the single instance lock.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const Allocator = std.mem.Allocator;

pub const Target = app.windows.LaunchTarget;

/// The launch target among `args` (without the program), relative paths
/// against `cwd`. Off Windows an absolute POSIX path counts too.
pub fn parse(gpa: Allocator, args: []const []const u8, cwd: []const u8) !?Target {
    if (try app.windows.parseLaunchTarget(gpa, args, cwd)) |t| return t;
    if (builtin.os.tag == .windows) return null;
    for (args) |a| if (a.len > 1 and a[0] == '/' and !std.mem.startsWith(u8, a, "/select")) {
        return .{ .path = try gpa.dupe(u8, std.mem.trimEnd(u8, a, "/")), .select = false };
    };
    return null;
}

/// Where a target opens: a folder opens itself, unless `/select`; a file
/// (or `/select`) opens its parent with it selected.
pub const Open = struct { dir: []const u8, select: ?[]const u8 };

pub fn resolve(io: std.Io, t: Target) Open {
    if (!t.select and fs.isDir(io, t.path)) return .{ .dir = t.path, .select = null };
    const parent = app.paths.parentDir(t.path) orelse return .{ .dir = t.path, .select = null };
    return .{ .dir = parent, .select = t.path };
}

test "launch targets" {
    const t = std.testing;
    const gpa = t.allocator;
    const a = (try parse(gpa, &.{ "/select,C:\\x\\y.txt" }, "C:\\")).?;
    defer gpa.free(a.path);
    try t.expect(a.select);
    try t.expectEqualStrings("C:\\x\\y.txt", a.path);
    if (builtin.os.tag != .windows) {
        const b = (try parse(gpa, &.{"/tmp/"}, "/")).?;
        defer gpa.free(b.path);
        try t.expectEqualStrings("/tmp", b.path);
        const o = resolve(t.io, b);
        try t.expectEqualStrings("/tmp", o.dir);
    }
}
