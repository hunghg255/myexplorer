//! Pure parts of the Recycle Bin (VeloFiles' trash.rs): `$I` metadata
//! files, volume GUIDs, restore names, and the error tags the UI matches.
const std = @import("std");

const Allocator = std.mem.Allocator;

const windows_epoch_diff_100ns: u64 = 116_444_736_000_000_000;

/// The error tag of a recycle that would exceed the bin's size limit.
pub const too_large_prefix = "RECYCLE_TOO_LARGE:";
/// The error tag of a recycle the drive cannot do (it would delete for good).
pub const unavailable_prefix = "RECYCLE_UNAVAILABLE:";

/// `RECYCLE_TOO_LARGE:<limitBytes>` (0 when the limit is unknown).
pub fn tooLarge(a: Allocator, limit_bytes: u64) ![]const u8 {
    return a.print(too_large_prefix ++ "{d}", .{limit_bytes});
}

/// `RECYCLE_UNAVAILABLE: <detail>`.
pub fn unavailable(a: Allocator, detail: []const u8) ![]const u8 {
    return a.print(unavailable_prefix ++ " {s}", .{detail});
}

/// The limit of a `RECYCLE_TOO_LARGE:` message, or null for other messages.
pub fn parseTooLarge(msg: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, msg, too_large_prefix)) return null;
    return std.fmt.parseInt(u64, msg[too_large_prefix.len..], 10) catch null;
}

pub fn isUnavailable(msg: []const u8) bool {
    return std.mem.startsWith(u8, msg, unavailable_prefix);
}

/// FILETIME ticks to Unix ms; 0 for times before 1970.
pub fn filetimeToUnixMs(ft: u64) i64 {
    if (ft <= windows_epoch_diff_100ns) return 0;
    return @intCast((ft - windows_epoch_diff_100ns) / 10_000);
}

pub const IFile = struct { original_path: []const u8, size: u64, deleted_ms: i64 };

/// A `$I` file: version 1 has the path in a 520-byte field at 24; version
/// 2 has a u32 character count at 24 and the path at 28. Path in `a`.
pub fn parseIFile(a: Allocator, bytes: []const u8) ?IFile {
    if (bytes.len < 26) return null;
    const version = std.mem.readInt(u64, bytes[0..8], .little);
    const size = std.mem.readInt(u64, bytes[8..16], .little);
    const ft = std.mem.readInt(u64, bytes[16..24], .little);
    const raw: []const u8 = switch (version) {
        1 => bytes[24..@min(bytes.len, 24 + 520)],
        2 => blk: {
            if (bytes.len < 28) return null;
            const chars = std.mem.readInt(u32, bytes[24..28], .little);
            const end = @min(bytes.len, 28 + @as(usize, chars) *| 2);
            break :blk bytes[28..end];
        },
        else => return null,
    };
    var units: std.ArrayList(u16) = .empty;
    defer units.deinit(a);
    var i: usize = 0;
    while (i + 1 < raw.len) : (i += 2) {
        const u = std.mem.readInt(u16, raw[i..][0..2], .little);
        if (u == 0) break;
        units.append(a, u) catch return null;
    }
    if (units.items.len == 0) return null;
    const path = std.unicode.wtf16LeToWtf8Alloc(a, units.items) catch return null;
    return .{ .original_path = path, .size = size, .deleted_ms = filetimeToUnixMs(ft) };
}

/// `{guid}` of a volume name like `\\?\Volume{91927d2d-...}\`.
pub fn extractVolumeGuid(volume_name: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, volume_name, '{') orelse return null;
    const end = std.mem.indexOfScalarPos(u8, volume_name, start, '}') orelse return null;
    return volume_name[start .. end + 1];
}

/// `...\$R<suffix>` beside `...\$I<suffix>`, in `a`; null for other names.
pub fn pairedRPath(a: Allocator, i_path: []const u8) !?[]const u8 {
    const name_at = (std.mem.lastIndexOfAny(u8, i_path, "\\/") orelse return null) + 1;
    if (!std.mem.startsWith(u8, i_path[name_at..], "$I")) return null;
    return try std.mem.concat(a, u8, &.{ i_path[0..name_at], "$R", i_path[name_at + 2 ..] });
}

/// The n-th restore name for `name` (n >= 1): "stem - Restored.ext",
/// "stem - Restored (n).ext"; no extension: "name - Restored (n)".
pub fn restoreName(a: Allocator, name: []const u8, n: u64) ![]const u8 {
    const ext = std.fs.path.extension(name);
    const has_ext = ext.len > 1 and ext.len < name.len;
    const stem = if (has_ext) name[0 .. name.len - ext.len] else name;
    if (has_ext) {
        if (n == 1) return a.print("{s} - Restored{s}", .{ stem, ext });
        return a.print("{s} - Restored ({d}){s}", .{ stem, n, ext });
    }
    if (n == 1) return a.print("{s} - Restored", .{name});
    return a.print("{s} - Restored ({d})", .{ name, n });
}

/// The `paths` as a double-NUL UTF-16 list (SHFileOperation style).
pub fn doubleNullUtf16(a: Allocator, paths: []const []const u8) ![]u16 {
    var out: std.ArrayList(u16) = .empty;
    for (paths) |p| {
        const w = try std.unicode.wtf8ToWtf16LeAlloc(a, p);
        try out.appendSlice(a, w);
        try out.append(a, 0);
    }
    try out.append(a, 0);
    return out.items;
}

test "error tags are byte-exact" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("RECYCLE_TOO_LARGE:1048576", try tooLarge(a, 1 << 20));
    try std.testing.expectEqual(@as(?u64, 1048576), parseTooLarge("RECYCLE_TOO_LARGE:1048576"));
    try std.testing.expectEqual(@as(?u64, null), parseTooLarge("other"));
    const u = try unavailable(a, "Recycle Bin is disabled or unavailable on this drive.");
    try std.testing.expect(isUnavailable(u));
    try std.testing.expectEqualStrings("RECYCLE_UNAVAILABLE: Recycle Bin is disabled or unavailable on this drive.", u);
}

test "$I metadata v1 and v2" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.unicode.utf8ToUtf16LeStringLiteral("F:\\Temp\\hello.txt");
    var v2: std.ArrayList(u8) = .empty;
    for ([_]u64{ 2, 1234, 133_500_000_000_000_000 }) |v| try v2.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, v)));
    try v2.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, path.len + 1)));
    for (path) |u| try v2.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, u)));
    try v2.appendSlice(a, &.{ 0, 0 });
    const p2 = parseIFile(a, v2.items).?;
    try std.testing.expectEqualStrings("F:\\Temp\\hello.txt", p2.original_path);
    try std.testing.expectEqual(@as(u64, 1234), p2.size);
    try std.testing.expect(p2.deleted_ms > 1_700_000_000_000);

    var v1: std.ArrayList(u8) = .empty;
    for ([_]u64{ 1, 42, 133_500_000_000_000_000 }) |v| try v1.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, v)));
    for (path) |u| try v1.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, u)));
    try v1.appendNTimes(a, 0, 24 + 520 - v1.items.len);
    const p1 = parseIFile(a, v1.items).?;
    try std.testing.expectEqualStrings("F:\\Temp\\hello.txt", p1.original_path);
    try std.testing.expectEqual(@as(u64, 42), p1.size);
    try std.testing.expect(parseIFile(a, "short") == null);
}

test "volume guids, paired names, restore names, double-NUL lists" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{91927d2d-12d8-467b-bb30-0fc11a22032a}", extractVolumeGuid("\\\\?\\Volume{91927d2d-12d8-467b-bb30-0fc11a22032a}\\").?);
    try std.testing.expect(extractVolumeGuid("D:\\") == null);
    try std.testing.expectEqualStrings("C:\\$Recycle.Bin\\S-1\\$RAB12.txt", (try pairedRPath(a, "C:\\$Recycle.Bin\\S-1\\$IAB12.txt")).?);
    try std.testing.expect((try pairedRPath(a, "C:\\x\\$RAB")) == null);
    try std.testing.expectEqualStrings("a - Restored.txt", try restoreName(a, "a.txt", 1));
    try std.testing.expectEqualStrings("a - Restored (3).txt", try restoreName(a, "a.txt", 3));
    try std.testing.expectEqualStrings("dir - Restored (2)", try restoreName(a, "dir", 2));
    const buf = try doubleNullUtf16(a, &.{ "C:\\a", "C:\\b" });
    try std.testing.expectEqual(@as(u16, 0), buf[buf.len - 1]);
    try std.testing.expectEqual(@as(u16, 0), buf[buf.len - 2]);
    try std.testing.expectEqual(@as(i64, 0), filetimeToUnixMs(5));
}
