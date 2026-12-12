//! Display formatting (VeloFiles' format.ts): sizes, dates, names, kinds,
//! icon names, plus local-calendar helpers. Time zones are passed in as
//! a UTC offset in minutes; nothing here reads a clock.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const FileEntry = types.FileEntry;

/// Windows Explorer style (`StrFormatByteSizeEx`, truncating): `399 GB`, `12.3 MB`, `1.50 KB`.
pub fn bytes(buf: []u8, n: u64) []const u8 {
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "";
    const units = [_][]const u8{ "KB", "MB", "GB", "TB" };
    var val: f64 = @as(f64, @floatFromInt(n)) / 1024.0;
    var idx: usize = 0;
    while (val >= 1024 and idx < units.len - 1) : (idx += 1) val /= 1024;
    if (val >= 100) return std.fmt.bufPrint(buf, "{d} {s}", .{ @as(u64, @intFromFloat(@floor(val + 1e-9))), units[idx] }) catch "";
    if (val >= 10) {
        const t = @floor(val * 10 + 1e-9) / 10;
        return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ t, units[idx] }) catch "";
    }
    const t = @floor(val * 100 + 1e-9) / 100;
    return std.fmt.bufPrint(buf, "{d:.2} {s}", .{ t, units[idx] }) catch "";
}

pub const day_ms: i64 = 24 * 60 * 60 * 1000;

pub const Civil = struct { year: i32, month: u8, day: u8 };

/// Days since 1970-01-01 to a calendar date (proleptic Gregorian).
pub fn civilFromDays(days: i64) Civil {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return .{ .year = @intCast(y), .month = @intCast(m), .day = @intCast(d) };
}

/// A calendar date to days since 1970-01-01; month may be out of 1..12 (it carries).
pub fn daysFromCivil(year: i32, month: i32, day: i32) i64 {
    var y: i64 = year;
    var m: i64 = month;
    y += @divFloor(m - 1, 12);
    m = @mod(m - 1, 12) + 1;
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Local time pieces of `ms` (UTC epoch) at `tz_min` minutes east of UTC.
pub const Local = struct {
    date: Civil,
    hour: u8,
    minute: u8,
    /// 0 = Monday.
    weekday: u8,
    /// Days since the epoch of the local date.
    days: i64,

    pub fn of(ms: i64, tz_min: i32) Local {
        const local_ms = ms + @as(i64, tz_min) * 60_000;
        const days = @divFloor(local_ms, day_ms);
        const rem = local_ms - days * day_ms;
        return .{
            .date = civilFromDays(days),
            .hour = @intCast(@divFloor(rem, 3_600_000)),
            .minute = @intCast(@mod(@divFloor(rem, 60_000), 60)),
            .weekday = @intCast(@mod(days + 3, 7)), // 1970-01-01 was a Thursday
            .days = days,
        };
    }
};

/// UTC epoch ms of local midnight starting `days` (local days since epoch).
pub fn localMidnightMs(days: i64, tz_min: i32) i64 {
    return days * day_ms - @as(i64, tz_min) * 60_000;
}

/// `2026-12-06 14:00`, or `—` for unknown (0).
pub fn date(buf: []u8, ms: i64, tz_min: i32) []const u8 {
    if (ms == 0) return "—";
    const l = Local.of(ms, tz_min);
    return std.fmt.bufPrint(buf, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(@max(0, l.date.year))), l.date.month, l.date.day, l.hour, l.minute,
    }) catch "";
}

/// The name shown for an entry: without its extension when hidden (dotfiles keep theirs).
pub fn displayName(e: FileEntry, show_extensions: bool) []const u8 {
    if (e.is_dir or show_extensions) return e.name;
    return str.splitName(e.name, false).stem;
}

/// Kind text of an entry. Views pass localized strings; `english` is the default.
pub const KindLabels = struct {
    folder: []const u8 = "Folder",
    /// `{s}` is the uppercased extension.
    ext_file_suffix: []const u8 = " File",
    image: []const u8 = "Image",
    code: []const u8 = "Code",
    document: []const u8 = "Document",
    archive: []const u8 = "Archive",
    audio: []const u8 = "Audio",
    video: []const u8 = "Video",
    executable: []const u8 = "Application",
    file: []const u8 = "File",

    pub const english: KindLabels = .{};

    /// Writes the kind label of `e` into `buf`.
    pub fn label(k: KindLabels, buf: []u8, e: FileEntry) []const u8 {
        if (e.is_dir) return k.folder;
        if (e.extension.len > 0) {
            if (e.extension.len + k.ext_file_suffix.len > buf.len) return k.file;
            const up = std.ascii.upperString(buf, e.extension);
            @memcpy(buf[up.len..][0..k.ext_file_suffix.len], k.ext_file_suffix);
            return buf[0 .. up.len + k.ext_file_suffix.len];
        }
        return switch (e.kind) {
            .image => k.image,
            .code => k.code,
            .document => k.document,
            .archive => k.archive,
            .audio => k.audio,
            .video => k.video,
            .executable => k.executable,
            .folder => k.folder,
            .file => k.file,
        };
    }
};

pub const Tone = enum { folder, media, code, default, archive, muted, warning, success, primary };
pub const Icon = struct { name: []const u8, tone: Tone };

pub fn iconForKind(kind: types.FileKind) Icon {
    return switch (kind) {
        .folder => .{ .name = "folder", .tone = .folder },
        .image => .{ .name = "file-image", .tone = .media },
        .code => .{ .name = "file-code", .tone = .code },
        .document => .{ .name = "file-text", .tone = .default },
        .archive => .{ .name = "file-archive", .tone = .archive },
        .audio => .{ .name = "file-audio", .tone = .media },
        .video => .{ .name = "file-video", .tone = .media },
        .executable => .{ .name = "terminal", .tone = .muted },
        .file => .{ .name = "file", .tone = .muted },
    };
}

fn extIn(ext: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |x| if (str.eqlIgnoreCase(ext, x)) return true;
    return false;
}

/// The bundled (lucide) icon of an entry, from its name, extension and kind.
pub fn iconForEntry(e: FileEntry) Icon {
    if (e.is_dir) return .{ .name = "folder", .tone = .folder };
    const x = e.extension;
    if (str.startsWithIgnoreCase(e.name, ".git")) return .{ .name = "git-branch", .tone = .archive };
    if (str.eqlIgnoreCase(x, "lock") or str.endsWithIgnoreCase(e.name, "-lock.json") or str.endsWithIgnoreCase(e.name, "-lock.yaml"))
        return .{ .name = "file-lock", .tone = .muted };
    if (str.eqlIgnoreCase(x, "3mf")) return .{ .name = "file-archive", .tone = .archive };
    if (extIn(x, &.{ "json", "jsonc" })) return .{ .name = "file-braces", .tone = .warning };
    if (extIn(x, &.{ "toml", "yaml", "yml", "ini", "cfg", "conf", "env" })) return .{ .name = "file-cog", .tone = .muted };
    if (extIn(x, &.{ "sh", "bash", "zsh", "ps1", "bat", "cmd" })) return .{ .name = "file-terminal", .tone = .success };
    if (extIn(x, &.{ "md", "mdx" })) return .{ .name = "book-open", .tone = .primary };
    if (extIn(x, &.{ "sql", "db", "sqlite", "sqlite3" })) return .{ .name = "database", .tone = .code };
    if (extIn(x, &.{ "csv", "tsv", "xls", "xlsx" })) return .{ .name = "file-spreadsheet", .tone = .success };
    if (extIn(x, &.{ "diff", "patch" })) return .{ .name = "file-diff", .tone = .warning };
    if (extIn(x, &.{ "ttf", "otf", "woff", "woff2" })) return .{ .name = "file-type", .tone = .media };
    return iconForKind(e.kind);
}

pub fn quickAccessIcon(id: types.QuickAccessId) []const u8 {
    return switch (id) {
        .home => "home",
        .desktop => "monitor",
        .downloads => "download",
        .documents => "file-text",
        .pictures => "image",
        .music => "music",
        .videos => "film",
    };
}

pub fn isPreviewableImage(e: FileEntry) bool {
    return !e.is_dir and extIn(e.extension, &.{ "png", "jpg", "jpeg", "gif", "webp", "svg", "bmp", "ico" });
}

test "bytes like Explorer" {
    const t = std.testing;
    var b: [32]u8 = undefined;
    try t.expectEqualStrings("0 B", bytes(&b, 0));
    try t.expectEqualStrings("1023 B", bytes(&b, 1023));
    try t.expectEqualStrings("1.00 KB", bytes(&b, 1024));
    try t.expectEqualStrings("1.49 KB", bytes(&b, 1530));
    try t.expectEqualStrings("12.3 MB", bytes(&b, 12_900_000));
    // 399.93 GB truncates to 399 GB.
    try t.expectEqualStrings("399 GB", bytes(&b, 429_421_000_000));
}

test "calendar and dates" {
    const t = std.testing;
    const d = daysFromCivil(2026, 12, 6);
    const c = civilFromDays(d);
    try t.expectEqual(@as(i32, 2026), c.year);
    try t.expectEqual(@as(u8, 12), c.month);
    try t.expectEqual(@as(u8, 6), c.day);
    try t.expectEqual(daysFromCivil(2027, 1, 1), daysFromCivil(2026, 13, 1));
    const ms = localMidnightMs(d, 480) + 14 * 3_600_000;
    var b: [32]u8 = undefined;
    try t.expectEqualStrings("2026-12-06 14:00", date(&b, ms, 480));
    try t.expectEqualStrings("—", date(&b, 0, 0));
    try t.expectEqual(@as(u8, 6), Local.of(ms, 480).weekday); // a Sunday
}

test "display names and kinds (format.test.tsx)" {
    const t = std.testing;
    var e = str.testEntry("C:\\demo", "report.pdf", false);
    try t.expectEqualStrings("report.pdf", displayName(e, true));
    try t.expectEqualStrings("report", displayName(e, false));
    e.name = "archive.tar.gz";
    try t.expectEqualStrings("archive.tar", displayName(e, false));
    e.name = ".gitignore";
    try t.expectEqualStrings(".gitignore", displayName(e, false));
    const f = str.testEntry("C:\\demo", "v1.2.3", true);
    try t.expectEqualStrings("v1.2.3", displayName(f, false));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("Folder", KindLabels.english.label(&buf, f));
    try t.expectEqualStrings("MD File", KindLabels.english.label(&buf, str.testEntry("C:\\d", "a.md", false)));
    try t.expectEqualStrings("book-open", iconForEntry(str.testEntry("C:\\d", "a.md", false)).name);
}
