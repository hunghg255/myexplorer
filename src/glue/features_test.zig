//! Feature tests on real temp folders through the real backend: archives
//! (browse, extract, compress, passwords), git badges (when `git` is on
//! PATH), DiskTree scans and drill-down, the shelf, batch rename and the
//! properties dialog's data. Never the clipboard or a real window.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const Fixture = @import("explorer_test.zig").Fixture;
const actions = @import("actions.zig");
const extra = @import("actions_extra.zig");
const archive_ops = @import("archive_ops.zig");
const props = @import("props.zig");

const t = std.testing;

/// Ticks until `done(f)` holds (jobs run inline without a pool, threads otherwise).
pub fn pump(f: *Fixture, comptime done: fn (*Fixture) bool) !void {
    var n: usize = 0;
    while (!done(f)) : (n += 1) {
        if (n > 4000) return error.Timeout;
        f.ex.tick();
        f.w.sync();
        try t.io.sleep(.fromMilliseconds(2), .awake);
    }
    f.w.sync();
}

fn archivesIdle(f: *Fixture) bool {
    return f.ex.archive_tasks.items.len == 0 and f.w.archive_op == null and f.ex.tasks.items.len == 0;
}

pub fn writeFile(f: *Fixture, name: []const u8, data: []const u8) !void {
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = data });
}

pub fn exists(f: *Fixture, name: []const u8) bool {
    f.tmp.dir.access(t.io, name, .{}) catch return false;
    return true;
}

/// pack.zip with a.txt and sub/b.txt, in the fixture's folder.
pub fn makeZip(f: *Fixture, name: []const u8, password: ?[]const u8) ![]u8 {
    try writeFile(f, "a.txt", "alpha");
    try f.tmp.dir.createDirPath(t.io, "sub");
    try writeFile(f, "sub/b.txt", "beta");
    const a = try f.path("a.txt");
    defer t.allocator.free(a);
    const s = try f.path("sub");
    defer t.allocator.free(s);
    return f.ex.archives.compress(&.{ a, s }, f.root, name, .zip, password);
}

test "archive: browse a zip as folders, extract all, extract selected, compress" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const zip = try makeZip(&f, "pack", null);
    defer t.allocator.free(zip);
    try t.expectEqualStrings("pack.zip", app.paths.folderTitle(zip));

    // Browse: the archive's root lists its items, a folder inside opens.
    archive_ops.browse(f.w, zip, false, null);
    f.w.sync();
    try t.expect(app.paths.isArchiveView(f.w.tabs.currentPath()));
    try t.expect(f.has("a.txt"));
    try t.expect(f.has("sub"));
    var sub_entry: ?fs.FileEntry = null;
    for (f.w.tabs.visibleEntries(null)) |e| if (std.mem.eql(u8, e.name, "sub")) {
        sub_entry = e;
    };
    actions.openEntry(f.w, sub_entry.?, null);
    f.w.sync();
    try t.expect(f.has("b.txt"));
    try f.w.tabs.goBack(null);
    f.w.sync();

    // Extract all: into "pack" beside the archive.
    archive_ops.extractCurrentAll(f.w, null);
    try pump(&f, archivesIdle);
    try t.expect(exists(&f, "pack/a.txt"));
    try t.expect(exists(&f, "pack/sub/b.txt"));

    // Extract selected a.txt into an empty folder.
    try f.tmp.dir.createDirPath(t.io, "out");
    const out = try f.path("out");
    defer t.allocator.free(out);
    var inner: ?[]const u8 = null;
    for (f.w.tabs.visibleEntries(null)) |e| if (std.mem.eql(u8, e.name, "a.txt")) {
        inner = e.path;
    };
    archive_ops.extractSelected(f.w, &.{inner.?}, out, null);
    try pump(&f, archivesIdle);
    try t.expect(exists(&f, "out/a.txt"));

    // Compress a file to tar.gz in the root folder (the transfer banner follows it).
    try f.w.tabs.navigate(f.root, null, .{});
    f.w.sync();
    const a = try f.path("a.txt");
    defer t.allocator.free(a);
    archive_ops.startCompress(f.w, &.{a}, f.root, .tar_gz, "bundle", null, .left);
    try pump(&f, archivesIdle);
    try t.expect(exists(&f, "bundle.tar.gz"));
}

test "archive: extracting a password zip asks, a wrong password asks again, the right one extracts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const zip = try makeZip(&f, "secret", "pw");
    defer t.allocator.free(zip);
    // A zip's names are not encrypted: it lists without a password.
    archive_ops.browse(f.w, zip, false, null);
    f.w.sync();
    try t.expect(f.has("a.txt"));

    const asked = struct {
        fn done(x: *Fixture) bool {
            return (x.w.ui.dialog != null and x.w.ui.dialog.? == .archive_password) or archivesIdle(x);
        }
    }.done;
    archive_ops.extractCurrentAll(f.w, null);
    try pump(&f, asked);
    try t.expect(f.w.ui.dialog != null and f.w.ui.dialog.? == .archive_password);
    try t.expect(!f.w.ui.dialog.?.archive_password.invalid_attempt);
    archive_ops.answerPassword(f.w, "nope");
    try pump(&f, asked);
    // Asked again, marked invalid.
    try t.expect(f.w.ui.dialog != null and f.w.ui.dialog.? == .archive_password);
    try t.expect(f.w.ui.dialog.?.archive_password.invalid_attempt);
    archive_ops.answerPassword(f.w, "pw");
    try pump(&f, archivesIdle);
    try t.expect(exists(&f, "secret/a.txt"));
    try t.expect(f.ex.passwords.get(zip) != null);
}

fn gitIdle(f: *Fixture) bool {
    return !f.ex.git.busy();
}

test "git: badges and the branch summary in a temp repository" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try pump(&f, gitIdle);
    if (f.ex.git.available != true) return error.SkipZigTest;
    const run = struct {
        fn git(x: *Fixture, args: []const []const u8) !void {
            var argv: std.ArrayList([]const u8) = .empty;
            defer argv.deinit(t.allocator);
            try argv.appendSlice(t.allocator, &.{ "git", "-C", x.root });
            try argv.appendSlice(t.allocator, args);
            const r = try std.process.run(t.allocator, t.io, .{ .argv = argv.items });
            t.allocator.free(r.stdout);
            t.allocator.free(r.stderr);
        }
    };
    run.git(&f, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest;
    try writeFile(&f, "tracked.txt", "one");
    try run.git(&f, &.{ "add", "tracked.txt" });
    try run.git(&f, &.{ "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "init" });
    try writeFile(&f, "tracked.txt", "two");
    try writeFile(&f, "fresh.txt", "new");
    f.w.tabs.refresh();
    f.ex.git.refresh(f.root);
    f.w.sync();
    try pump(&f, gitIdle);
    const tracked = try f.path("tracked.txt");
    defer t.allocator.free(tracked);
    const fresh = try f.path("fresh.txt");
    defer t.allocator.free(fresh);
    try t.expectEqual(.modified, f.ex.git.badgeFor(&f.ex.prefs, tracked).?);
    try t.expectEqual(.untracked, f.ex.git.badgeFor(&f.ex.prefs, fresh).?);
    const s = f.ex.git.summaryFor(f.root).?;
    try t.expectEqualStrings("main", s.branch);
}

fn scanDone(f: *Fixture) bool {
    const s = f.w.disktree.active(f.w) orelse return false;
    return !s.scanning();
}

/// big/inner/data.bin (4 KiB), big/notes.md, small.txt.
pub fn makeTree(f: *Fixture) !void {
    const big: [4096]u8 = @splat('x');
    try f.tmp.dir.createDirPath(t.io, "big/inner");
    try writeFile(f, "big/inner/data.bin", &big);
    try writeFile(f, "big/notes.md", "notes");
    try writeFile(f, "small.txt", "s");
}

test "disktree: scans a temp tree and drills into a folder" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ex.prefs.disk_tree_enabled = true;
    try makeTree(&f);
    extra.openDiskTree(f.w, f.root);
    try t.expect(app.paths.isDiskTreeView(f.w.tabs.currentPath()));
    f.w.sync();
    try pump(&f, scanDone);
    const s = f.w.disktree.active(f.w).?;
    s.refreshView(f.ex);
    const v = s.view.?;
    try t.expect(v.file_count >= 3);
    try t.expectEqualStrings("big", v.children[0].name);
    try t.expect(v.treemap_nodes.len > 0);
    s.focus(v.children[0].path);
    s.refreshView(f.ex);
    try t.expectEqualStrings("big", s.view.?.name);
    s.up();
    s.refreshView(f.ex);
    try t.expect(app.paths.pathsEqual(s.view.?.path, f.root));
    // A filter searches the subtree.
    s.setFilter(".md");
    s.refreshView(f.ex);
    try t.expectEqual(@as(usize, 1), s.search.?.items.len);
    // Closing the tab drops the session.
    try f.w.tabs.closeTab(s.tab_id);
    f.w.sync();
    try t.expectEqual(@as(usize, 0), f.w.disktree.list.items.len);
}

test "shelf: collect from one folder, copy into another" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try writeFile(&f, "one.txt", "1");
    try f.tmp.dir.createDirPath(t.io, "dest");
    const one = try f.path("one.txt");
    defer t.allocator.free(one);
    extra.addPathsToShelf(f.w, &.{one});
    try t.expectEqual(@as(usize, 1), f.ex.shelf.count());
    const dest = try f.path("dest");
    defer t.allocator.free(dest);
    try f.w.tabs.navigate(dest, null, .{});
    f.w.sync();
    extra.shelfToCurrent(f.w, .copy);
    try f.settle();
    try t.expect(exists(&f, "dest/one.txt"));
    try t.expect(exists(&f, "one.txt"));
    extra.clearShelf(f.w);
    try t.expectEqual(@as(usize, 0), f.ex.shelf.count());
}

test "batch rename: numbered names in one undoable step" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try writeFile(&f, "x.txt", "x");
    try writeFile(&f, "y.txt", "y");
    f.w.tabs.refresh();
    f.w.sync();
    try f.w.tabs.selectAll();
    const entries = try f.w.tabs.selectedEntries(t.allocator);
    defer t.allocator.free(entries);
    try t.expectEqual(@as(usize, 2), entries.len);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var plan = try app.batch_rename.plan(t.allocator, entries, .{ .mode = .number, .base_name = "doc", .pad_digits = 2 }, extra.siblingNames(f.w, arena.allocator()));
    defer plan.deinit();
    try t.expectEqual(@as(usize, 2), plan.changed_count);
    try t.expect(extra.applyBatchRename(f.w, &plan));
    try t.expect(exists(&f, "doc_01.txt"));
    try t.expect(exists(&f, "doc_02.txt"));
    try t.expect(!exists(&f, "x.txt"));
    actions.undoRedo(f.w, .undo);
    try f.settle();
    try t.expect(exists(&f, "x.txt"));
}

test "properties: folder totals and a file's SHA-256" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "box/deep");
    try writeFile(&f, "box/deep/abc.txt", "abc");
    try writeFile(&f, "box/two.txt", "12");
    f.w.tabs.refresh();
    f.w.sync();
    try f.select("box");
    props.openSelection(f.w);
    try pump(&f, struct {
        fn done(x: *Fixture) bool {
            return x.w.props != null and !x.w.props.?.loading;
        }
    }.done);
    const info = f.w.props.?.info.?;
    try t.expectEqual(@as(u64, 5), info.total_bytes);
    try t.expectEqual(@as(u64, 2), info.file_count);
    try t.expect(f.w.ui.properties != null);
    props.close(f.w);
    try t.expect(f.w.ui.properties == null);

    const abc = try f.path("box/deep/abc.txt");
    defer t.allocator.free(abc);
    props.open(f.w, .{ .name = "abc.txt", .path = abc, .is_dir = false, .is_hidden = false, .size = 3, .modified_ms = 0, .extension = "txt", .kind = .document });
    props.computeSha(f.w);
    try pump(&f, struct {
        fn done(x: *Fixture) bool {
            return x.w.props != null and !x.w.props.?.hashing;
        }
    }.done);
    try t.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", &f.w.props.?.sha.?);
}
