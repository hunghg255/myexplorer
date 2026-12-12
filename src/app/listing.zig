//! A pane's listing and visible entries (VeloFiles' loadPaneListing,
//! orderPaneEntries, pathSegmentsForPath). Loading is a blocking call meant
//! for a job; installing the result and ordering run on the main thread.
const std = @import("std");
const types = @import("../core/fs/types.zig");
const str = @import("strings.zig");
const paths = @import("paths.zig");
const archive_path = @import("archive_path.zig");
const ordering = @import("ordering.zig");
const shared_mod = @import("shared.zig");
const Backend = @import("backend.zig").Backend;
const Allocator = std.mem.Allocator;

pub const State = enum { idle, pending, refreshing, ready, failed };

/// Inputs a listing depends on; a new key means reload.
pub const Key = struct {
    path_hash: u64 = 0,
    show_hidden: bool = false,
    tick: u32 = 0,
    /// Tags version for `tag://`, WSL version for `linux://`, password version for archives.
    source_version: u32 = 0,

    pub fn of(path: []const u8, show_hidden: bool, tick: u32, source_version: u32) Key {
        return .{ .path_hash = std.hash.Wyhash.hash(0, path), .show_hidden = show_hidden, .tick = tick, .source_version = source_version };
    }

    pub fn eql(a: Key, b: Key) bool {
        return std.meta.eql(a, b);
    }
};

pub const PaneView = struct {
    state: State = .idle,
    key: ?Key = null,
    listing: ?types.Listing = null,
    error_message: ?[]const u8 = null,
    /// Global search results replace the listing while set.
    search_results: ?types.Listing = null,
    ordered: ?ordering.Ordered = null,

    pub fn deinit(v: *PaneView, gpa: Allocator) void {
        if (v.listing) |*l| l.deinit();
        if (v.search_results) |*l| l.deinit();
        if (v.ordered) |*o| o.deinit();
        if (v.error_message) |m| gpa.free(m);
        v.* = .{};
    }

    pub fn visible(v: *const PaneView) []const types.FileEntry {
        if (v.ordered) |o| return o.entries;
        return &.{};
    }

    pub fn loading(v: *const PaneView) bool {
        return v.state == .pending or v.state == .refreshing;
    }

    /// Whether `key` needs a load; marks the view pending (refreshing when it has data).
    pub fn begin(v: *PaneView, key: Key) bool {
        if (v.key) |k| if (k.eql(key)) return false;
        v.key = key;
        v.state = if (v.listing != null) .refreshing else .pending;
        return true;
    }

    /// Installs a loaded listing (taking ownership) if it is still for `key`.
    pub fn apply(v: *PaneView, gpa: Allocator, key: Key, result: anyerror!types.Listing) void {
        const stale = if (v.key) |k| !k.eql(key) else true;
        if (result) |l| {
            var listing = l;
            if (stale) return listing.deinit();
            if (v.listing) |*old| old.deinit();
            v.listing = listing;
            if (v.error_message) |m| gpa.free(m);
            v.error_message = null;
            v.state = .ready;
        } else |err| {
            if (stale) return;
            if (v.error_message) |m| gpa.free(m);
            v.error_message = gpa.dupe(u8, @errorName(err)) catch null;
            v.state = .failed;
        }
    }

    pub fn setSearchResults(v: *PaneView, results: ?types.Listing) void {
        if (v.search_results) |*l| l.deinit();
        v.search_results = results;
    }

    /// Recomputes the visible entries from the listing (or search results).
    pub fn reorder(v: *PaneView, gpa: Allocator, query: []const u8, global: bool, o: ordering.Options) !void {
        if (v.ordered) |*old| old.deinit();
        v.ordered = null;
        if (global) {
            const r = v.search_results orelse return;
            v.ordered = try ordering.group(gpa, r.entries, .{}, null);
            return;
        }
        const l = v.listing orelse return;
        v.ordered = try ordering.orderEntries(gpa, l.entries, query, o);
    }
};

/// Loads what a pane at `path` lists (blocking: run it in a job).
/// `tagged` are the paths of the tag of a `tag://` view.
pub fn load(gpa: Allocator, b: Backend, path: []const u8, show_hidden: bool, wsl: []const shared_mod.WslDistro, tagged: []const []const u8) !types.Listing {
    if (paths.isLinuxView(path)) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const entries = try a.alloc(types.FileEntry, wsl.len);
        for (wsl, entries) |d, *e| e.* = .{
            .name = try a.dupe(u8, d.name),
            .path = try a.dupe(u8, d.path),
            .is_dir = true,
            .is_hidden = false,
            .size = 0,
            .modified_ms = 0,
            .extension = "",
            .kind = .folder,
        };
        return .{ .arena = arena, .path = try a.dupe(u8, path), .entries = entries };
    }
    if (paths.isArchiveView(path)) return error.Unsupported; // archive listings: core/archive
    if (paths.isTagView(path)) return b.statEntries(gpa, tagged);
    return b.listDir(gpa, path, show_hidden);
}

pub const Crumb = archive_path.Crumb;

/// Breadcrumbs of a pane path; empty for virtual views. The first crumb of a
/// WSL path is `linux://` (label "WSL", views localize it). Free with `freeCrumbs`.
pub fn segmentsFor(gpa: Allocator, path: []const u8, shared: *const shared_mod.Shared) ![]Crumb {
    if (try archive_path.parse(gpa, path)) |p| {
        defer p.deinit(gpa);
        const host = if (paths.parentDir(p.archive)) |parent| try paths.segments(gpa, parent) else try gpa.alloc(types.PathSegment, 0);
        defer gpa.free(host);
        return archive_path.breadcrumbs(gpa, p.archive, p.inner, host);
    }
    if (paths.isNonDirectoryPath(path)) return gpa.alloc(Crumb, 0);
    const segs = try paths.segments(gpa, path);
    defer gpa.free(segs);
    var out: std.ArrayList(Crumb) = .empty;
    errdefer {
        for (out.items) |c| gpa.free(c.path);
        out.deinit(gpa);
    }
    var start: usize = 0;
    if (shared.wslDistroFor(path)) |d| {
        try out.append(gpa, .{ .label = "WSL", .path = try gpa.dupe(u8, paths.linux_view) });
        try out.append(gpa, .{ .label = d.name, .path = try gpa.dupe(u8, d.path) });
        start = segs.len;
        for (segs, 0..) |sg, i| if (paths.pathsEqual(sg.path, d.path)) {
            start = i + 1;
        };
    }
    for (segs[start..]) |sg| try out.append(gpa, .{ .label = sg.label, .path = try gpa.dupe(u8, sg.path) });
    return out.toOwnedSlice(gpa);
}

pub const freeCrumbs = archive_path.freeCrumbs;

test "pane view lifecycle" {
    const t = std.testing;
    const gpa = t.allocator;
    var fake = @import("fake_backend.zig").FakeBackend.init(gpa);
    defer fake.deinit();
    try fake.add("C:\\", true, 0);
    try fake.add("C:\\b.txt", false, 1);
    try fake.add("C:\\a.txt", false, 1);
    var v: PaneView = .{};
    defer v.deinit(gpa);
    const k = Key.of("C:\\", false, 0, 0);
    try t.expect(v.begin(k));
    try t.expect(!v.begin(k));
    try t.expectEqual(State.pending, v.state);
    v.apply(gpa, k, load(gpa, fake.backendIface(), "C:\\", false, &.{}, &.{}));
    try t.expectEqual(State.ready, v.state);
    try v.reorder(gpa, "", false, .{});
    try t.expectEqualStrings("a.txt", v.visible()[0].name);
    // A stale result is dropped.
    const k2 = Key.of("C:\\", false, 1, 0);
    try t.expect(v.begin(k2));
    try t.expectEqual(State.refreshing, v.state);
    v.apply(gpa, k, load(gpa, fake.backendIface(), "C:\\", false, &.{}, &.{}));
    try t.expectEqual(State.refreshing, v.state);
    v.apply(gpa, k2, load(gpa, fake.backendIface(), "C:\\missing", false, &.{}, &.{}));
    try t.expectEqual(State.failed, v.state);
}

test "segments for archive and WSL paths" {
    const t = std.testing;
    const gpa = t.allocator;
    var sh = shared_mod.Shared.init(gpa);
    defer sh.deinit();
    _ = try sh.setWsl(&.{.{ .name = "Ubuntu", .path = "\\\\wsl.localhost\\Ubuntu" }});
    const w = try segmentsFor(gpa, "\\\\wsl.localhost\\Ubuntu\\home\\me", &sh);
    defer freeCrumbs(gpa, w);
    try t.expectEqual(@as(usize, 4), w.len);
    try t.expectEqualStrings("linux://", w[0].path);
    try t.expectEqualStrings("Ubuntu", w[1].label);
    try t.expectEqualStrings("me", w[3].label);
    const a = try segmentsFor(gpa, "archive://C:\\x\\d.zip|in", &sh);
    defer freeCrumbs(gpa, a);
    try t.expectEqual(@as(usize, 4), a.len);
    try t.expectEqualStrings("d.zip", a[2].label);
    const h = try segmentsFor(gpa, "home://", &sh);
    defer freeCrumbs(gpa, h);
    try t.expectEqual(@as(usize, 0), h.len);
}
