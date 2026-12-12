//! Installed font families for the font picker (VeloFiles' fonts.rs):
//! upright families only (no italic faces, no "@" vertical faces, no
//! "... Italic"/"... Oblique"), deduplicated case-insensitively, sorted.
//! EnumFontFamiliesExW on Windows, `fc-list` elsewhere.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../../platform/win32/shell_api.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Family names kept by lowercase key (first spelling wins).
pub const Families = struct {
    a: Allocator,
    map: std.StringArrayHashMapUnmanaged([]const u8) = .empty,

    pub fn add(f: *Families, raw: []const u8) !void {
        const name = std.mem.trim(u8, raw, " \t\r\n");
        if (name.len == 0 or name[0] == '@') return;
        const lower = try std.ascii.allocLowerString(f.a, name);
        if (std.mem.endsWith(u8, lower, " italic") or std.mem.endsWith(u8, lower, " oblique")) return;
        const gop = try f.map.getOrPut(f.a, lower);
        if (!gop.found_existing) gop.value_ptr.* = try f.a.dupe(u8, name);
    }

    /// The names sorted case-insensitively.
    pub fn sorted(f: *Families) ![]const []const u8 {
        const out = try f.a.dupe([]const u8, f.map.values());
        std.mem.sort([]const u8, out, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.ascii.orderIgnoreCase(x, y) == .lt;
            }
        }.less);
        return out;
    }
};

/// `fc-list :slant=0 family` output: comma-separated names per line.
pub fn parseFcList(f: *Families, out: []const u8) !void {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, ',');
        while (parts.next()) |p| try f.add(p);
    }
}

/// The families, in `a`.
pub fn systemFonts(a: Allocator, io: Io) ![]const []const u8 {
    var f: Families = .{ .a = a };
    if (builtin.os.tag == .windows) {
        const dc = api.GetDC(null) orelse return f.sorted();
        defer _ = api.ReleaseDC(null, dc);
        var lf: api.LOGFONTW = .{ .lfCharSet = api.DEFAULT_CHARSET };
        _ = api.EnumFontFamiliesExW(dc, &lf, onFont, @intCast(@intFromPtr(&f)), 0);
        return f.sorted();
    }
    const res = std.process.run(a, io, .{ .argv = &.{ "fc-list", ":slant=0", "family" } }) catch return f.sorted();
    if (res.term == .exited and res.term.exited == 0) try parseFcList(&f, res.stdout);
    return f.sorted();
}

fn onFont(lf: *const api.LOGFONTW, _: ?*const anyopaque, _: u32, lp: api.LPARAM) callconv(.winapi) i32 {
    if (lp == 0 or lf.lfItalic != 0) return 1;
    const f: *Families = @ptrFromInt(@as(usize, @intCast(lp)));
    const len = std.mem.indexOfScalar(u16, &lf.lfFaceName, 0) orelse lf.lfFaceName.len;
    const name = std.unicode.wtf16LeToWtf8Alloc(f.a, lf.lfFaceName[0..len]) catch return 1;
    f.add(name) catch {};
    return 1;
}

test "families filter, dedupe and sort" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Families = .{ .a = arena.allocator() };
    try parseFcList(&f, "DejaVu Sans,DejaVu Sans Condensed\n@MS Gothic\nNoto Serif Italic\nzeta\nDejaVu sans\n Arial \nFoo Oblique\n\n");
    const got = try f.sorted();
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("Arial", got[0]);
    try std.testing.expectEqualStrings("DejaVu Sans", got[1]);
    try std.testing.expectEqualStrings("DejaVu Sans Condensed", got[2]);
    try std.testing.expectEqualStrings("zeta", got[3]);
    const all = try systemFonts(arena.allocator(), std.testing.io);
    for (all) |n| try std.testing.expect(!std.mem.endsWith(u8, n, " Italic"));
}
