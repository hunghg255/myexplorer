//! Per-folder view/sort/group memory (VeloFiles' `explorer.folderLayouts.v1`):
//! at most 500 folders, oldest dropped first; values equal to the defaults are
//! not stored. The Downloads folder defaults to newest first, grouped by date.
const std = @import("std");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const ordering = @import("ordering.zig");
const Allocator = std.mem.Allocator;

pub const ViewMode = enum { details, grid, columns };
pub const GridSize = enum { xl, lg, md, sm };
pub const SortKey = ordering.SortKey;
pub const SortDir = ordering.SortDir;
pub const GroupBy = ordering.GroupBy;

pub const max_entries = 500;

pub const Layout = struct {
    view_mode: ?ViewMode = null,
    grid_size: ?GridSize = null,
    sort_key: ?SortKey = null,
    sort_dir: ?SortDir = null,
    group_by: ?GroupBy = null,

    pub fn isEmpty(l: Layout) bool {
        return l.view_mode == null and l.grid_size == null and l.sort_key == null and l.sort_dir == null and l.group_by == null;
    }
};

/// The memory key of a folder: "" for views without memory (home, settings,
/// trash, disktree); `c:\` for drive roots; otherwise the lowercased path.
pub fn layoutKey(gpa: Allocator, path: []const u8) ![]u8 {
    const t = str.trim(path);
    if (t.len == 0) return gpa.alloc(u8, 0);
    if (str.eqlIgnoreCase(t, paths.home_view) or str.eqlIgnoreCase(t, paths.settings_view) or
        str.eqlIgnoreCase(t, paths.trash_view) or str.startsWithIgnoreCase(t, paths.disktree_prefix))
        return gpa.alloc(u8, 0);
    if (str.startsWithIgnoreCase(t, paths.tag_prefix) or str.startsWithIgnoreCase(t, paths.archive_prefix))
        return str.lower(gpa, str.trimSeps(t));
    const clean = str.trimSeps(t);
    if (clean.len == 2 and std.ascii.isAlphabetic(clean[0]) and clean[1] == ':') {
        return gpa.print("{c}:\\", .{std.ascii.toLower(clean[0])});
    }
    return str.lower(gpa, if (clean.len > 0) clean else t);
}

pub const FolderLayouts = struct {
    gpa: Allocator,
    /// Insertion order is age order (oldest first).
    map: std.StringArrayHashMapUnmanaged(Layout) = .empty,
    /// Layout key of the Downloads folder ("" when unknown).
    downloads_key: []const u8,
    version: u32 = 0,
    dirty: bool = false,

    /// `downloads_path` is the Quick Access Downloads folder (or `<home>\Downloads`).
    pub fn init(gpa: Allocator, downloads_path: []const u8) !FolderLayouts {
        return .{ .gpa = gpa, .downloads_key = try layoutKey(gpa, downloads_path) };
    }

    pub fn deinit(f: *FolderLayouts) void {
        for (f.map.keys()) |k| f.gpa.free(k);
        f.map.deinit(f.gpa);
        f.gpa.free(f.downloads_key);
    }

    fn isDownloads(f: *const FolderLayouts, key: []const u8) bool {
        return key.len > 0 and f.downloads_key.len > 0 and std.mem.eql(u8, key, f.downloads_key);
    }

    pub fn defaultSortKey(f: *const FolderLayouts, key: []const u8) SortKey {
        return if (f.isDownloads(key)) .modified else .name;
    }
    pub fn defaultSortDir(f: *const FolderLayouts, key: []const u8) SortDir {
        return if (f.isDownloads(key)) .desc else .asc;
    }
    pub fn defaultGroupBy(f: *const FolderLayouts, key: []const u8) GroupBy {
        return if (f.isDownloads(key)) .modified else .none;
    }

    /// The effective layout of `path` (stored values over defaults).
    pub const Effective = struct { view_mode: ViewMode, grid_size: GridSize, sort_key: SortKey, sort_dir: SortDir, group_by: GroupBy };

    pub fn effective(f: *const FolderLayouts, path: []const u8) Effective {
        var buf: [1024]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const key = layoutKey(fba.allocator(), path) catch "";
        const stored: Layout = if (key.len > 0) f.map.get(key) orelse .{} else .{};
        return .{
            .view_mode = stored.view_mode orelse .details,
            .grid_size = stored.grid_size orelse .md,
            .sort_key = stored.sort_key orelse f.defaultSortKey(key),
            .sort_dir = stored.sort_dir orelse f.defaultSortDir(key),
            .group_by = stored.group_by orelse f.defaultGroupBy(key),
        };
    }

    /// Replaces the entry of `key` (taking ownership of `key`), moving it to the newest slot.
    fn put(f: *FolderLayouts, key: []u8, next: Layout) !void {
        if (f.map.fetchOrderedRemove(key)) |old| f.gpa.free(old.key);
        if (next.isEmpty()) {
            f.gpa.free(key);
        } else {
            errdefer f.gpa.free(key);
            try f.map.put(f.gpa, key, next);
        }
        while (f.map.count() > max_entries) {
            const oldest = f.map.keys()[0];
            f.map.orderedRemoveAt(0);
            f.gpa.free(oldest);
        }
        f.version +%= 1;
        f.dirty = true;
    }

    const Pending = struct { key: []u8, l: Layout };

    fn begin(f: *FolderLayouts, path: []const u8) !?Pending {
        const key = try layoutKey(f.gpa, path);
        if (key.len == 0) {
            f.gpa.free(key);
            return null;
        }
        return .{ .key = key, .l = f.map.get(key) orelse .{} };
    }

    pub fn setViewMode(f: *FolderLayouts, path: []const u8, mode: ViewMode) !void {
        var p = (try f.begin(path)) orelse return;
        p.l.view_mode = mode;
        try f.put(p.key, p.l);
    }

    /// Also switches the folder to the grid view.
    pub fn setGridSize(f: *FolderLayouts, path: []const u8, size: GridSize) !void {
        var p = (try f.begin(path)) orelse return;
        p.l.view_mode = .grid;
        p.l.grid_size = size;
        try f.put(p.key, p.l);
    }

    /// Same key toggles the direction; a new key starts descending for
    /// modified/size and ascending for name/kind.
    pub fn setSort(f: *FolderLayouts, path: []const u8, key: SortKey) !void {
        const cur = f.effective(path);
        const initial: SortDir = if (key == .modified or key == .size) .desc else .asc;
        var p = (try f.begin(path)) orelse return;
        p.l.sort_key = key;
        p.l.sort_dir = if (cur.sort_key == key) (if (cur.sort_dir == .asc) .desc else .asc) else initial;
        try f.put(p.key, p.l);
    }

    pub fn setSortDirection(f: *FolderLayouts, path: []const u8, dir: SortDir) !void {
        const cur = f.effective(path);
        var p = (try f.begin(path)) orelse return;
        p.l.sort_key = cur.sort_key;
        p.l.sort_dir = dir;
        try f.put(p.key, p.l);
    }

    /// A group equal to the folder's default is not stored.
    pub fn setGroupBy(f: *FolderLayouts, path: []const u8, group: GroupBy) !void {
        var p = (try f.begin(path)) orelse return;
        p.l.group_by = if (group == f.defaultGroupBy(p.key)) null else group;
        try f.put(p.key, p.l);
    }

    /// Adds a loaded entry (oldest first), cleaning it as on load.
    pub fn load(f: *FolderLayouts, raw_key: []const u8, l: Layout) !void {
        const key = try layoutKey(f.gpa, raw_key);
        if (key.len == 0) return f.gpa.free(key);
        var clean = l;
        if (clean.group_by) |g| if (g == f.defaultGroupBy(key)) {
            clean.group_by = null;
        };
        if (f.map.contains(key)) return f.gpa.free(key);
        try f.put(key, clean);
        f.dirty = false;
    }
};

test "layout keys" {
    const t = std.testing;
    const gpa = t.allocator;
    const cases = [_][2][]const u8{
        .{ "home://", "" },
        .{ "disktree://C:\\", "" },
        .{ "Tag://Red/", "tag://red" },
        .{ "C:", "c:\\" },
        .{ "D:\\", "d:\\" },
        .{ " C:\\Work\\Proj\\ ", "c:\\work\\proj" },
    };
    for (cases) |c| {
        const k = try layoutKey(gpa, c[0]);
        defer gpa.free(k);
        try t.expectEqualStrings(c[1], k);
    }
}

test "Downloads defaults and overrides (actions.test.tsx)" {
    const t = std.testing;
    var f = try FolderLayouts.init(t.allocator, "C:\\Users\\me\\Downloads");
    defer f.deinit();
    const dl = "C:\\Users\\me\\Downloads";
    const plain = f.effective("C:\\PlainRegularFolder");
    try t.expectEqual(SortKey.name, plain.sort_key);
    try t.expectEqual(SortDir.asc, plain.sort_dir);
    try t.expectEqual(GroupBy.none, plain.group_by);
    var d = f.effective(dl);
    try t.expectEqual(SortKey.modified, d.sort_key);
    try t.expectEqual(SortDir.desc, d.sort_dir);
    try t.expectEqual(GroupBy.modified, d.group_by);
    try f.setGroupBy(dl, .none);
    try t.expectEqual(GroupBy.none, f.effective(dl).group_by);
    try f.setSort(dl, .name);
    d = f.effective(dl);
    try t.expectEqual(SortKey.name, d.sort_key);
    try t.expectEqual(SortDir.asc, d.sort_dir);
    try f.setGroupBy(dl, .modified);
    try t.expectEqual(GroupBy.modified, f.effective(dl).group_by);
}

test "sort toggles, grid size, LRU cap" {
    const t = std.testing;
    var f = try FolderLayouts.init(t.allocator, "");
    defer f.deinit();
    try f.setSort("C:\\a", .size);
    try t.expectEqual(SortDir.desc, f.effective("C:\\a").sort_dir);
    try f.setSort("C:\\a", .size);
    try t.expectEqual(SortDir.asc, f.effective("C:\\a").sort_dir);
    try f.setGridSize("C:\\b", .lg);
    try t.expectEqual(ViewMode.grid, f.effective("c:\\B\\").view_mode);
    try f.setViewMode("home://", .grid);
    try t.expectEqual(ViewMode.details, f.effective("home://").view_mode);
    var buf: [32]u8 = undefined;
    for (0..max_entries + 5) |i| try f.setViewMode(try std.fmt.bufPrint(&buf, "C:\\x{d}", .{i}), .columns);
    try t.expectEqual(@as(usize, max_entries), f.map.count());
    try t.expect(f.map.get("c:\\a") == null);
    try t.expect(f.map.get("c:\\x504") != null);
    try f.setGroupBy("C:\\y", .none);
    try t.expect(f.map.get("c:\\y") == null);
}
