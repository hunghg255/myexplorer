//! The feature views through the whole window (ui.Tester, offscreen, real
//! temp folders): archive views and the compress dialog, batch rename,
//! properties, the shelf panel and the DiskTree view.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const glue = @import("../../glue/glue.zig");
const L = @import("../../i18n/i18n.zig").L;
const Fixture = @import("../../glue/explorer_test.zig").Fixture;
const ft = @import("../../glue/features_test.zig");

const t = std.testing;

fn open(tr: *ui.Tester, f: *Fixture) !void {
    try tr.init(t.allocator, .init(f.w, root.view), .{ .width = 1220, .height = 780 });
    tr.settle(0.5);
}

/// Frames and ticks until `done(f)` holds.
fn pump(tr: *ui.Tester, f: *Fixture, comptime done: fn (*Fixture) bool) !void {
    var n: usize = 0;
    while (!done(f)) : (n += 1) {
        if (n > 2000) return error.Timeout;
        f.ex.tick();
        tr.frame();
        try t.io.sleep(.fromMilliseconds(2), .awake);
    }
    tr.settle(0.3);
}

fn idle(f: *Fixture) bool {
    return f.ex.archive_tasks.items.len == 0 and f.w.archive_op == null and f.ex.tasks.items.len == 0;
}

test "an archive view shows its banner, compress dialog makes an archive" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const zip = try ft.makeZip(&f, "pack", null);
    defer t.allocator.free(zip);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();

    glue.archive_ops.browse(f.w, zip, false, null);
    tr.settle(0.5);
    try t.expect(tr.hasText("a.txt"));
    try t.expect(tr.hasText(L.commandBar.text(.exitArchive)));
    try t.expect(tr.hasText(L.commandBar.text(.extractAll)));
    try tr.clickText(L.commandBar.text(.exitArchive));
    tr.settle(0.3);
    try t.expectEqualStrings(f.root, f.w.tabs.currentPath());

    // Compress a.txt through the dialog (name typed, ZIP).
    try f.select("a.txt");
    glue.archive_ops.openCompressDialog(f.w, null, null);
    tr.settle(0.5);
    try t.expect(tr.hasText(L.dialogs.text(.compressTitle)));
    tr.typeText("letters");
    tr.settle(0.2);
    try tr.clickText(L.dialogs.text(.compressAction));
    try pump(&tr, &f, idle);
    try t.expect(ft.exists(&f, "letters.zip"));
    try t.expect(f.w.ui.dialog == null);
}

test "F2 with two selected opens batch rename, which renames" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try ft.writeFile(&f, "Old One.txt", "1");
    try ft.writeFile(&f, "Old Two.txt", "2");
    f.w.tabs.refresh();
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try f.w.tabs.selectAll();
    f.w.tabs.setKeyboardZone(.files);
    tr.settle(0.2);
    tr.key(.f2);
    tr.settle(0.5);
    try t.expect(f.w.ui.dialog != null and f.w.ui.dialog.? == .batch_rename);
    // Case mode, lower case by default.
    try tr.clickText(L.batchRename.text(.modeCase));
    tr.settle(0.3);
    try t.expect(tr.hasText("old one.txt"));
    try tr.clickText(L.batchRename.t(&tr.ctx, .renameMany, .{ .count = "2" }));
    tr.settle(0.5);
    try f.settle();
    try t.expect(ft.exists(&f, "old one.txt"));
    try t.expect(f.w.ui.dialog == null);
}

test "Alt+Enter shows the properties of a folder" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "box");
    try ft.writeFile(&f, "box/one.txt", "abc");
    f.w.tabs.refresh();
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try f.select("box");
    f.w.tabs.setKeyboardZone(.files);
    try t.expect(tr.shortcut(.{ .key = ui.Shortcut.enter, .alt = true }));
    try pump(&tr, &f, struct {
        fn done(x: *Fixture) bool {
            return x.w.props != null and !x.w.props.?.loading;
        }
    }.done);
    try t.expect(tr.hasText(L.properties.text(.contains)));
    try t.expect(f.w.ui.properties != null);
    tr.key(.escape);
    tr.settle(0.4);
    try t.expect(f.w.ui.properties == null);
}

test "the shelf panel lists items and copies them here" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try ft.writeFile(&f, "shelved.txt", "s");
    try f.tmp.dir.createDirPath(t.io, "dest");
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    const p = try f.path("shelved.txt");
    defer t.allocator.free(p);
    glue.actions_extra.addPathsToShelf(f.w, &.{p});
    // Adding opens the shelf; Alt+Shift+S hides and shows it.
    try t.expect(f.ex.shelf.isOpen(f.w.id));
    try t.expect(tr.shortcut(.{ .key = 's', .alt = true, .shift = true }));
    tr.settle(0.3);
    try t.expect(!f.ex.shelf.isOpen(f.w.id));
    try t.expect(tr.shortcut(.{ .key = 's', .alt = true, .shift = true }));
    tr.settle(0.3);
    try t.expect(f.ex.shelf.isOpen(f.w.id));
    try t.expect(tr.hasText(L.shelf.text(.title)));
    const dest = try f.path("dest");
    defer t.allocator.free(dest);
    try f.w.tabs.navigate(dest, null, .{});
    tr.settle(0.3);
    try tr.clickText(L.shelf.text(.copyHere));
    try f.settle();
    try t.expect(ft.exists(&f, "dest/shelved.txt"));
}

test "a DiskTree tab scans and shows the treemap and list" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ex.prefs.disk_tree_enabled = true;
    try ft.makeTree(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    glue.actions_extra.openDiskTree(f.w, f.root);
    try pump(&tr, &f, struct {
        fn done(x: *Fixture) bool {
            const s = x.w.disktree.active(x.w) orelse return false;
            return s.view != null;
        }
    }.done);
    try t.expect(tr.hasText(L.diskTree.text(.itemsTab)));
    try t.expect(tr.hasText("small.txt"));
    // A folder row drills in.
    try tr.clickText("big");
    tr.settle(0.3);
    const s = f.w.disktree.active(f.w).?;
    try t.expectEqualStrings("big", app.paths.folderTitle(s.focusedPath()));
    try t.expect(tr.hasText("notes.md"));
}
