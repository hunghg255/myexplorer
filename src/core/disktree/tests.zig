const std = @import("std");
const dt = @import("disktree.zig");
const tu = @import("../fs/testutil.zig");

const gpa = tu.gpa;
const eq = std.testing.expectEqual;

fn fill(t: *tu.Tmp, sub: []const u8, n: usize) !void {
    const data = try gpa.alloc(u8, n);
    defer gpa.free(data);
    @memset(data, 'x');
    try t.write(sub, data);
}

/// root: a/big.bin 100000, a/x.txt 10, a/sub/p.png 5000, b/c.rs 300,
/// b/d.rs 200, b/e.zip 2000, .hidden/h.txt 700, empty/
fn fixture(t: *tu.Tmp) !void {
    try fill(t, "a/big.bin", 100000);
    try fill(t, "a/x.txt", 10);
    try fill(t, "a/sub/p.png", 5000);
    try fill(t, "b/c.rs", 300);
    try fill(t, "b/d.rs", 200);
    try fill(t, "b/e.zip", 2000);
    try fill(t, ".hidden/h.txt", 700);
    try t.mkdir("empty");
}

const Waiter = struct {
    tree: *dt.DiskTree,
    id: u32,
    fn cond(w: *const Waiter) bool {
        var a: std.heap.ArenaAllocator = .init(gpa);
        defer a.deinit();
        const p = w.tree.pollStatus(a.allocator(), w.id) catch return false;
        return p.state != .scanning;
    }
};

fn scan(tree: *dt.DiskTree, root: []const u8, opts: dt.ScanOptions) !u32 {
    const id = try tree.startScan(root, opts);
    const w: Waiter = .{ .tree = tree, .id = id };
    try tu.waitFor(&w, Waiter.cond);
    return id;
}

test "scan totals, hidden toggle and progress" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();

    const id = try scan(&tree, t.root, .{ .apparent_size = true, .workers = 3 });
    const p = try tree.pollStatus(a, id);
    try eq(dt.ScanState.done, p.state);
    try eq(@as(u64, 6), p.scanned_files);
    try eq(@as(u64, 4), p.scanned_dirs); // a, a/sub, b, empty
    try eq(@as(u64, 107510), p.scanned_bytes);
    const v = try tree.inspectNode(a, id, "", .{});
    try eq(@as(u64, 107510), v.total_bytes);
    try eq(@as(u64, 6), v.file_count);
    try eq(@as(u64, 4), v.dir_count);
    try eq(@as(u32, 3), v.total_children_count);

    const id2 = try scan(&tree, t.root, .{ .apparent_size = true, .include_hidden = true });
    const v2 = try tree.inspectNode(a, id2, "", .{});
    try eq(@as(u64, 108210), v2.total_bytes);
    try eq(@as(u32, 4), v2.total_children_count);
}

test "children are ranked by metric, oldest and newest" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true });

    const v = try tree.inspectNode(a, id, "", .{});
    try std.testing.expectEqualStrings("a", v.children[0].name);
    try std.testing.expectEqualStrings("b", v.children[1].name);
    try std.testing.expect(v.children[0].is_dir);
    try std.testing.expectApproxEqAbs(@as(f64, 105010.0 / 107510.0), v.children[0].share_of_parent, 1e-9);
    try eq(dt.Category.folder, v.children[0].category);

    const by_files = try tree.inspectNode(a, id, "", .{ .metric = .files });
    try std.testing.expectEqualStrings("a", by_files.children[0].name); // 3 files vs b's 3: size breaks the tie
    try eq(@as(u64, 3), by_files.children[0].file_count);
    try std.testing.expectEqualStrings("b", by_files.children[1].name);

    const limited = try tree.inspectNode(a, id, "", .{ .max_children = 1 });
    try eq(@as(usize, 1), limited.children.len);
    try eq(@as(u32, 3), limited.total_children_count);

    const sub = try tree.inspectNode(a, id, t.path("b"), .{ .sort = .newest });
    try eq(@as(usize, 3), sub.children.len);
    try eq(@as(usize, 2), sub.breadcrumbs.len);
    try std.testing.expectEqualStrings("b", sub.name);
    const old = try tree.inspectNode(a, id, t.path("b"), .{ .sort = .oldest });
    try eq(@as(usize, 3), old.children.len);
    // Same set either way.
    var total: u64 = 0;
    for (old.children) |c| total += c.size;
    try eq(@as(u64, 2500), total);
}

test "categories, largest files, crowded folders" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true });
    const v = try tree.inspectNode(a, id, "", .{});

    try eq(dt.Category.app, v.categories[0].category); // big.bin 100000
    try eq(@as(u64, 100000), v.categories[0].bytes);
    try std.testing.expectEqualStrings("Apps & Binaries", v.categories[0].label);
    try eq(dt.Category.media, v.categories[1].category);
    var sum: u64 = 0;
    for (v.categories) |c| sum += c.bytes;
    try eq(v.total_bytes, sum);

    try eq(@as(usize, 6), v.largest_files.len);
    try std.testing.expectEqualStrings("big.bin", v.largest_files[0].name);
    try eq(@as(u64, 100000), v.largest_files[0].size);
    try std.testing.expectEqualStrings(t.path("a"), v.largest_files[0].parent_path);
    var i: usize = 1;
    while (i < v.largest_files.len) : (i += 1) try std.testing.expect(v.largest_files[i - 1].size >= v.largest_files[i].size);

    try eq(@as(usize, 3), v.crowded_folders.len); // b (3), a (2), a/sub (1)
    try std.testing.expectEqualStrings("b", v.crowded_folders[0].name);
    try eq(@as(u64, 3), v.crowded_folders[0].direct_files);
}

test "treemap rows are consistent" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    // A wide folder to force an "Other" bucket.
    var n: usize = 0;
    while (n < 40) : (n += 1) {
        const nm = try std.fmt.allocPrint(t.a(), "wide/f{d}.txt", .{n});
        try fill(&t, nm, 50 + n);
    }
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true });

    for ([_]dt.Metric{ .size, .files }) |metric| for ([_]u32{ 1, 2, 3 }) |depth| {
        const v = try tree.inspectNode(a, id, "", .{ .treemap_depth = depth, .treemap_limit = 300, .metric = metric });
        try std.testing.expect(v.treemap_nodes.len > 0);
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        defer ids.deinit(gpa);
        var is_parent: std.StringHashMapUnmanaged(void) = .empty;
        defer is_parent.deinit(gpa);
        for (v.treemap_nodes) |r| {
            try std.testing.expect(!ids.contains(r.id));
            try ids.put(gpa, r.id, {});
            if (r.parent.len > 0) try is_parent.put(gpa, r.parent, {});
        }
        var leaf_sum: u64 = 0;
        for (v.treemap_nodes) |r| {
            if (r.parent.len > 0) try std.testing.expect(ids.contains(r.parent));
            if (!is_parent.contains(r.id)) leaf_sum += r.value;
        }
        const expect_total = if (metric == .size) v.total_bytes else v.file_count;
        try eq(expect_total, leaf_sum);
        if (depth == 1) for (v.treemap_nodes) |r| try std.testing.expectEqualStrings("", r.parent);
    };
    const small = try tree.inspectNode(a, id, t.path("wide"), .{ .treemap_limit = 10 });
    try std.testing.expect(small.treemap_nodes.len <= 10);
    var other = false;
    for (small.treemap_nodes) |r| other = other or r.is_other;
    try std.testing.expect(other);
}

test "search by name, ancestor name and category" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true });

    const rs = try tree.searchFiles(a, id, "", "*.RS", "", 50);
    try eq(@as(u64, 2), rs.total_matches);
    try eq(@as(u64, 500), rs.total_bytes);
    try std.testing.expectEqualStrings("c.rs", rs.items[0].name);

    const dir_match = try tree.searchFiles(a, id, "", "sub", "", 50); // folder name matches its files
    try eq(@as(u64, 1), dir_match.total_matches);
    try std.testing.expectEqualStrings("p.png", dir_match.items[0].name);

    const media = try tree.searchFiles(a, id, "", "", "media", 50);
    try eq(@as(u64, 1), media.total_matches);
    const all = try tree.searchFiles(a, id, t.path("a"), "", "", 2);
    try eq(@as(u64, 3), all.total_matches);
    try eq(@as(usize, 2), all.items.len);
    try std.testing.expectEqualStrings("big.bin", all.items[0].name);
    try std.testing.expectError(error.PathNotInScan, tree.searchFiles(a, id, t.path("nope"), "", "", 5));
}

test "removePath updates ancestors and ranking" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true });

    try std.testing.expect(!tree.removePath(id, t.root)); // the root stays
    try std.testing.expect(!tree.removePath(id, t.path("zzz")));
    try std.testing.expect(tree.removePath(id, t.path("a/big.bin")));
    try std.testing.expect(!tree.removePath(id, t.path("a/big.bin")));
    var v = try tree.inspectNode(a, id, "", .{});
    try eq(@as(u64, 7510), v.total_bytes);
    try eq(@as(u64, 5), v.file_count);
    try std.testing.expectEqualStrings("a", v.children[0].name); // 5010 vs 2500
    try std.testing.expect(tree.removePath(id, t.path("a")));
    v = try tree.inspectNode(a, id, "", .{});
    try eq(@as(u64, 2500), v.total_bytes);
    try eq(@as(u64, 3), v.file_count);
    try eq(@as(u64, 2), v.dir_count); // b, empty
    try eq(@as(u32, 2), v.total_children_count);
    try std.testing.expectEqualStrings("e.zip", v.largest_files[0].name);
    // A removed folder is no longer in the scan; inspecting it falls back to the root.
    try std.testing.expectError(error.PathNotInScan, tree.inspectNode(a, id, t.path("a/sub"), .{}));
    const s = try tree.searchFiles(a, id, "", "", "", 50);
    try eq(@as(u64, 3), s.total_matches);
}

test "removePath keeps largest file and category totals right" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fill(&t, "d/one.rs", 900);
    try fill(&t, "d/two.rs", 100);
    try fill(&t, "d/e/three.png", 400);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true });
    try std.testing.expect(tree.removePath(id, t.path("d/one.rs")));
    const v = try tree.inspectNode(a, id, "", .{});
    try std.testing.expectEqualStrings("three.png", v.largest_files[0].name);
    try eq(@as(usize, 2), v.categories.len);
    try eq(dt.Category.media, v.categories[0].category);
    try eq(@as(u64, 100), v.categories[1].bytes);
    try eq(@as(usize, 2), v.crowded_folders.len);
    try eq(@as(u64, 1), v.crowded_folders[0].direct_files);
}

test "on-disk size is at least the apparent size of small files" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fill(&t, "f.txt", 10);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{});
    const v = try tree.inspectNode(a, id, "", .{});
    try std.testing.expect(v.total_bytes >= 10);
}

test "cancel, release, errors and unknown scans" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fixture(&t);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();

    try std.testing.expectError(error.EmptyRoot, tree.startScan("  ", .{}));
    const bad = try scan(&tree, t.path("missing"), .{});
    const bp = try tree.pollStatus(a, bad);
    try eq(dt.ScanState.failed, bp.state);
    try std.testing.expect(bp.error_message != null);
    try std.testing.expectError(error.NotReady, tree.inspectNode(a, bad, "", .{}));
    try t.write("plain.txt", "x");
    const file_scan = try scan(&tree, t.path("plain.txt"), .{});
    try std.testing.expect(std.mem.indexOf(u8, (try tree.pollStatus(a, file_scan)).error_message.?, "not a directory") != null);

    const unknown = try tree.pollStatus(a, 9999);
    try eq(dt.ScanState.failed, unknown.state);
    try std.testing.expectEqualStrings("Scan session was not found.", unknown.error_message.?);
    try std.testing.expectError(error.ScanNotFound, tree.inspectNode(a, 9999, "", .{}));

    const id = try scan(&tree, t.root, .{ .apparent_size = true });
    try std.testing.expect(tree.memoryBytes(id) > 0);
    tree.cancelScan(id); // finished: the tree is freed
    try std.testing.expectError(error.NotReady, tree.inspectNode(a, id, "", .{}));
    try eq(@as(usize, 0), tree.memoryBytes(id));
    const before = tree.scanCount();
    tree.releaseScan(id);
    try eq(before - 1, tree.scanCount());
    try eq(dt.ScanState.failed, (try tree.pollStatus(a, id)).state);

    // Cancelling right away ends cancelled or done, never hangs.
    const quick = try tree.startScan(t.root, .{ .workers = 2 });
    tree.cancelScan(quick);
    const w: Waiter = .{ .tree = &tree, .id = quick };
    try tu.waitFor(&w, Waiter.cond);
    tree.cancelAll();
    try eq(@as(usize, 0), tree.scanCount());
}

test "pruneIdleScans and the retained-scan limit" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    try fill(&t, "a/f.txt", 5);
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    tree.max_retained = 3;
    const s1 = try scan(&tree, t.root, .{});
    const s2 = try scan(&tree, t.root, .{});
    tree.backdateForTest(s1, 10_000);
    try eq(@as(u32, 1), tree.pruneIdleScans(5));
    try eq(@as(usize, 1), tree.scanCount());
    try eq(@as(u32, 0), tree.pruneIdleScans(5));
    _ = s2;
    // Starting scans beyond the limit evicts the least recently used finished one.
    _ = try scan(&tree, t.root, .{});
    _ = try scan(&tree, t.root, .{});
    _ = try scan(&tree, t.root, .{});
    try std.testing.expect(tree.scanCount() <= 3);
}

test "a large tree scans, ranks and searches" {
    tu.startJobs();
    defer tu.stopJobs();
    var t = try tu.Tmp.init();
    defer t.deinit();
    var i: usize = 0;
    while (i < 30) : (i += 1) {
        var j: usize = 0;
        while (j < 12) : (j += 1) {
            const nm = try std.fmt.allocPrint(t.a(), "d{d}/s{d}/f.txt", .{ i, j % 3 });
            try fill(&t, nm, 10 + i * 7 + j);
            const nm2 = try std.fmt.allocPrint(t.a(), "d{d}/g{d}.log", .{ i, j });
            try fill(&t, nm2, 3 + j);
        }
    }
    var tree = try dt.DiskTree.init(gpa, tu.io);
    defer tree.deinit();
    var ar: std.heap.ArenaAllocator = .init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const id = try scan(&tree, t.root, .{ .apparent_size = true, .workers = 4 });
    const v = try tree.inspectNode(a, id, "", .{ .treemap_depth = 3 });
    try eq(@as(u32, 30), v.total_children_count);
    try eq(@as(u64, 30 * (3 + 12)), v.file_count);
    var k: usize = 1;
    while (k < v.children.len) : (k += 1) try std.testing.expect(v.children[k - 1].size >= v.children[k].size);
    try eq(@as(usize, 25), v.largest_files.len);
    const logs = try tree.searchFiles(a, id, "", ".log", "", 200);
    try eq(@as(u64, 360), logs.total_matches);
}
