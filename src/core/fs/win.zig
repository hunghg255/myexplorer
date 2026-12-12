//! Windows-only helpers of core/fs (callers check `builtin.os.tag`):
//! environment, Known Folders, FindFirstFileExW enumeration with
//! attributes, attribute queries.
const std = @import("std");
const w = @import("../../platform/win32/fs.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// An environment variable, owned by `gpa`; null when unset or empty.
pub fn getEnv(gpa: Allocator, name: []const u8) ?[]u8 {
    var name_w: [128]u16 = undefined;
    const n = std.unicode.wtf8ToWtf16Le(name_w[0 .. name_w.len - 1], name) catch return null;
    name_w[n] = 0;
    var buf: [32768]u16 = undefined;
    const len = w.GetEnvironmentVariableW(name_w[0..n :0], &buf, buf.len);
    if (len == 0 or len >= buf.len) return null;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, buf[0..len]) catch null;
}

/// The Known Folder path of a quick-access id, owned by `gpa`.
pub fn knownFolder(gpa: Allocator, id: types.QuickAccessId) ?[]u8 {
    const guid = switch (id) {
        .home => &w.FOLDERID_Profile,
        .desktop => &w.FOLDERID_Desktop,
        .downloads => &w.FOLDERID_Downloads,
        .documents => &w.FOLDERID_Documents,
        .pictures => &w.FOLDERID_Pictures,
        .music => &w.FOLDERID_Music,
        .videos => &w.FOLDERID_Videos,
    };
    var out: ?[*:0]u16 = null;
    const hr = w.SHGetKnownFolderPath(guid, 0, null, &out);
    defer w.CoTaskMemFree(@ptrCast(out));
    if (hr < 0) return null;
    const p = out orelse return null;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, std.mem.span(p)) catch null;
}

pub const Attrs = struct {
    attributes: u32,
    size: u64,
    created_ms: i64,
    modified_ms: i64,

    pub fn isDir(a: Attrs) bool {
        return a.attributes & w.FILE_ATTRIBUTE_DIRECTORY != 0;
    }
};

/// GetFileAttributesExW of `path` (no symlink following); null when missing.
pub fn attrs(gpa: Allocator, path: []const u8) ?Attrs {
    const wide = w.widePath(gpa, path) catch return null;
    defer gpa.free(wide);
    var data: w.WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (w.GetFileAttributesExW(wide, w.GetFileExInfoStandard, &data) == 0) return null;
    return .{
        .attributes = data.dwFileAttributes,
        .size = (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow,
        .created_ms = w.filetimeToUnixMs(data.ftCreationTime),
        .modified_ms = w.filetimeToUnixMs(data.ftLastWriteTime),
    };
}

/// Clears FILE_ATTRIBUTE_READONLY on `path` if set.
pub fn clearReadonly(gpa: Allocator, path: []const u8) void {
    const wide = w.widePath(gpa, path) catch return;
    defer gpa.free(wide);
    const a = w.GetFileAttributesW(wide);
    if (a == w.INVALID_FILE_ATTRIBUTES or a & w.FILE_ATTRIBUTE_READONLY == 0) return;
    _ = w.SetFileAttributesW(wide, a & ~w.FILE_ATTRIBUTE_READONLY);
}

/// Sets `attributes` on `path` (tests mark files hidden/system with it).
pub fn setAttributes(gpa: Allocator, path: []const u8, attributes: u32) bool {
    const wide = w.widePath(gpa, path) catch return false;
    defer gpa.free(wide);
    return w.SetFileAttributesW(wide, attributes) != 0;
}

pub const Found = struct { name: []u8, info: Attrs };

/// FindFirstFileExW / FindNextFileW over a folder's entries ("." and ".." skipped).
pub const Finder = struct {
    handle: w.HANDLE,
    data: w.WIN32_FIND_DATAW,
    pending: bool,

    pub const OpenError = error{ FileNotFound, AccessDenied, NotDir, Unexpected, OutOfMemory, InvalidWtf8 };

    pub fn open(gpa: Allocator, dir: []const u8) OpenError!Finder {
        const trimmed = std.mem.trimEnd(u8, dir, "\\/");
        const pattern = try std.mem.concat(gpa, u8, &.{ trimmed, "\\*" });
        defer gpa.free(pattern);
        const wide = try w.widePath(gpa, pattern);
        defer gpa.free(wide);
        var f: Finder = .{ .handle = undefined, .data = undefined, .pending = true };
        const h = w.FindFirstFileExW(wide, w.FindExInfoBasic, &f.data, w.FindExSearchNameMatch, null, w.FIND_FIRST_EX_LARGE_FETCH);
        if (h == w.INVALID_HANDLE or h == 0) return switch (w.GetLastError()) {
            w.ERROR_FILE_NOT_FOUND, w.ERROR_PATH_NOT_FOUND => error.FileNotFound,
            w.ERROR_ACCESS_DENIED => error.AccessDenied,
            w.ERROR_DIRECTORY => error.NotDir,
            else => error.Unexpected,
        };
        f.handle = @ptrFromInt(h);
        return f;
    }

    pub fn close(f: *Finder) void {
        _ = w.FindClose(f.handle);
    }

    /// The next entry, its name allocated in `arena`.
    pub fn next(f: *Finder, arena: Allocator) !?Found {
        while (true) {
            if (!f.pending) {
                if (w.FindNextFileW(f.handle, &f.data) == 0) return null;
            }
            f.pending = false;
            const name_w = std.mem.sliceTo(&f.data.cFileName, 0);
            if (isDots(name_w)) continue;
            return .{
                .name = try std.unicode.wtf16LeToWtf8Alloc(arena, name_w),
                .info = .{
                    .attributes = f.data.dwFileAttributes,
                    .size = (@as(u64, f.data.nFileSizeHigh) << 32) | f.data.nFileSizeLow,
                    .created_ms = w.filetimeToUnixMs(f.data.ftCreationTime),
                    .modified_ms = w.filetimeToUnixMs(f.data.ftLastWriteTime),
                },
            };
        }
    }

    fn isDots(name: []const u16) bool {
        return (name.len == 1 and name[0] == '.') or (name.len == 2 and name[0] == '.' and name[1] == '.');
    }
};
