//! A fake OS shell for tests (os.zig): a Recycle Bin in a temp folder,
//! fixed drives, a context menu with icons and submenus, icons as small
//! solid squares, an in-memory clipboard, and a record of what was launched.
//! Everything answers at once, on the calling thread.
const std = @import("std");
const os = @import("os.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Strings = []const []const u8;

pub const Fake = struct {
    gpa: Allocator,
    io: Io,
    /// Where trashed items go (created on demand).
    trash_dir: []u8,
    /// Trashed path -> original path.
    originals: std.StringHashMapUnmanaged([]u8) = .empty,
    next_job: u32 = 1,
    /// Recycle jobs end with this error when set (e.g. "RECYCLE_TOO_LARGE:1024").
    trash_error: ?[]const u8 = null,
    jobs: std.AutoHashMapUnmanaged(u32, os.TrashProgress) = .empty,
    clip: std.ArrayList([]u8) = .empty,
    clip_cut: bool = false,
    clip_writes: u32 = 0,
    launched: std.ArrayList(u8) = .empty,
    last_launch: ?os.Launch = null,
    invoked: u32 = 0,
    released: u32 = 0,
    native_calls: u32 = 0,
    icon_requests: u32 = 0,
    drags: u32 = 0,
    shortcut_target: ?[]const u8 = null,
    selection: Strings = &.{},
    /// The menu rows of every query.
    menu: []const os.MenuItem = &default_menu,

    const px = [_]u8{ 0x20, 0x80, 0xe0, 0xff, 0x20, 0x80, 0xe0, 0xff, 0x20, 0x80, 0xe0, 0xff, 0x20, 0x80, 0xe0, 0xff };
    pub const default_menu = [_]os.MenuItem{
        .{ .key = "verb:open", .id = 1, .label = "Open", .shortcut = "Enter", .enabled = true, .icon = .{ .width = 2, .height = 2, .rgba = &px } },
        .{ .separator = true },
        .{ .key = "label:Send to", .label = "Send to", .enabled = true, .children = &.{
            .{ .key = "verb:mail", .id = 3, .label = "Mail recipient", .enabled = true },
        } },
        .{ .key = "verb:scan", .id = 4, .label = "Scan with Defender", .enabled = true },
        .{ .key = "pkg:code", .id = 0x10000, .label = "Open with Code", .enabled = true, .source = .packaged },
    };

    pub fn init(gpa: Allocator, io: Io, trash_dir: []const u8) !Fake {
        return .{ .gpa = gpa, .io = io, .trash_dir = try gpa.dupe(u8, trash_dir) };
    }

    pub fn deinit(f: *Fake) void {
        var it = f.originals.iterator();
        while (it.next()) |kv| {
            f.gpa.free(kv.key_ptr.*);
            f.gpa.free(kv.value_ptr.*);
        }
        f.originals.deinit(f.gpa);
        var jt = f.jobs.valueIterator();
        while (jt.next()) |p| if (p.@"error") |e| f.gpa.free(e);
        f.jobs.deinit(f.gpa);
        for (f.clip.items) |p| f.gpa.free(p);
        f.clip.deinit(f.gpa);
        f.launched.deinit(f.gpa);
        f.gpa.free(f.trash_dir);
    }

    pub fn iface(f: *Fake) os.Os {
        var o = os.Os.none;
        o.ctx = f;
        o.startTrash = startTrash;
        o.pollTrash = pollTrash;
        o.releaseTrash = releaseTrash;
        o.listTrash = listTrash;
        o.restoreTrash = restoreTrash;
        o.deleteTrash = deleteTrash;
        o.emptyTrash = emptyTrash;
        o.drives = drives;
        o.cloudDrives = cloud;
        o.wslDistros = wsl;
        o.icons = icons;
        o.queryMenu = queryMenu;
        o.invokeMenu = invokeMenu;
        o.releaseMenu = releaseMenu;
        o.showNativeMenu = showNative;
        o.launch = launch;
        o.resolveShortcut = resolveShortcut;
        o.externalDrag = externalDrag;
        o.writeClipboard = writeClipboard;
        o.readClipboard = readClipboard;
        o.captureSelection = captureSelection;
        return o;
    }

    fn of(ctx: ?*anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn join(a: Allocator, dir: []const u8, name: []const u8) ![]u8 {
        return std.fs.path.join(a, &.{ dir, name });
    }

    fn startTrash(ctx: ?*anyopaque, io: Io, paths: Strings) anyerror!u32 {
        const f = of(ctx);
        const id = f.next_job;
        f.next_job += 1;
        var p: os.TrashProgress = .{ .job_id = id, .state = .done, .total_items = @intCast(paths.len), .processed_items = 0, .total_bytes = 0, .processed_bytes = 0, .current_name = "", .@"error" = null };
        if (f.trash_error) |e| {
            p.state = .@"error";
            p.@"error" = try f.gpa.dupe(u8, e);
        } else {
            try Io.Dir.cwd().createDirPath(io, f.trash_dir);
            for (paths) |src| {
                const dst = try join(f.gpa, f.trash_dir, std.fs.path.basename(src));
                Io.Dir.rename(.cwd(), src, .cwd(), dst, io) catch {
                    f.gpa.free(dst);
                    continue;
                };
                try f.originals.put(f.gpa, dst, try f.gpa.dupe(u8, src));
                p.processed_items += 1;
            }
        }
        try f.jobs.put(f.gpa, id, p);
        return id;
    }

    fn pollTrash(ctx: ?*anyopaque, arena: Allocator, id: u32) anyerror!?os.TrashProgress {
        const p = of(ctx).jobs.get(id) orelse return null;
        var out = p;
        if (p.@"error") |e| out.@"error" = try arena.dupe(u8, e);
        return out;
    }

    fn releaseTrash(ctx: ?*anyopaque, id: u32) void {
        const f = of(ctx);
        if (f.jobs.fetchRemove(id)) |kv| if (kv.value.@"error") |e| f.gpa.free(e);
    }

    fn listTrash(ctx: ?*anyopaque, a: Allocator, io: Io) anyerror![]os.TrashItem {
        const f = of(ctx);
        var out: std.ArrayList(os.TrashItem) = .empty;
        var it = f.originals.iterator();
        var n: i64 = 0;
        while (it.next()) |kv| : (n += 1) {
            const st = Io.Dir.cwd().statFile(io, kv.key_ptr.*, .{}) catch continue;
            const orig = kv.value_ptr.*;
            try out.append(a, .{
                .id = try a.dupe(u8, kv.key_ptr.*),
                .name = try a.dupe(u8, std.fs.path.basename(orig)),
                .original_path = try a.dupe(u8, orig),
                .original_dir = try a.dupe(u8, std.fs.path.dirname(orig) orelse ""),
                .is_dir = st.kind == .directory,
                .size = st.size,
                .deleted_ms = 1_000_000 + n,
            });
        }
        return out.items;
    }

    fn restoreTrash(ctx: ?*anyopaque, _: Allocator, io: Io, ids: Strings) anyerror!os.R(u32) {
        const f = of(ctx);
        var n: u32 = 0;
        for (ids) |id| {
            const kv = f.originals.fetchRemove(id) orelse continue;
            defer {
                f.gpa.free(kv.key);
                f.gpa.free(kv.value);
            }
            Io.Dir.rename(.cwd(), kv.key, .cwd(), kv.value, io) catch continue;
            n += 1;
        }
        return .{ .ok = n };
    }

    fn deleteTrash(ctx: ?*anyopaque, _: Allocator, io: Io, ids: Strings) anyerror!os.R(u32) {
        const f = of(ctx);
        var n: u32 = 0;
        for (ids) |id| {
            const kv = f.originals.fetchRemove(id) orelse continue;
            defer {
                f.gpa.free(kv.key);
                f.gpa.free(kv.value);
            }
            Io.Dir.cwd().deleteTree(io, kv.key) catch continue;
            n += 1;
        }
        return .{ .ok = n };
    }

    fn emptyTrash(ctx: ?*anyopaque, a: Allocator, io: Io) anyerror!os.R(void) {
        const f = of(ctx);
        var keys: std.ArrayList([]const u8) = .empty;
        var it = f.originals.keyIterator();
        while (it.next()) |k| try keys.append(a, try a.dupe(u8, k.*));
        _ = try deleteTrash(ctx, a, io, keys.items);
        return .ok;
    }

    fn drives(_: ?*anyopaque, a: Allocator, _: Io) anyerror![]os.DriveInfo {
        const out = try a.alloc(os.DriveInfo, 2);
        out[0] = .{ .label = "Local Disk", .path = "C:\\", .total_bytes = 100 << 30, .free_bytes = 40 << 30 };
        out[1] = .{ .label = "Data", .path = "D:\\", .total_bytes = 200 << 30, .free_bytes = 10 << 30 };
        return out;
    }

    fn cloud(_: ?*anyopaque, a: Allocator, _: Io) anyerror![]os.CloudItem {
        const out = try a.alloc(os.CloudItem, 1);
        out[0] = .{ .provider = "onedrive", .label = "OneDrive", .path = "C:\\Users\\me\\OneDrive" };
        return out;
    }

    fn wsl(_: ?*anyopaque, a: Allocator) anyerror![]os.WslItem {
        const out = try a.alloc(os.WslItem, 1);
        out[0] = .{ .name = "Ubuntu", .path = "\\\\wsl.localhost\\Ubuntu", .version = 2, .is_default = true };
        return out;
    }

    fn icons(ctx: ?*anyopaque, a: Allocator, _: Io, requests: []const os.IconRequest) anyerror![]os.IconResult {
        const f = of(ctx);
        f.icon_requests += @intCast(requests.len);
        const out = try a.alloc(os.IconResult, requests.len);
        for (requests, out) |r, *o| o.* = .{ .key = r.key, .icon = .{ .width = 2, .height = 2, .rgba = &px } };
        return out;
    }

    fn queryMenu(ctx: ?*anyopaque, _: Allocator, _: Io, _: Strings, _: bool) anyerror!os.R(os.MenuResult) {
        return .{ .ok = .{ .session_id = 7, .items = of(ctx).menu } };
    }

    fn invokeMenu(ctx: ?*anyopaque, _: Allocator, _: u64, item: u32) anyerror!os.R([]const u8) {
        of(ctx).invoked = item;
        return .{ .ok = "invoked:fake" };
    }

    fn releaseMenu(ctx: ?*anyopaque, _: u64) void {
        of(ctx).released += 1;
    }

    fn showNative(ctx: ?*anyopaque, _: Allocator, _: Strings, _: bool) anyerror!os.R([]const u8) {
        of(ctx).native_calls += 1;
        return .{ .ok = "dismissed" };
    }

    fn launch(ctx: ?*anyopaque, _: Allocator, _: Io, what: os.Launch, path: []const u8) anyerror!os.R(void) {
        const f = of(ctx);
        f.last_launch = what;
        f.launched.clearRetainingCapacity();
        try f.launched.appendSlice(f.gpa, path);
        return .ok;
    }

    fn resolveShortcut(ctx: ?*anyopaque, a: Allocator, _: Io, _: []const u8) anyerror!?[]const u8 {
        const t = of(ctx).shortcut_target orelse return null;
        return try a.dupe(u8, t);
    }

    fn externalDrag(ctx: ?*anyopaque, _: Allocator, _: Io, _: Strings) anyerror!os.DragResult {
        of(ctx).drags += 1;
        return .{ .effect = .copy, .cancelled = false };
    }

    fn writeClipboard(ctx: ?*anyopaque, _: Allocator, paths: Strings, cut: bool) anyerror!os.R(void) {
        const f = of(ctx);
        for (f.clip.items) |p| f.gpa.free(p);
        f.clip.clearRetainingCapacity();
        for (paths) |p| try f.clip.append(f.gpa, try f.gpa.dupe(u8, p));
        f.clip_cut = cut;
        f.clip_writes += 1;
        return .ok;
    }

    fn readClipboard(ctx: ?*anyopaque, a: Allocator) anyerror!?os.ClipboardFiles {
        const f = of(ctx);
        if (f.clip.items.len == 0) return null;
        const out = try a.alloc([]const u8, f.clip.items.len);
        for (f.clip.items, out) |p, *o| o.* = try a.dupe(u8, p);
        return .{ .paths = out, .cut = f.clip_cut };
    }

    /// Another app put `paths` on the clipboard.
    pub fn setClipboard(f: *Fake, paths: Strings, cut: bool) !void {
        _ = try writeClipboard(f, f.gpa, paths, cut);
    }

    fn captureSelection(ctx: ?*anyopaque, a: Allocator, _: Io, _: []const u8) anyerror!Strings {
        const sel = of(ctx).selection;
        const out = try a.alloc([]const u8, sel.len);
        for (sel, out) |s, *o| o.* = try a.dupe(u8, s);
        return out;
    }
};
