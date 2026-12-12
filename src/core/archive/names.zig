//! Names inside archives: format detection by extension, entry-path
//! normalization, the zip-slip guard, archive stems, unique output names,
//! legacy name decoding (CP437) and DOS/Unix time conversion.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// How an archive is read, from its extension.
pub const Kind = enum { zip, seven_z, tar, tar_gz, tar_bz2, tar_xz, tar_zst, gz, rar };

fn endsWith(path: []const u8, ext: []const u8) bool {
    return path.len >= ext.len and std.ascii.eqlIgnoreCase(path[path.len - ext.len ..], ext);
}

/// The reader for `path`, or null when the extension is not an archive.
pub fn kindOf(path: []const u8) ?Kind {
    const table = [_]struct { []const u8, Kind }{
        .{ ".zip", .zip },         .{ ".3mf", .zip },         .{ ".7z", .seven_z },
        .{ ".tar", .tar },         .{ ".tar.gz", .tar_gz },   .{ ".tgz", .tar_gz },
        .{ ".tar.bz2", .tar_bz2 }, .{ ".tbz2", .tar_bz2 },    .{ ".tar.xz", .tar_xz },
        .{ ".txz", .tar_xz },      .{ ".tar.zst", .tar_zst }, .{ ".tzst", .tar_zst },
        .{ ".rar", .rar },
    };
    for (table) |t| if (endsWith(path, t[0])) return t[1];
    if (endsWith(path, ".gz")) return .gz;
    return null;
}

/// VeloFiles' `is_supported_archive`.
pub fn isSupportedArchive(path: []const u8) bool {
    return kindOf(path) != null;
}

pub fn isTar(kind: Kind) bool {
    return switch (kind) {
        .tar, .tar_gz, .tar_bz2, .tar_xz, .tar_zst => true,
        else => false,
    };
}

/// VeloFiles' `normalize_rel_entry`: `/` separators, no leading `./`, no
/// leading or trailing `/`, `.` is empty. A slice of `out` (or of `raw`).
pub fn normalizeRel(out: []u8, raw: []const u8) []const u8 {
    const n = @min(out.len, raw.len);
    for (raw[0..n], out[0..n]) |c, *o| o.* = if (c == '\\') '/' else c;
    var s: []const u8 = out[0..n];
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    s = std.mem.trim(u8, s, "/");
    if (std.mem.eql(u8, s, ".")) return "";
    return s;
}

/// `normalizeRel` into a new allocation.
pub fn normalizeRelAlloc(gpa: Allocator, raw: []const u8) ![]u8 {
    const buf = try gpa.alloc(u8, raw.len);
    defer gpa.free(buf);
    return gpa.dupe(u8, normalizeRel(buf, raw));
}

pub const Style = enum { windows, posix };
pub const native_style: Style = if (builtin.os.tag == .windows) .windows else .posix;

/// Whether the entry path `rel` stays inside the destination: no `..`,
/// no root or drive, no NUL; on Windows also no `:` (streams, drives).
pub fn isSafeRel(style: Style, rel: []const u8) bool {
    if (rel.len == 0) return true;
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    if (rel[0] == '/' or rel[0] == '\\') return false;
    if (rel.len >= 2 and std.ascii.isAlphabetic(rel[0]) and rel[1] == ':') return false;
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (style == .windows and std.mem.indexOfScalar(u8, part, ':') != null) return false;
    }
    return true;
}

/// `base` joined with the components of `rel` (error.UnsafePath for
/// zip-slip paths). `.` and empty components are dropped.
pub fn safeJoin(gpa: Allocator, base: []const u8, rel: []const u8) ![]u8 {
    if (!isSafeRel(native_style, rel)) return error.UnsafePath;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, base);
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const last = out.last();
        if (last != null and last.? != '/' and last.? != '\\') try out.append(gpa, std.fs.path.sep);
        try out.appendSlice(gpa, part);
    }
    return out.toOwnedSlice(gpa);
}

/// VeloFiles' `archive_stem`: `a.tar.gz` -> `a`, `a.zip` -> `a`, never empty.
pub fn archiveStem(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    if (name.len == 0) return "Archive";
    for ([_][]const u8{ ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst" }) |c| {
        if (endsWith(name, c) and name.len > c.len) return name[0 .. name.len - c.len];
    }
    const stem = std.fs.path.stem(name);
    return if (stem.len == 0) name else stem;
}

/// `dest/stem+ext`, else `stem (n)+ext` for n in 2..999, else `stem_archive+ext`.
pub fn uniqueArchivePath(gpa: Allocator, io: Io, dest: []const u8, stem: []const u8, ext: []const u8) ![]u8 {
    return uniqueWith(gpa, io, dest, stem, ext, "_archive");
}

/// `dest/name`, else `name (n)` for n in 2..999, else `name_extracted`.
pub fn uniqueFolderPath(gpa: Allocator, io: Io, dest: []const u8, name: []const u8) ![]u8 {
    return uniqueWith(gpa, io, dest, name, "", "_extracted");
}

fn uniqueWith(gpa: Allocator, io: Io, dest: []const u8, stem: []const u8, ext: []const u8, last: []const u8) ![]u8 {
    {
        const name = try std.mem.concat(gpa, u8, &.{ stem, ext });
        defer gpa.free(name);
        const p = try fs.joinPath(gpa, dest, name);
        if (!fs.exists(io, p)) return p;
        gpa.free(p);
    }
    var n: u32 = 2;
    while (n < 1000) : (n += 1) {
        const name = try gpa.print("{s} ({d}){s}", .{ stem, n, ext });
        defer gpa.free(name);
        const p = try fs.joinPath(gpa, dest, name);
        if (!fs.exists(io, p)) return p;
        gpa.free(p);
    }
    const name = try std.mem.concat(gpa, u8, &.{ stem, last, ext });
    defer gpa.free(name);
    return fs.joinPath(gpa, dest, name);
}

/// Lowercase extension of `name` without the dot ("" for none), in `buf`.
pub fn lowerExt(buf: []u8, name: []const u8) []const u8 {
    const ext = std.fs.path.extension(name);
    if (ext.len <= 1 or ext.len - 1 > buf.len) return "";
    return std.ascii.lowerString(buf, ext[1..]);
}

const cp437_high = [128]u21{
    0xC7,   0xFC,   0xE9,   0xE2,   0xE4,   0xE0,   0xE5,   0xE7,   0xEA,   0xEB,   0xE8,   0xEF,   0xEE,   0xEC,   0xC4,   0xC5,
    0xC9,   0xE6,   0xC6,   0xF4,   0xF6,   0xF2,   0xFB,   0xF9,   0xFF,   0xD6,   0xDC,   0xA2,   0xA3,   0xA5,   0x20A7, 0x192,
    0xE1,   0xED,   0xF3,   0xFA,   0xF1,   0xD1,   0xAA,   0xBA,   0xBF,   0x2310, 0xAC,   0xBD,   0xBC,   0xA1,   0xAB,   0xBB,
    0x2591, 0x2592, 0x2593, 0x2502, 0x2524, 0x2561, 0x2562, 0x2556, 0x2555, 0x2563, 0x2551, 0x2557, 0x255D, 0x255C, 0x255B, 0x2510,
    0x2514, 0x2534, 0x252C, 0x251C, 0x2500, 0x253C, 0x255E, 0x255F, 0x255A, 0x2554, 0x2569, 0x2566, 0x2560, 0x2550, 0x256C, 0x2567,
    0x2568, 0x2564, 0x2565, 0x2559, 0x2558, 0x2552, 0x2553, 0x256B, 0x256A, 0x2518, 0x250C, 0x2588, 0x2584, 0x258C, 0x2590, 0x2580,
    0x3B1,  0xDF,   0x393,  0x3C0,  0x3A3,  0x3C3,  0xB5,   0x3C4,  0x3A6,  0x398,  0x3A9,  0x3B4,  0x221E, 0x3C6,  0x3B5,  0x2229,
    0x2261, 0xB1,   0x2265, 0x2264, 0x2320, 0x2321, 0xF7,   0x2248, 0xB0,   0x2219, 0xB7,   0x221A, 0x207F, 0xB2,   0x25A0, 0xA0,
};

/// CP437 bytes as UTF-8 (the ZIP default without the UTF-8 flag).
pub fn cp437ToUtf8(gpa: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (raw) |c| {
        if (c < 0x80) {
            try out.append(gpa, c);
        } else {
            var b: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp437_high[c - 0x80], &b) catch unreachable;
            try out.appendSlice(gpa, b[0..n]);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Days since 1970-01-01 of a civil date (Howard Hinnant's algorithm).
pub fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = if (month > 2) month - 3 else month + 9;
    const doy = @divTrunc(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// A DOS date/time as Unix milliseconds (local time treated as UTC, as
/// VeloFiles did); `fallback` for invalid stamps.
pub fn dosToUnixMs(date: u16, time: u16, fallback: i64) i64 {
    const year: i64 = 1980 + @as(i64, date >> 9);
    const month: i64 = (date >> 5) & 0xF;
    const day: i64 = date & 0x1F;
    if (month < 1 or month > 12 or day < 1) return fallback;
    const secs = daysFromCivil(year, month, day) * 86400 + @as(i64, time >> 11) * 3600 +
        @as(i64, (time >> 5) & 0x3F) * 60 + @as(i64, time & 0x1F) * 2;
    return secs * 1000;
}

/// Unix milliseconds as a DOS (date, time) pair, clamped to 1980..2107.
pub fn unixMsToDos(ms: i64) struct { date: u16, time: u16 } {
    const secs = @max(@divFloor(ms, 1000), 315532800); // 1980-01-01
    const days = @divFloor(secs, 86400);
    const rem = secs - days * 86400;
    // civil from days (inverse of daysFromCivil)
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    const yy: u16 = @intCast(std.math.clamp(y - 1980, 0, 127));
    return .{
        .date = (yy << 9) | (@as(u16, @intCast(m)) << 5) | @as(u16, @intCast(d)),
        .time = (@as(u16, @intCast(@divTrunc(rem, 3600))) << 11) | (@as(u16, @intCast(@mod(@divTrunc(rem, 60), 60))) << 5) | @as(u16, @intCast(@divTrunc(@mod(rem, 60), 2))),
    };
}

test "kinds by extension" {
    try std.testing.expectEqual(Kind.tar_gz, kindOf("a/B.TAR.GZ").?);
    try std.testing.expectEqual(Kind.gz, kindOf("x.gz").?);
    try std.testing.expectEqual(Kind.zip, kindOf("m.3mf").?);
    try std.testing.expectEqual(Kind.tar_zst, kindOf("m.tzst").?);
    try std.testing.expect(kindOf("a.txt") == null);
    try std.testing.expect(isSupportedArchive("pkg.rar"));
}

test "normalize and zip-slip guard" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a/b", normalizeRel(&buf, "././a\\b/"));
    try std.testing.expectEqualStrings("", normalizeRel(&buf, "."));
    try std.testing.expect(isSafeRel(.posix, "a/./b"));
    try std.testing.expect(!isSafeRel(.posix, "../x"));
    try std.testing.expect(!isSafeRel(.posix, "a/../../x"));
    try std.testing.expect(!isSafeRel(.posix, "/etc/passwd"));
    try std.testing.expect(!isSafeRel(.windows, "C:\\x"));
    try std.testing.expect(!isSafeRel(.windows, "a/b:stream"));
    try std.testing.expect(isSafeRel(.posix, "a/b:c"));
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.UnsafePath, safeJoin(gpa, "/d", "x/../../y"));
    const j = try safeJoin(gpa, "/d", "x/./y");
    defer gpa.free(j);
    const want = if (native_style == .windows) "/d\\x\\y" else "/d/x/y";
    try std.testing.expectEqualStrings(want, j);
}

test "stems and names" {
    try std.testing.expectEqualStrings("data", archiveStem("/x/data.tar.gz"));
    try std.testing.expectEqualStrings("data", archiveStem("data.tgz"));
    try std.testing.expectEqualStrings("a.b", archiveStem("a.b.zip"));
    const gpa = std.testing.allocator;
    const s = try cp437ToUtf8(gpa, "a\x81\xe1");
    defer gpa.free(s);
    try std.testing.expectEqualStrings("aüß", s);
    var eb: [8]u8 = undefined;
    try std.testing.expectEqualStrings("txt", lowerExt(&eb, "A.TXT"));
}

test "dos time round trip" {
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    const ms: i64 = 1700000000 * 1000; // 2023-11-14 22:13:20
    const d = unixMsToDos(ms);
    try std.testing.expectEqual(ms, dosToUnixMs(d.date, d.time, 0));
    try std.testing.expectEqual(@as(i64, 7), dosToUnixMs(0, 0, 7));
}
