//! The rolling local log (VeloFiles' logging.rs): single-line records
//! `[<ISO UTC>] [LEVEL] [scope] message` in `myexplorer.log`, rotated at
//! 2 MiB keeping 2 backups. Directory: `MYEXPLORER_LOG_DIR`, else
//! `%LocalAppData%\myexplorer\logs` (Windows) or
//! `$XDG_STATE_HOME/myexplorer/logs`, `~/.local/state/myexplorer/logs`.
const std = @import("std");
const builtin = @import("builtin");
const tasks = @import("tasks.zig");
const fs = @import("../fs/fs.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;

pub const file_name = "myexplorer.log";
pub const max_bytes: u64 = 2 * 1024 * 1024;
pub const max_rotated = 2;
pub const max_message_chars = 4096;
pub const max_scope_chars = 64;
pub const recent_tail_bytes: u64 = 256 * 1024;
pub const max_recent_lines = 200;

var mutex: Io.Mutex = .init;

fn envTrimmed(a: Allocator, name: []const u8) ?[]const u8 {
    const v = fs.getEnv(a, name) orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len == 0) null else t;
}

/// The logs folder (not created), in `a`.
pub fn logDir(a: Allocator) ![]const u8 {
    if (envTrimmed(a, "MYEXPLORER_LOG_DIR")) |d| return d;
    if (is_windows) {
        if (envTrimmed(a, "LOCALAPPDATA")) |d| return std.fs.path.join(a, &.{ d, "myexplorer", "logs" });
        const tmp = envTrimmed(a, "TEMP") orelse "C:\\Windows\\Temp";
        return std.fs.path.join(a, &.{ tmp, "myexplorer", "logs" });
    }
    if (envTrimmed(a, "XDG_STATE_HOME")) |d| return std.fs.path.join(a, &.{ d, "myexplorer", "logs" });
    if (envTrimmed(a, "HOME")) |h| return std.fs.path.join(a, &.{ h, ".local", "state", "myexplorer", "logs" });
    return "/tmp/myexplorer/logs";
}

/// The logs folder, created if missing (`logDirPath`).
pub fn logDirPath(a: Allocator, io: Io) ![]const u8 {
    const d = try logDir(a);
    Io.Dir.cwd().createDirPath(io, d) catch {};
    return d;
}

pub fn normalizeLevel(raw: []const u8) []const u8 {
    var buf: [16]u8 = undefined;
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len > buf.len) return "INFO";
    const l = std.ascii.lowerString(&buf, t);
    if (std.mem.eql(u8, l, "error") or std.mem.eql(u8, l, "err")) return "ERROR";
    if (std.mem.eql(u8, l, "warn") or std.mem.eql(u8, l, "warning")) return "WARN";
    if (std.mem.eql(u8, l, "debug")) return "DEBUG";
    return "INFO";
}

/// One line: newlines become " | ", controls dropped, tabs spaced, at
/// most `max_chars` characters then "…".
pub fn sanitizeInline(a: Allocator, raw: []const u8, max_chars: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var prev_sep = false;
    const view = std.unicode.Utf8View.init(std.mem.trim(u8, raw, " \t\r\n")) catch return a.dupe(u8, "");
    var it = view.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const c = std.unicode.utf8Decode(slice) catch continue;
        if (c == '\r' or c == '\n') {
            if (!prev_sep and out.items.len > 0) {
                if (count + 3 > max_chars) {
                    try out.appendSlice(a, "…");
                    break;
                }
                try out.appendSlice(a, " | ");
                count += 3;
                prev_sep = true;
            }
            continue;
        }
        prev_sep = false;
        if (isControl(c) and c != '\t') continue;
        if (count >= max_chars) {
            try out.appendSlice(a, "…");
            break;
        }
        if (c == '\t') try out.append(a, ' ') else try out.appendSlice(a, slice);
        count += 1;
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn isControl(c: u21) bool {
    return c < 0x20 or (c >= 0x7F and c < 0xA0);
}

/// `YYYY-MM-DDTHH:MM:SS.mmmZ` (proleptic Gregorian).
pub fn formatUtcTimestamp(buf: []u8, epoch_ms: u64) []const u8 {
    const total_secs: i64 = @intCast(epoch_ms / 1000);
    const millis = epoch_ms % 1000;
    const days = @divFloor(total_secs, 86_400);
    const sod = @mod(total_secs, 86_400);
    // Howard Hinnant's civil_from_days.
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe: u64 = @intCast(z - era * 146_097);
    const yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const day = doy - (153 * mp + 2) / 5 + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = y + @intFromBool(month <= 2);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u64, @intCast(year)), month, day, @as(u64, @intCast(@divTrunc(sod, 3600))), @as(u64, @intCast(@divTrunc(@mod(sod, 3600), 60))), @as(u64, @intCast(@mod(sod, 60))), millis,
    }) catch buf[0..0];
}

fn rotatedPath(a: Allocator, base: []const u8, index: usize) ![]const u8 {
    return a.print("{s}.{d}", .{ base, index });
}

fn rotateIfNeeded(a: Allocator, io: Io, log_path: []const u8, limit: u64) void {
    const cwd = Io.Dir.cwd();
    const st = cwd.statFile(io, log_path, .{}) catch return;
    if (st.size < limit) return;
    const oldest = rotatedPath(a, log_path, max_rotated) catch return;
    cwd.deleteFile(io, oldest) catch {};
    var idx: usize = max_rotated - 1;
    while (idx >= 1) : (idx -= 1) {
        const src = rotatedPath(a, log_path, idx) catch return;
        const dst = rotatedPath(a, log_path, idx + 1) catch return;
        Io.Dir.rename(.cwd(), src, .cwd(), dst, io) catch {};
    }
    const first = rotatedPath(a, log_path, 1) catch return;
    Io.Dir.rename(.cwd(), log_path, .cwd(), first, io) catch {};
}

/// Appends one record to `dir` (rotating at `limit` bytes). Never fails.
pub fn appendToDir(io: Io, dir: []const u8, limit: u64, level: []const u8, scope: []const u8, message: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = sanitizeInline(a, message, max_message_chars) catch return;
    if (msg.len == 0) return;
    const sc = sanitizeInline(a, scope, max_scope_chars) catch return;
    var ts_buf: [32]u8 = undefined;
    const now_ms: u64 = @intCast(@max(0, @divTrunc(Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms)));
    const line = a.print("[{s}] [{s}] [{s}] {s}\n", .{ formatUtcTimestamp(&ts_buf, now_ms), normalizeLevel(level), if (sc.len == 0) "app" else sc, msg }) catch return;
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    Io.Dir.cwd().createDirPath(io, dir) catch return;
    const path = std.fs.path.join(a, &.{ dir, file_name }) catch return;
    rotateIfNeeded(a, io, path, limit);
    const f = Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
    defer f.close(io);
    const end = f.length(io) catch return;
    f.writePositionalAll(io, line, end) catch {};
}

/// Appends one record to the app log (`writeLog`). Never fails.
pub fn writeLog(io: Io, level: []const u8, scope: []const u8, message: []const u8) void {
    var buf: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const dir = logDir(fba.allocator()) catch return;
    appendToDir(io, dir, max_bytes, level, scope, message);
}

/// The last `max_lines` non-empty lines (only WARN/ERROR with
/// `errors_only`) of the log in `dir`, joined by "\n", in `a`.
pub fn readRecentFromDir(a: Allocator, io: Io, dir: []const u8, max_lines: usize, errors_only: bool) ![]const u8 {
    if (max_lines == 0) return "";
    const path = try std.fs.path.join(a, &.{ dir, file_name });
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return "";
    defer f.close(io);
    const len = f.length(io) catch return "";
    if (len == 0) return "";
    const start = if (len > recent_tail_bytes) len - recent_tail_bytes else 0;
    const buf = try a.alloc(u8, @intCast(len - start));
    const n = f.readPositionalAll(io, buf, start) catch return "";
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, buf[0..n], '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const keep = if (errors_only)
            std.mem.indexOf(u8, line, "] [ERROR] ") != null or std.mem.indexOf(u8, line, "] [WARN] ") != null
        else
            std.mem.trim(u8, line, " \t").len > 0;
        if (keep) try lines.append(a, line);
    }
    const from = if (lines.items.len > max_lines) lines.items.len - max_lines else 0;
    return std.mem.join(a, "\n", lines.items[from..]);
}

/// `recentLogs`: at most 200 lines.
pub fn recentLogs(a: Allocator, io: Io, max_lines: u32, errors_only: bool) ![]const u8 {
    return readRecentFromDir(a, io, try logDir(a), @min(max_lines, max_recent_lines), errors_only);
}

test "UTC timestamps" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", formatUtcTimestamp(&buf, 0));
    try std.testing.expectEqualStrings("2026-12-09T12:34:56.789Z", formatUtcTimestamp(&buf, 1_796_819_696_789));
    try std.testing.expectEqualStrings("2000-02-29T23:59:59.999Z", formatUtcTimestamp(&buf, 951_868_799_999));
}

test "levels and inline sanitising" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("ERROR", normalizeLevel(" Err "));
    try std.testing.expectEqualStrings("WARN", normalizeLevel("warning"));
    try std.testing.expectEqualStrings("INFO", normalizeLevel("verbose"));
    try std.testing.expectEqualStrings("a | b c", try sanitizeInline(a, "a\r\n\nb\tc\x07", 100));
    try std.testing.expectEqualStrings("abc…", try sanitizeInline(a, "abcdef", 3));
    try std.testing.expectEqualStrings("ä…", try sanitizeInline(a, "äö", 1));
}

test "writes, rotates and reads recent error lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "logs" });
    var i: usize = 0;
    while (i < 8) : (i += 1)
        appendToDir(io, dir, 220, if (i % 2 == 0) "info" else "error", "updater", try a.print("line {d}\nsecond part {d}", .{ i, i }));
    const active = try std.fs.path.join(a, &.{ dir, file_name });
    try std.testing.expect(fs.exists(io, active));
    try std.testing.expect(fs.exists(io, try rotatedPath(a, active, 1)));
    const content = try Io.Dir.cwd().readFileAlloc(io, active, a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, content, "second part") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, content, '\r') == null);
    appendToDir(io, dir, 10_000, "warn", "ipc", "pipe timeout");
    const recent = try readRecentFromDir(a, io, dir, 10, true);
    try std.testing.expect(std.mem.indexOf(u8, recent, "[WARN] [ipc] pipe timeout") != null);
    try std.testing.expect(std.mem.indexOf(u8, recent, "[INFO]") == null);
    const one = try readRecentFromDir(a, io, dir, 1, false);
    try std.testing.expect(std.mem.indexOfScalar(u8, one, '\n') == null);
}
