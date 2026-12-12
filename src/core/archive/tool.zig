//! The system's archive tools, for what the native readers cannot do: RAR,
//! exotic methods, and writing 7z / tar.xz. On Windows that is an installed
//! 7-Zip (`7z.exe`, preferred, as VeloFiles did) or the bundled bsdtar
//! (`%SystemRoot%\System32\tar.exe`, libarchive). Elsewhere every call
//! returns error.Unsupported. Children run hidden, are polled every 100 ms
//! for cancel (then killed), and report progress from their output.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("../fs/fs.zig");
const progress_mod = @import("progress.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Progress = progress_mod.Progress;
const is_windows = builtin.os.tag == .windows;

pub const Tool = enum { sevenzip, bsdtar };

/// The path of `tool` (owned by `gpa`), or null when it is not installed.
pub fn find(gpa: Allocator, io: Io, tool: Tool) ?[]u8 {
    if (!is_windows) return null;
    return switch (tool) {
        .bsdtar => blk: {
            const root = fs.getEnv(gpa, "SystemRoot") orelse gpa.dupe(u8, "C:\\Windows") catch return null;
            defer gpa.free(root);
            const p = std.mem.concat(gpa, u8, &.{ root, "\\System32\\tar.exe" }) catch return null;
            if (fs.exists(io, p)) break :blk p;
            gpa.free(p);
            break :blk null;
        },
        .sevenzip => find7z(gpa, io),
    };
}

fn find7z(gpa: Allocator, io: Io) ?[]u8 {
    for ([_][]const u8{ "ProgramFiles", "ProgramFiles(x86)", "ProgramW6432" }) |env| {
        const base = fs.getEnv(gpa, env) orelse continue;
        defer gpa.free(base);
        const p = std.mem.concat(gpa, u8, &.{ base, "\\7-Zip\\7z.exe" }) catch continue;
        if (fs.exists(io, p)) return p;
        gpa.free(p);
    }
    for ([_][]const u8{ "C:\\Program Files\\7-Zip\\7z.exe", "C:\\Program Files (x86)\\7-Zip\\7z.exe" }) |p| {
        if (fs.exists(io, p)) return gpa.dupe(u8, p) catch null;
    }
    const path_var = fs.getEnv(gpa, "PATH") orelse return null;
    defer gpa.free(path_var);
    var it = std.mem.tokenizeScalar(u8, path_var, ';');
    while (it.next()) |dir| {
        const p = fs.joinPath(gpa, std.mem.trim(u8, dir, "\" "), "7z.exe") catch continue;
        if (fs.exists(io, p)) return p;
        gpa.free(p);
    }
    return null;
}

pub const Result = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(r: Result, gpa: Allocator) void {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
};

/// How output lines move a progress.
pub const Watch = enum {
    none,
    /// bsdtar -v: one "x name" line per entry on stderr.
    bsdtar_lines,
    /// 7z -bsp1: "NN%" on stdout, scaled to total_bytes.
    sevenzip_percent,
};

/// Runs `argv` to its end (or kills it once `progress` is cancelled:
/// error.Cancelled). Output past `limit` bytes fails with error.StreamTooLong.
pub fn run(gpa: Allocator, io: Io, argv: []const []const u8, progress: ?*Progress, watch: Watch, limit: usize) !Result {
    if (!std.process.can_spawn) return error.Unsupported;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);
    var mr_buf: Io.File.MultiReader.Buffer(2) = undefined;
    var mr: Io.File.MultiReader = undefined;
    mr.init(gpa, io, mr_buf.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer mr.deinit();
    var seen: [2]usize = .{ 0, 0 };
    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };
    while (true) {
        if (progress) |p| if (p.cancelled()) return error.Cancelled;
        mr.fill(4096, timeout) catch |e| switch (e) {
            error.Timeout => continue,
            error.EndOfStream => break,
            else => |x| return x,
        };
        for (0..2) |i| {
            const buffered = mr.reader(i).buffered();
            if (buffered.len > limit) return error.StreamTooLong;
            if (progress) |p| observe(p, watch, i, buffered[seen[i]..]);
            seen[i] = buffered.len;
        }
    }
    try mr.checkAnyError();
    const term = try child.wait(io);
    const out = try mr.toOwnedSlice(0);
    errdefer gpa.free(out);
    const err = try mr.toOwnedSlice(1);
    return .{ .ok = term.success(), .stdout = out, .stderr = err };
}

fn observe(p: *Progress, watch: Watch, which: usize, fresh: []const u8) void {
    switch (watch) {
        .none => {},
        .bsdtar_lines => if (which == 1) {
            var it = std.mem.splitScalar(u8, fresh, '\n');
            while (it.next()) |line| {
                const l = std.mem.trimEnd(u8, line, "\r");
                if (l.len > 2 and (l[0] == 'x' or l[0] == 'a') and l[1] == ' ') {
                    p.addItems(1);
                    p.setName(l[2..]);
                }
            }
        },
        .sevenzip_percent => if (which == 0) {
            const pct_at = std.mem.findScalarLast(u8, fresh, '%') orelse return;
            const head = std.mem.trimEnd(u8, fresh[0..pct_at], " ");
            var start = head.len;
            while (start > 0 and std.ascii.isDigit(head[start - 1])) start -= 1;
            const pct = std.fmt.parseInt(u64, head[start..], 10) catch return;
            const total = p.total_bytes.load(.monotonic);
            p.processed_bytes.store(total * @min(pct, 100) / 100, .monotonic);
        },
    }
}

/// One entry of a tool listing.
pub const Listed = struct { path: []const u8, is_dir: bool, size: u64 };

/// Parses `bsdtar -tv` output (mode links owner group size month day
/// time-or-year name) into `arena`.
pub fn parseBsdtarList(arena: Allocator, text: []const u8) ![]Listed {
    var out: std.ArrayList(Listed) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        var pos: usize = 0;
        var fields: [8][]const u8 = undefined;
        var n: usize = 0;
        while (n < 8) : (n += 1) {
            while (pos < line.len and line[pos] == ' ') pos += 1;
            const start = pos;
            while (pos < line.len and line[pos] != ' ') pos += 1;
            if (start == pos) break;
            fields[n] = line[start..pos];
        }
        if (n < 8 or pos >= line.len) continue;
        var name = line[pos + 1 ..];
        if (std.mem.indexOf(u8, name, " -> ")) |i| name = name[0..i];
        if (std.mem.indexOf(u8, name, " link to ")) |i| name = name[0..i];
        const size = std.fmt.parseInt(u64, fields[4], 10) catch 0;
        const is_dir = fields[0][0] == 'd' or std.mem.endsWith(u8, name, "/");
        try out.append(arena, .{ .path = try arena.dupe(u8, name), .is_dir = is_dir, .size = if (is_dir) 0 else size });
    }
    return out.items;
}

/// Parses `7z l -slt` output (blocks of `Key = Value` lines) into `arena`.
pub fn parseSevenZipList(arena: Allocator, text: []const u8) ![]Listed {
    var out: std.ArrayList(Listed) = .empty;
    const body = if (std.mem.indexOf(u8, text, "\n----------")) |i| text[i + 11 ..] else return out.items;
    var cur: ?Listed = null;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) {
            if (cur) |c| try out.append(arena, c);
            cur = null;
            continue;
        }
        const eq = std.mem.indexOf(u8, line, " = ") orelse continue;
        const key = line[0..eq];
        const val = line[eq + 3 ..];
        if (std.mem.eql(u8, key, "Path")) {
            if (cur) |c| try out.append(arena, c);
            cur = .{ .path = try arena.dupe(u8, val), .is_dir = false, .size = 0 };
        } else if (cur) |*c| {
            if (std.mem.eql(u8, key, "Size")) c.size = std.fmt.parseInt(u64, val, 10) catch 0;
            if (std.mem.eql(u8, key, "Folder") and std.mem.eql(u8, val, "+")) c.is_dir = true;
            if (std.mem.eql(u8, key, "Attributes") and val.len > 0 and val[0] == 'D') c.is_dir = true;
        }
    }
    if (cur) |c| try out.append(arena, c);
    return out.items;
}

/// True when a tool's stderr points at a password problem.
pub fn mentionsPassword(stderr: []const u8) bool {
    return std.ascii.findIgnoreCase(stderr, "password") != null or
        std.ascii.findIgnoreCase(stderr, "passphrase") != null or
        std.ascii.findIgnoreCase(stderr, "encrypted") != null;
}

test "bsdtar listing lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text =
        "drwxr-xr-x  0 0      0           0 Jan 01  2020 dir/\r\n" ++
        "-rw-r--r--  0 user   group    1234 Mar  5 12:30 dir/a file.txt\r\n" ++
        "lrwxr-xr-x  0 0      0           0 Mar  5 12:30 link -> target\n" ++
        "garbage\n";
    const got = try parseBsdtarList(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expect(got[0].is_dir);
    try std.testing.expectEqualStrings("dir/a file.txt", got[1].path);
    try std.testing.expectEqual(@as(u64, 1234), got[1].size);
    try std.testing.expectEqualStrings("link", got[2].path);
}

test "7z technical listing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "7-Zip 23.01\r\n\r\n--\r\nPath = a.rar\r\nType = Rar5\r\n\r\n----------\r\nPath = docs\r\nFolder = +\r\nSize = 0\r\n\r\nPath = docs\\readme.md\r\nFolder = -\r\nSize = 42\r\nAttributes = A\r\n\r\n";
    const got = try parseSevenZipList(arena.allocator(), text);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expect(got[0].is_dir);
    try std.testing.expectEqualStrings("docs\\readme.md", got[1].path);
    try std.testing.expectEqual(@as(u64, 42), got[1].size);
    try std.testing.expect(mentionsPassword("ERROR: Wrong password : x"));
}

test "tools are Windows-only; the runner works where processes spawn" {
    const gpa = std.testing.allocator;
    if (!is_windows) try std.testing.expect(find(gpa, std.testing.io, .bsdtar) == null);
    if (is_windows or !std.process.can_spawn) return error.SkipZigTest;
    const r = run(gpa, std.testing.io, &.{ "/bin/sh", "-c", "echo out; echo 'x a/b.txt' >&2" }, null, .none, 1 << 20) catch return error.SkipZigTest;
    defer r.deinit(gpa);
    try std.testing.expect(r.ok);
    try std.testing.expectEqualStrings("out\n", r.stdout);
    var p: Progress = .init(std.testing.io);
    observe(&p, .bsdtar_lines, 1, r.stderr);
    try std.testing.expectEqual(@as(u64, 1), p.processed_items.load(.monotonic));
}
