//! Shell icons and thumbnails (VeloFiles' icons.rs), as RGBA instead of
//! PNG data URIs. One process-wide cache: `__dir__`, `__file__`,
//! `ext:<ext>`, and `file:<path>` for types whose icon is per file (exe,
//! ico, lnk, url, cur, scr, appref-ms; at most 256, then all dropped).
//! UNC and WSL paths never open the file (attribute-only lookup).
const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const tasks = @import("tasks.zig");
const com = @import("../../platform/win32/com.zig");
const api = @import("../../platform/win32/shell_api.zig");
const gdi = @import("../../platform/win32/gdi_image.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const is_windows = builtin.os.tag == .windows;
const gpa = std.heap.page_allocator;

pub const max_per_file = 256;

var mutex: Io.Mutex = .init;
/// Keys and pixels in `gpa`; null caches "no icon".
var cache: std.StringHashMapUnmanaged(?types.Image) = .empty;

const per_file_exts = [_][]const u8{ "exe", "ico", "lnk", "url", "cur", "scr", "appref-ms" };

pub fn isPerFile(is_dir: bool, ext_lower: []const u8) bool {
    if (is_dir) return false;
    for (per_file_exts) |e| if (std.mem.eql(u8, e, ext_lower)) return true;
    return false;
}

/// The cache key of a request, in `a`.
pub fn cacheKey(a: Allocator, path: []const u8, is_dir: bool, ext_lower: []const u8) ![]const u8 {
    if (is_dir) return "__dir__";
    if (isPerFile(false, ext_lower)) return a.print("file:{s}", .{path});
    if (ext_lower.len == 0) return "__file__";
    return a.print("ext:{s}", .{ext_lower});
}

pub fn isUncOrWsl(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "\\\\") or std.mem.startsWith(u8, path, "//");
}

/// The icon of a file or folder (copied into `a`), or null.
/// Elsewhere than Windows: always null.
pub fn systemIcon(a: Allocator, io: Io, path: []const u8, is_dir: bool, extension: []const u8) !?types.Image {
    var ext_buf: [64]u8 = undefined;
    if (extension.len > ext_buf.len) return null;
    const ext = std.ascii.lowerString(&ext_buf, extension);
    const per_file = isPerFile(is_dir, ext);
    const key = try cacheKey(a, path, is_dir, ext);
    {
        tasks.lock(&mutex);
        defer tasks.unlock(&mutex);
        if (cache.get(key)) |hit| return try copyImage(a, hit);
    }
    if (!is_windows) return null;
    const img = query(io, path, is_dir, ext, per_file);
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    if (per_file and countPerFile() >= max_per_file) dropPerFile();
    const gop = try cache.getOrPut(gpa, key);
    if (gop.found_existing) {
        freeImage(img);
        return try copyImage(a, gop.value_ptr.*);
    }
    gop.key_ptr.* = gpa.dupe(u8, key) catch {
        _ = cache.remove(key);
        freeImage(img);
        return null;
    };
    gop.value_ptr.* = img;
    return try copyImage(a, img);
}

/// Icons for many requests; results echo each request's key (repeated
/// keys reuse the first answer). Results in `a`.
pub fn systemIconsBatch(a: Allocator, io: Io, requests: []const types.SystemIconRequest) ![]types.SystemIconResult {
    const out = try a.alloc(types.SystemIconResult, requests.len);
    var seen: std.StringHashMapUnmanaged(?types.Image) = .empty;
    if (is_windows) {
        const hr = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED | api.COINIT_DISABLE_OLE1DDE);
        defer if (hr == 0 or hr == 1) api.CoUninitialize();
        return batchInto(a, io, requests, out, &seen);
    }
    return batchInto(a, io, requests, out, &seen);
}

fn batchInto(a: Allocator, io: Io, requests: []const types.SystemIconRequest, out: []types.SystemIconResult, seen: *std.StringHashMapUnmanaged(?types.Image)) ![]types.SystemIconResult {
    for (requests, out) |r, *o| {
        const key = try a.dupe(u8, r.key);
        if (seen.get(r.key)) |icon| {
            o.* = .{ .key = key, .icon = icon };
            continue;
        }
        const icon = try systemIcon(a, io, r.path, r.is_dir, r.extension);
        try seen.put(a, key, icon);
        o.* = .{ .key = key, .icon = icon };
    }
    return out;
}

/// Drops the per-file icons (the per-type ones stay).
pub fn trim() void {
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    dropPerFile();
}

/// Fills the cache with the folder icon, the generic file icon and
/// common types, so the first listing draws at once.
pub fn prewarm(io: Io) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const common = [_][]const u8{ "", "txt", "pdf", "png", "jpg", "zip", "docx", "xlsx", "mp3", "mp4", "json", "html", "js", "ts", "md", "dll", "bat", "ps1" };
    _ = systemIcon(arena.allocator(), io, "folder", true, "") catch {};
    for (common) |ext| _ = systemIcon(arena.allocator(), io, "file", false, ext) catch {};
}

/// A shell thumbnail of `path` (at most `size` px, copied into `a`); with
/// `thumbnail_only` false, falls back to the icon. Null elsewhere.
pub fn thumbnail(a: Allocator, path: []const u8, size: u32, thumbnail_only: bool) !?types.Image {
    if (!is_windows) return null;
    const hr = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED | api.COINIT_DISABLE_OLE1DDE);
    defer if (hr == 0 or hr == 1) api.CoUninitialize();
    const w = try api.widePath(a, path);
    const img = gdi.thumbnail(gpa, w.ptr, size, thumbnail_only) orelse return null;
    defer gpa.free(img.rgba);
    return .{ .width = img.width, .height = img.height, .rgba = try a.dupe(u8, img.rgba) };
}

pub fn cachedCount() usize {
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    return cache.count();
}

fn countPerFile() usize {
    var n: usize = 0;
    var it = cache.keyIterator();
    while (it.next()) |k| {
        if (std.mem.startsWith(u8, k.*, "file:")) n += 1;
    }
    return n;
}

fn dropPerFile() void {
    while (true) {
        var it = cache.iterator();
        const victim = while (it.next()) |e| {
            if (std.mem.startsWith(u8, e.key_ptr.*, "file:")) break e;
        } else break;
        const k = victim.key_ptr.*;
        freeImage(victim.value_ptr.*);
        cache.removeByPtr(victim.key_ptr);
        gpa.free(k);
    }
}

fn freeImage(img: ?types.Image) void {
    if (img) |i| gpa.free(i.rgba);
}

fn copyImage(a: Allocator, img: ?types.Image) !?types.Image {
    const i = img orelse return null;
    return .{ .width = i.width, .height = i.height, .rgba = try a.dupe(u8, i.rgba) };
}

/// Inserts an entry directly (tests, and callers with their own pixels).
fn putForTest(key: []const u8, img: ?types.Image) !void {
    tasks.lock(&mutex);
    defer tasks.unlock(&mutex);
    if (std.mem.startsWith(u8, key, "file:") and countPerFile() >= max_per_file) dropPerFile();
    try cache.put(gpa, try gpa.dupe(u8, key), img);
}

fn query(io: Io, path: []const u8, is_dir: bool, ext: []const u8, per_file: bool) ?types.Image {
    if (!is_windows) return null;
    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
    const hr = com.CoInitializeEx(null, api.COINIT_APARTMENTTHREADED | api.COINIT_DISABLE_OLE1DDE);
    defer if (hr == 0 or hr == 1) api.CoUninitialize();
    var buf: [1024]u8 = undefined;
    var attrs: u32 = FILE_ATTRIBUTE_NORMAL;
    var flags: u32 = api.SHGFI_ICON | api.SHGFI_LARGEICON | api.SHGFI_USEFILEATTRIBUTES;
    const exists = blk: {
        _ = Io.Dir.cwd().statFile(io, path, .{}) catch break :blk false;
        break :blk true;
    };
    const q: []const u8 = if (per_file and !isUncOrWsl(path) and exists) blk: {
        attrs = 0;
        flags = api.SHGFI_ICON | api.SHGFI_LARGEICON;
        break :blk path;
    } else if (is_dir) blk: {
        attrs = FILE_ATTRIBUTE_DIRECTORY;
        break :blk "folder";
    } else if (ext.len > 0)
        std.fmt.bufPrint(&buf, "file.{s}", .{ext}) catch return null
    else
        "file";
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const w = api.widePath(arena.allocator(), q) catch return null;
    var sfi: api.SHFILEINFOW = .{};
    if (api.SHGetFileInfoW(w.ptr, attrs, &sfi, @sizeOf(api.SHFILEINFOW), flags) == 0) return null;
    const icon = sfi.hIcon orelse return null;
    defer _ = api.DestroyIcon(icon);
    const img = gdi.iconToRgba(gpa, icon) orelse return null;
    return .{ .width = img.width, .height = img.height, .rgba = img.rgba };
}

test "cache keys follow Rust" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("__dir__", try cacheKey(a, "C:\\x", true, "exe"));
    try std.testing.expectEqualStrings("file:C:\\a.exe", try cacheKey(a, "C:\\a.exe", false, "exe"));
    try std.testing.expectEqualStrings("file:C:\\a.appref-ms", try cacheKey(a, "C:\\a.appref-ms", false, "appref-ms"));
    try std.testing.expectEqualStrings("__file__", try cacheKey(a, "C:\\a", false, ""));
    try std.testing.expectEqualStrings("ext:txt", try cacheKey(a, "C:\\a.txt", false, "txt"));
    try std.testing.expect(isUncOrWsl("\\\\wsl.localhost\\Ubuntu"));
    try std.testing.expect(isUncOrWsl("//server/share"));
    try std.testing.expect(!isUncOrWsl("C:\\"));
}

test "per-file entries are capped and trimmed, per-type ones stay" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try gpa.dupe(u8, &.{ 1, 2, 3, 4 });
    try putForTest("ext:zzz-test", .{ .width = 1, .height = 1, .rgba = px });
    var i: usize = 0;
    while (i < max_per_file) : (i += 1) try putForTest(try a.print("file:/t/{d}", .{i}), null);
    try putForTest("file:/t/overflow", null);
    tasks.lock(&mutex);
    const per_file = countPerFile();
    tasks.unlock(&mutex);
    try std.testing.expectEqual(@as(usize, 1), per_file);
    const hit = (try systemIcon(a, std.testing.io, "/x.ZZZ-TEST", false, "ZZZ-TEST")).?;
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, hit.rgba);
    trim();
    try std.testing.expect((try systemIcon(a, std.testing.io, "/x.zzz-test", false, "zzz-test")) != null);
    const results = try systemIconsBatch(a, std.testing.io, &.{
        .{ .key = "k", .path = "/a.zzz-test", .is_dir = false, .extension = "zzz-test" },
        .{ .key = "k", .path = "/b", .is_dir = false, .extension = "" },
    });
    try std.testing.expect(results[1].icon != null);
    try std.testing.expect((try thumbnail(a, "/a", 64, true)) == null or is_windows);
}
