//! Index build and search over temp directory trees (every OS).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const walk = @import("walk.zig");
const rank = @import("rank.zig");
const query = @import("query.zig");
const volume = @import("volume.zig");
const vpaths = @import("volume_paths.zig");
const types = @import("types.zig");
const indexer = @import("indexer.zig");
const watch = @import("watch.zig");
const Mru = @import("mru.zig").Mru;
const AppRecord = @import("apps.zig").AppRecord;

pub const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,

    pub fn init(gpa: Allocator) !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        for ([_][]const u8{ "Projects/deep/a/b", "Photos", "node_modules/pkg", ".git/objects" }) |d| try tmp.dir.createDirPath(io, d);
        for ([_][]const u8{
            "Projects/展会模型.psd",
            "Projects/report-2024.docx",
            "Projects/Report Final.pdf",
            "Projects/deep/a/b/notes.txt",
            "Photos/vacation.jpg",
            "Photos/report.jpg",
            "readme.md",
            "node_modules/pkg/index.js",
            ".git/objects/blob",
        }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "x" });
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, ".", gpa) };
    }

    pub fn deinit(t: *Tree, gpa: Allocator) void {
        gpa.free(t.root);
        t.tmp.cleanup();
    }

    /// `rel` ('/'-separated) under the root, with native separators, as
    /// the index builds paths.
    pub fn path(t: *const Tree, a: Allocator, rel: []const u8) ![]u8 {
        const out = try std.fs.path.join(a, &.{ t.root, rel });
        std.mem.replaceScalar(u8, out[t.root.len..], '/', std.fs.path.sep);
        return out;
    }
};

fn run(a: Allocator, vols: []const volume.VolumeIndex, mru: ?*const Mru, raw: []const u8, scope: []const u8, dir: []const u8, limit: usize) ![]types.SearchHit {
    const q = try query.parse(a, raw, scope);
    return rank.searchVolumes(testing.allocator, testing.io, a, vols, mru, &q, dir, limit);
}

fn hasName(hits: []const types.SearchHit, name: []const u8) bool {
    for (hits) |h| if (std.mem.eql(u8, h.name, name)) return true;
    return false;
}

test "fallback walk indexes a tree and skips heavy folders" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    var vol = try walk.scanFallbackRoot(gpa, testing.io, tree.root);
    defer vol.deinit();
    // 4 dirs at top (incl. node_modules and .git, not descended), deep/a/b,
    // 9 files minus the two under skipped folders.
    try testing.expectEqual(@as(u32, 4 + 3 + 7), vol.live_count);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const vols = [_]volume.VolumeIndex{vol};
    const hits = try run(a, &vols, null, "notes", "all", "", 10);
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqualStrings(try tree.path(a, "Projects/deep/a/b/notes.txt"), hits[0].path);
    try testing.expectEqualStrings(try tree.path(a, "Projects/deep/a/b"), hits[0].parent_dir);
    try testing.expectEqualStrings("txt", hits[0].extension);
    try testing.expectEqual(types.Kind.file, hits[0].kind);
    try testing.expect(!hasName(try run(a, &vols, null, "index", "all", "", 10), "index.js"));
}

test "tree walk: scopes, extension filters, path mode, pinyin" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    var vol = try walk.scanTree(gpa, testing.io, tree.root, null);
    defer vol.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const vols = [_]volume.VolumeIndex{vol};

    const all = try run(a, &vols, null, "report", "all", "", 10);
    try testing.expectEqual(@as(usize, 3), all.len);
    // Exact stem beats prefix matches; ties break on the shorter name.
    try testing.expectEqualStrings("report.jpg", all[0].name);

    const jpg = try run(a, &vols, null, "report ext:jpg", "all", "", 10);
    try testing.expectEqual(@as(usize, 1), jpg.len);
    try testing.expectEqualStrings("report.jpg", jpg[0].name);
    try testing.expectEqual(@as(usize, 2), (try run(a, &vols, null, "*.jpg", "files", "", 10)).len);

    const folders = try run(a, &vols, null, "d:photos", "all", "", 10);
    try testing.expectEqual(@as(usize, 1), folders.len);
    try testing.expectEqual(types.Kind.folder, folders[0].kind);
    try testing.expectEqual(@as(usize, 0), (try run(a, &vols, null, "photos", "files", "", 10)).len);

    // Scope "folder": descendants of the current folder only.
    const in_photos = try run(a, &vols, null, "report", "folder", try tree.path(a, "Photos"), 10);
    try testing.expectEqual(@as(usize, 1), in_photos.len);
    try testing.expectEqualStrings("report.jpg", in_photos[0].name);
    const in_prefix = try run(a, &vols, null, "in: report", "all", try tree.path(a, "Projects"), 10);
    try testing.expectEqual(@as(usize, 2), in_prefix.len);

    // Path mode: every token must be in the full path.
    const pm = try run(a, &vols, null, "deep/a notes", "all", "", 10);
    try testing.expectEqual(@as(usize, 1), pm.len);
    try testing.expectEqualStrings("notes.txt", pm[0].name);
    try testing.expectEqual(@as(i32, 500), pm[0].score - vpaths.rankAdjustment(pm[0].path));

    // Pinyin initials and the CJK name itself.
    try testing.expect(hasName(try run(a, &vols, null, "zhmx", "all", "", 10), "展会模型.psd"));
    try testing.expect(hasName(try run(a, &vols, null, "模型", "all", "", 10), "展会模型.psd"));
    try testing.expectEqual(@as(usize, 1), (try run(a, &vols, null, "report", "all", "", 1)).len);
    // .git is never indexed by the tree walk.
    try testing.expect(!hasName(try run(a, &vols, null, "blob", "all", "", 10), "blob"));
}

test "mru boost reorders file hits" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    var vol = try walk.scanTree(gpa, testing.io, tree.root, null);
    defer vol.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const vols = [_]volume.VolumeIndex{vol};
    var mru: Mru = .init(gpa);
    defer mru.deinit();
    const pdf = try tree.path(a, "Projects/Report Final.pdf");
    for (0..3) |_| try mru.record(pdf);
    const plain = try run(a, &vols, null, "report", "all", "", 10);
    const boosted = try run(a, &vols, &mru, "report", "all", "", 10);
    try testing.expectEqualStrings("Report Final.pdf", boosted[0].name);
    for (plain) |p| if (std.mem.eql(u8, p.path, pdf)) {
        try testing.expectEqual(p.score + 3 * 35 + 80, boosted[0].score);
    };
}

test "watcher changes apply to tree volumes by path" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    var vols: [1]volume.VolumeIndex = .{try walk.scanTree(gpa, testing.io, tree.root, null)};
    defer vols[0].deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const before = vols[0].live_count;
    indexer.applyChange(&vols, vols[0].root, .{ .rel = "Photos\\summer.png", .deleted = false, .is_dir = false });
    try testing.expectEqual(before + 1, vols[0].live_count);
    const hits = try run(a, &vols, null, "summer", "all", "", 10);
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqualStrings(try tree.path(a, "Photos/summer.png"), hits[0].path);
    indexer.applyChange(&vols, vols[0].root, .{ .rel = "Photos\\vacation.jpg", .deleted = true, .is_dir = false });
    try testing.expectEqual(@as(usize, 0), (try run(a, &vols, null, "vacation", "all", "", 10)).len);
    try testing.expectEqual(before, vols[0].live_count);
}

test "app ranking tiers and empty query order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const apps = [_]AppRecord{
        .{ .name = "Visual Studio Code", .path = "C:\\a\\code.lnk", .subtitle = "Start Menu", .extension = "lnk", .keywords_lower = "visual studio code", .pinyin_init = null, .pinyin_all = null, .priority = 15 },
        .{ .name = "Command Prompt", .path = "cmd.exe", .subtitle = "System tool", .extension = "exe", .keywords_lower = "command prompt cmd terminal", .pinyin_init = null, .pinyin_all = null, .priority = 30 },
        .{ .name = "Code Helper", .path = "C:\\a\\helper.lnk", .subtitle = "Start Menu", .extension = "lnk", .keywords_lower = "code helper", .pinyin_init = null, .pinyin_all = null, .priority = -50 },
    };
    const q = try query.parse(a, "code", "apps");
    const hits = try rank.searchApps(a, &apps, null, &q, 10);
    try testing.expectEqual(@as(usize, 2), hits.len);
    try testing.expectEqualStrings("Visual Studio Code", hits[0].name);
    try testing.expectEqualStrings("app:C:\\a\\code.lnk", hits[0].id);
    const empty = try query.parse(a, "", "apps");
    const all = try rank.searchApps(a, &apps, null, &empty, 10);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("Command Prompt", all[0].name);
    try testing.expectEqual(@as(i32, 230), all[0].score);
    const vs = try rank.searchApps(a, &apps, null, &(try query.parse(a, "vsc", "apps")), 10);
    try testing.expectEqualStrings("Visual Studio Code", vs[0].name);
}

test "dir prefix normalisation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try rank.dirPrefix(a, "  ")) == null);
    try testing.expect((try rank.dirPrefix(a, "home://")) == null);
    try testing.expectEqualStrings("c:\\users\\x\\", (try rank.dirPrefix(a, "C:\\Users\\X")).?);
    try testing.expectEqualStrings("\\home\\x\\", (try rank.dirPrefix(a, "/home/x/")).?);
    _ = watch;
}
