//! System icons (prefs.iconStyle == system, ui-screens.md §25): the shell's
//! icon of each file type (or of the file itself for .exe, .lnk, .ico…),
//! and shell thumbnails of pictures in large grids. Views ask with `get`;
//! what is missing is queued and fetched in one batch job after the frame
//! (`flush`), views draw the Lucide icon meanwhile. Pixels are kept here as
//! straight RGBA; views put them in myzig's image atlas (ui/files/sys_icon.zig).
const std = @import("std");
const os = @import("os.zig");
const Explorer = @import("explorer.zig").Explorer;
const Allocator = std.mem.Allocator;

pub const Image = struct {
    width: u32,
    height: u32,
    rgba: []u8,
    /// The atlas key of these pixels (stable while they live).
    key: u64,
};

const Entry = union(enum) {
    pending,
    none,
    ready: Image,
};

/// Per-file icons and thumbnails kept at most (the type icons stay).
pub const max_per_file = 512;
/// Thumbnail jobs at once.
const max_thumb_jobs = 3;

const IconTask = os.Task([]os.IconResult, Explorer);
const ThumbTask = os.Task(?os.Image, Explorer);

pub const Cache = struct {
    gpa: Allocator,
    map: std.StringHashMapUnmanaged(Entry) = .empty,
    queue: std.ArrayList(os.IconRequest) = .empty,
    queue_arena: std.heap.ArenaAllocator,
    thumbs: std.ArrayList(Thumb) = .empty,
    thumb_jobs: u32 = 0,
    per_file: usize = 0,
    /// Bumped when an image comes in (views redraw).
    version: u32 = 0,

    const Thumb = struct { key: []u8, path: []u8, size: u32 };

    pub fn init(gpa: Allocator) Cache {
        return .{ .gpa = gpa, .queue_arena = .init(gpa) };
    }

    pub fn deinit(c: *Cache) void {
        c.clearMap(true);
        c.map.deinit(c.gpa);
        c.queue.deinit(c.gpa);
        c.queue_arena.deinit();
        for (c.thumbs.items) |t| {
            c.gpa.free(t.key);
            c.gpa.free(t.path);
        }
        c.thumbs.deinit(c.gpa);
    }

    fn clearMap(c: *Cache, all: bool) void {
        var it = c.map.iterator();
        var drop: std.ArrayList([]const u8) = .empty;
        defer drop.deinit(c.gpa);
        while (it.next()) |kv| {
            if (!all and !isPerFileKey(kv.key_ptr.*)) continue;
            if (!all and kv.value_ptr.* == .pending) continue;
            drop.append(c.gpa, kv.key_ptr.*) catch continue;
        }
        for (drop.items) |k| {
            const kv = c.map.fetchRemove(k).?;
            if (kv.value == .ready) c.gpa.free(kv.value.ready.rgba);
            c.gpa.free(kv.key);
        }
        c.per_file = countPerFile(c);
    }

    fn countPerFile(c: *Cache) usize {
        var n: usize = 0;
        var it = c.map.keyIterator();
        while (it.next()) |k| {
            if (isPerFileKey(k.*)) n += 1;
        }
        return n;
    }

    /// Drops the per-file icons and thumbnails (memory trim when idle).
    pub fn trim(c: *Cache) void {
        c.clearMap(false);
        c.version +%= 1;
    }

    fn lookup(c: *Cache, key: []const u8) ?*Entry {
        return c.map.getPtr(key);
    }

    fn insertPending(c: *Cache, key: []const u8) bool {
        const owned = c.gpa.dupe(u8, key) catch return false;
        c.map.put(c.gpa, owned, .pending) catch {
            c.gpa.free(owned);
            return false;
        };
        if (isPerFileKey(owned)) c.per_file += 1;
        return true;
    }

    /// The icon of a file (null while loading or when the shell has none).
    pub fn icon(c: *Cache, path: []const u8, is_dir: bool, extension: []const u8) ?*const Image {
        var kb: [1100]u8 = undefined;
        const key = keyOf(&kb, path, is_dir, extension) orelse return null;
        if (c.lookup(key)) |e| return switch (e.*) {
            .ready => |*img| img,
            else => null,
        };
        if (c.per_file >= max_per_file) c.trim();
        if (!c.insertPending(key)) return null;
        const a = c.queue_arena.allocator();
        const req: os.IconRequest = .{
            .key = a.dupe(u8, key) catch return null,
            .path = a.dupe(u8, path) catch return null,
            .is_dir = is_dir,
            .extension = a.dupe(u8, extension) catch return null,
        };
        c.queue.append(c.gpa, req) catch {};
        return null;
    }

    /// A shell thumbnail of a picture, `size` px at most.
    pub fn thumbnail(c: *Cache, path: []const u8, size: u32) ?*const Image {
        var kb: [1100]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "thumb:{d}:{s}", .{ size, path }) catch return null;
        if (c.lookup(key)) |e| return switch (e.*) {
            .ready => |*img| img,
            else => null,
        };
        if (c.per_file >= max_per_file) c.trim();
        if (!c.insertPending(key)) return null;
        const k = c.gpa.dupe(u8, key) catch return null;
        const p = c.gpa.dupe(u8, path) catch {
            c.gpa.free(k);
            return null;
        };
        c.thumbs.append(c.gpa, .{ .key = k, .path = p, .size = size }) catch {
            c.gpa.free(k);
            c.gpa.free(p);
        };
        return null;
    }

    /// Whether the shell had nothing for a thumbnail (views stop asking).
    pub fn thumbnailFailed(c: *Cache, path: []const u8, size: u32) bool {
        var kb: [1100]u8 = undefined;
        const key = std.fmt.bufPrint(&kb, "thumb:{d}:{s}", .{ size, path }) catch return true;
        const e = c.lookup(key) orelse return false;
        return e.* == .none;
    }

    fn store(c: *Cache, key: []const u8, img: ?os.Image) void {
        const e = c.map.getPtr(key) orelse return;
        if (e.* == .ready) return;
        const im = img orelse {
            e.* = .none;
            return;
        };
        const n = @as(usize, im.width) * im.height * 4;
        if (im.width == 0 or im.height == 0 or im.rgba.len < n) {
            e.* = .none;
            return;
        }
        const rgba = c.gpa.dupe(u8, im.rgba[0..n]) catch {
            e.* = .none;
            return;
        };
        c.version +%= 1;
        var h = std.hash.Wyhash.init(0x51c0_1c0e);
        h.update(key);
        h.update(std.mem.asBytes(&c.version));
        e.* = .{ .ready = .{ .width = im.width, .height = im.height, .rgba = rgba, .key = h.final() | 1 } };
    }
};

fn isPerFileKey(k: []const u8) bool {
    return std.mem.startsWith(u8, k, "file:") or std.mem.startsWith(u8, k, "thumb:");
}

const per_file_exts = [_][]const u8{ "exe", "ico", "lnk", "url", "cur", "scr", "appref-ms" };

/// The cache key of a file's icon (core/shell's keys), in `buf`.
pub fn keyOf(buf: []u8, path: []const u8, is_dir: bool, extension: []const u8) ?[]const u8 {
    if (is_dir) return "__dir__";
    var eb: [64]u8 = undefined;
    if (extension.len > eb.len) return null;
    const ext = std.ascii.lowerString(&eb, extension);
    for (per_file_exts) |p| if (std.mem.eql(u8, p, ext)) return std.fmt.bufPrint(buf, "file:{s}", .{path}) catch null;
    if (ext.len == 0) return "__file__";
    return std.fmt.bufPrint(buf, "ext:{s}", .{ext}) catch null;
}

/// After a frame: fetches what the views asked for.
pub fn flush(ex: *Explorer) void {
    const c = &ex.icons;
    if (c.queue.items.len > 0) blk: {
        const t = IconTask.create(ex, iconWork, iconDone) catch break :blk;
        const a = t.a();
        const reqs = a.alloc(os.IconRequest, c.queue.items.len) catch {
            t.discard();
            break :blk;
        };
        for (c.queue.items, reqs) |r, *o| o.* = .{ .key = a.dupe(u8, r.key) catch "", .path = a.dupe(u8, r.path) catch "", .is_dir = r.is_dir, .extension = a.dupe(u8, r.extension) catch "" };
        t.requests = reqs;
        c.queue.clearRetainingCapacity();
        _ = c.queue_arena.reset(.retain_capacity);
        t.submit();
    }
    while (c.thumb_jobs < max_thumb_jobs and c.thumbs.items.len > 0) {
        const th = c.thumbs.orderedRemove(0);
        defer {
            c.gpa.free(th.key);
            c.gpa.free(th.path);
        }
        const t = ThumbTask.create(ex, thumbWork, thumbDone) catch return;
        t.path = t.a().dupe(u8, th.key) catch return t.discard();
        t.paths = t.a().dupe([]const u8, &.{t.a().dupe(u8, th.path) catch return t.discard()}) catch return t.discard();
        t.seq = th.size;
        c.thumb_jobs += 1;
        t.submit();
    }
}

fn iconWork(t: *IconTask) anyerror![]os.IconResult {
    const ex = t.ex;
    return ex.os.icons(ex.os.ctx, t.a(), ex.io, t.requests);
}

fn iconDone(t: *IconTask, r: anyerror![]os.IconResult) void {
    const ex = t.ex;
    const list = r catch {
        for (t.requests) |q| ex.icons.store(q.key, null);
        return;
    };
    for (list) |res| ex.icons.store(res.key, res.icon);
    // Requests the batch did not answer.
    for (t.requests) |q| if (ex.icons.map.getPtr(q.key)) |e| if (e.* == .pending) {
        e.* = .none;
    };
    ex.redraw();
}

fn thumbWork(t: *ThumbTask) anyerror!?os.Image {
    const ex = t.ex;
    return ex.os.thumbnail(ex.os.ctx, t.a(), t.paths[0], @intCast(t.seq));
}

fn thumbDone(t: *ThumbTask, r: anyerror!?os.Image) void {
    const ex = t.ex;
    ex.icons.thumb_jobs -= 1;
    ex.icons.store(t.path, r catch null);
    ex.redraw();
    flush(ex);
}

/// Fills the shell's icon cache with common types (a job, at start).
pub fn prewarm(ex: *Explorer) void {
    const P = os.Task(void, Explorer);
    const t = P.create(ex, struct {
        fn work(x: *P) anyerror!void {
            x.ex.os.prewarm(x.ex.os.ctx, x.ex.io);
        }
    }.work, struct {
        fn done(_: *P, _: anyerror!void) void {}
    }.done) catch return;
    t.submit();
}

/// Memory trim after the app has been in the background a while.
pub fn trimMemory(ex: *Explorer) void {
    ex.icons.trim();
    ex.os.trim(ex.os.ctx);
}

test "icon keys" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("__dir__", keyOf(&b, "C:\\x", true, "").?);
    try std.testing.expectEqualStrings("ext:txt", keyOf(&b, "a.TXT", false, "TXT").?);
    try std.testing.expectEqualStrings("file:C:\\a.exe", keyOf(&b, "C:\\a.exe", false, "exe").?);
    try std.testing.expectEqualStrings("__file__", keyOf(&b, "Makefile", false, "").?);
}
