//! Public types of core/search (VeloFiles `types.rs`).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = enum {
    idle,
    /// Service only: the index was released while no UI was connected.
    standby,
    indexing,
    ready,
    @"error",

    pub fn name(s: State) []const u8 {
        return @tagName(s);
    }

    pub fn parse(s: []const u8) State {
        return std.meta.stringToEnum(State, s) orelse .idle;
    }
};

pub const Mode = enum {
    service,
    ntfs_mft,
    fallback,
    idle,

    pub fn name(m: Mode) []const u8 {
        return switch (m) {
            .service => "service",
            .ntfs_mft => "ntfs-mft",
            .fallback => "fallback",
            .idle => "idle",
        };
    }
};

pub const Kind = enum {
    app,
    file,
    folder,

    pub fn name(k: Kind) []const u8 {
        return @tagName(k);
    }

    pub fn parse(s: []const u8) Kind {
        return std.meta.stringToEnum(Kind, s) orelse .file;
    }
};

pub const SearchHit = struct {
    /// Full path, or "app:<target>" for apps.
    id: []const u8,
    kind: Kind,
    name: []const u8,
    /// Full path or launch target.
    path: []const u8,
    /// Parent folder, or the app's subtitle ("System Tool", "Start Menu · Office").
    parent_dir: []const u8,
    /// Lowercase, no dot; "" for folders.
    extension: []const u8,
    score: i32,

    /// Sort order of results: score descending, then shorter name.
    pub fn better(_: void, a: SearchHit, b: SearchHit) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.name.len < b.name.len;
    }

    pub fn dupe(h: SearchHit, a: Allocator) Allocator.Error!SearchHit {
        return .{
            .id = try a.dupe(u8, h.id),
            .kind = h.kind,
            .name = try a.dupe(u8, h.name),
            .path = try a.dupe(u8, h.path),
            .parent_dir = try a.dupe(u8, h.parent_dir),
            .extension = try a.dupe(u8, h.extension),
            .score = h.score,
        };
    }
};

pub const SearchResponse = struct {
    /// Owns every string of the response.
    arena: std.heap.ArenaAllocator,
    items: []SearchHit = &.{},
    /// Rounded to 0.01 ms.
    elapsed_ms: f64 = 0,
    total_indexed: u32 = 0,
    calc_result: ?[]const u8 = null,

    pub fn empty(gpa: Allocator) SearchResponse {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(r: *SearchResponse) void {
        r.arena.deinit();
        r.* = undefined;
    }
};

pub const IndexStatus = struct {
    /// Owns `indexed_volumes` and `error_message`.
    arena: std.heap.ArenaAllocator,
    state: State = .idle,
    mode: Mode = .idle,
    is_elevated: bool = false,
    service_installed: bool = false,
    service_connected: bool = false,
    service_update_available: bool = false,
    indexed_files: u32 = 0,
    indexed_apps: u32 = 0,
    /// Roots such as "C:\" or folder paths.
    indexed_volumes: []const []const u8 = &.{},
    /// The last full scan, rounded to 0.1 ms.
    scan_ms: f64 = 0,
    usn_watching: bool = false,
    error_message: ?[]const u8 = null,

    pub fn deinit(s: *IndexStatus) void {
        s.arena.deinit();
        s.* = undefined;
    }
};

/// A persisted usage count (`explorer.quicksearch.mru.v1` entries).
pub const MruEntry = struct {
    path: []const u8,
    count: u32,
};

/// Rounds `ms` to `1 / scale` (scale 100: 0.01 ms).
pub fn roundMs(ms: f64, scale: f64) f64 {
    return @round(ms * scale) / scale;
}

test "types names and ordering" {
    try std.testing.expectEqualStrings("ntfs-mft", Mode.ntfs_mft.name());
    try std.testing.expectEqual(State.standby, State.parse("standby"));
    try std.testing.expectEqual(State.idle, State.parse("bogus"));
    const a: SearchHit = .{ .id = "", .kind = .file, .name = "abc", .path = "", .parent_dir = "", .extension = "", .score = 5 };
    var b = a;
    b.name = "ab";
    try std.testing.expect(SearchHit.better({}, b, a));
    b.score = 4;
    try std.testing.expect(SearchHit.better({}, a, b));
    try std.testing.expectEqual(@as(f64, 12.35), roundMs(12.3456, 100));
}
