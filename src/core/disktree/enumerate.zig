//! Reads one directory for the scanner: each entry's name, kind, size
//! (apparent or on disk), category and mtime. Symlinks and reparse points
//! are skipped; hidden entries too unless asked for. Windows enumerates
//! with FindFirstFileExW (one call per entry batch); Linux uses statx.
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const w32 = @import("../../platform/win32/fs.zig");
const disk = @import("../../platform/win32/diskio.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const is_windows = builtin.os.tag == .windows;
const linux = std.os.linux;

pub const Entry = struct {
    name: []const u8,
    is_dir: bool,
    size: u64,
    category: types.Category,
    modified_secs: u64,
};

pub const Options = struct { include_hidden: bool, apparent_size: bool };

/// Appends the entries of `dir_path` to `out` (names allocated in `names`).
/// Returns how many entries could not be read.
pub fn readDir(gpa: Allocator, io: Io, names: Allocator, dir_path: []const u8, opts: Options, cancel: *const std.atomic.Value(bool), out: *std.ArrayList(Entry)) u64 {
    if (is_windows) return readWindows(gpa, names, dir_path, opts, cancel, out);
    return readPosix(io, names, dir_path, opts, cancel, out);
}

fn secs(ns: i96) u64 {
    const s = @divFloor(ns, std.time.ns_per_s);
    return if (s < 0) 0 else @intCast(s);
}

fn readPosix(io: Io, names: Allocator, dir_path: []const u8, opts: Options, cancel: *const std.atomic.Value(bool), out: *std.ArrayList(Entry)) u64 {
    var errors: u64 = 0;
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true, .follow_symlinks = false }) catch return 1;
    defer dir.close(io);
    var it = dir.iterate();
    var n: u32 = 0;
    while (true) {
        const e = (it.next(io) catch {
            errors += 1;
            break;
        }) orelse break;
        n +%= 1;
        if (n & 63 == 0 and cancel.load(.monotonic)) break;
        if (e.kind == .sym_link) continue;
        if (!opts.include_hidden and e.name.len > 0 and e.name[0] == '.') continue;
        const name = names.dupe(u8, e.name) catch {
            errors += 1;
            continue;
        };
        var size: u64 = 0;
        var mtime: u64 = 0;
        var is_dir = e.kind == .directory;
        if (builtin.os.tag == .linux) {
            var buf: [std.fs.max_name_bytes + 1]u8 = undefined;
            if (e.name.len >= buf.len) {
                errors += 1;
                continue;
            }
            @memcpy(buf[0..e.name.len], e.name);
            buf[e.name.len] = 0;
            var sx: linux.Statx = undefined;
            const rc = linux.statx(dir.handle, @ptrCast(&buf), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .SIZE = true, .BLOCKS = true, .MTIME = true }, &sx);
            if (linux.errno(rc) != .SUCCESS) {
                errors += 1;
                continue;
            }
            const fmt = sx.mode & linux.S.IFMT;
            if (fmt == linux.S.IFLNK) continue;
            is_dir = fmt == linux.S.IFDIR;
            mtime = if (sx.mtime.sec < 0) 0 else @intCast(sx.mtime.sec);
            size = if (opts.apparent_size) sx.size else sx.blocks *| 512;
        } else {
            const st = dir.statFile(io, e.name, .{ .follow_symlinks = false }) catch {
                errors += 1;
                continue;
            };
            if (st.kind == .sym_link) continue;
            is_dir = st.kind == .directory;
            mtime = secs(st.mtime.nanoseconds);
            size = if (opts.apparent_size) st.size else (st.size + 4095) / 4096 * 4096;
        }
        out.append(names, .{
            .name = name,
            .is_dir = is_dir,
            .size = if (is_dir) 0 else size,
            .category = if (is_dir) .folder else types.Category.ofName(e.name),
            .modified_secs = mtime,
        }) catch {
            errors += 1;
        };
    }
    return errors;
}

fn readWindows(gpa: Allocator, names: Allocator, dir_path: []const u8, opts: Options, cancel: *const std.atomic.Value(bool), out: *std.ArrayList(Entry)) u64 {
    if (!is_windows) unreachable;
    var errors: u64 = 0;
    const pattern = std.fmt.allocPrint(gpa, "{s}\\*", .{std.mem.trimEnd(u8, dir_path, "\\/")}) catch return 1;
    defer gpa.free(pattern);
    const wide = w32.widePath(gpa, pattern) catch return 1;
    defer gpa.free(wide);
    var data: w32.WIN32_FIND_DATAW = undefined;
    const raw = w32.FindFirstFileExW(wide, w32.FindExInfoBasic, &data, w32.FindExSearchNameMatch, null, w32.FIND_FIRST_EX_LARGE_FETCH);
    if (raw == w32.INVALID_HANDLE) return 1;
    const h: w32.HANDLE = @ptrFromInt(raw);
    defer _ = w32.FindClose(h);
    var n: u32 = 0;
    while (true) {
        n +%= 1;
        if (n & 63 == 0 and cancel.load(.monotonic)) break;
        const len = std.mem.indexOfScalar(u16, &data.cFileName, 0) orelse data.cFileName.len;
        const wname = data.cFileName[0..len];
        const skip_dots = (len == 1 and wname[0] == '.') or (len == 2 and wname[0] == '.' and wname[1] == '.');
        const attrs = data.dwFileAttributes;
        const hidden = attrs & w32.FILE_ATTRIBUTE_HIDDEN != 0 or (len > 0 and wname[0] == '.');
        if (!skip_dots and attrs & w32.FILE_ATTRIBUTE_REPARSE_POINT == 0 and (opts.include_hidden or !hidden)) {
            if (std.unicode.wtf16LeToWtf8Alloc(names, wname)) |name| {
                const is_dir = attrs & w32.FILE_ATTRIBUTE_DIRECTORY != 0;
                const len64 = (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow;
                const size = if (is_dir) 0 else if (opts.apparent_size) len64 else onDiskSize(gpa, dir_path, name, attrs, len64);
                out.append(names, .{
                    .name = name,
                    .is_dir = is_dir,
                    .size = size,
                    .category = if (is_dir) .folder else types.Category.ofName(name),
                    .modified_secs = @intCast(@max(0, @divFloor(w32.filetimeToUnixMs(data.ftLastWriteTime), 1000))),
                }) catch {
            errors += 1;
        };
            } else |_| errors += 1;
        }
        if (w32.FindNextFileW(h, &data) == 0) break;
    }
    return errors;
}

/// On-disk size of a file: 0 for cloud placeholders and empty files, the
/// compressed size for sparse/compressed ones, else rounded up to 4 KiB.
fn onDiskSize(gpa: Allocator, dir_path: []const u8, name: []const u8, attrs: u32, len: u64) u64 {
    if (attrs & (disk.FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS | disk.FILE_ATTRIBUTE_RECALL_ON_OPEN) != 0) return 0;
    if (len == 0) return 0;
    if (attrs & (disk.FILE_ATTRIBUTE_SPARSE_FILE | disk.FILE_ATTRIBUTE_COMPRESSED) != 0) {
        if (std.fmt.allocPrint(gpa, "{s}\\{s}", .{ std.mem.trimEnd(u8, dir_path, "\\/"), name })) |full| {
            defer gpa.free(full);
            if (w32.widePath(gpa, full)) |w| {
                defer gpa.free(w);
                if (disk.compressedSize(w)) |sz| return sz;
            } else |_| {}
        } else |_| {}
    }
    return (len + 4095) / 4096 * 4096;
}
