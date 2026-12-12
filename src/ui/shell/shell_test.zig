//! The whole window (ui/root.zig) driven by ui.Tester over a real temp dir
//! through the real backend: clicks, shortcuts, dialogs, rename, sorting
//! and view modes. Offscreen; never the clipboard or a real window.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const actions = @import("../../glue/actions.zig");
const Fixture = @import("../../glue/explorer_test.zig").Fixture;

const t = std.testing;

fn open(tr: *ui.Tester, f: *Fixture) !void {
    try tr.init(t.allocator, .init(f.w, root.view), .{ .width = 1220, .height = 780 });
    tr.settle(0.5);
}

fn seed(f: *Fixture) !void {
    try t.expect(actions.createEntry(f.w, "alpha", true));
    try t.expect(actions.createEntry(f.w, "beta.txt", false));
    try t.expect(actions.createEntry(f.w, "gamma.txt", false));
    f.w.tabs.clearSelection(null);
}

test "the window lists a folder, selects, opens and goes back" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try t.expect(tr.hasText("alpha"));
    try t.expect(tr.hasText("beta.txt"));
    try t.expect(tr.hasText("gamma.txt"));

    try tr.clickText("beta.txt");
    const beta = try f.path("beta.txt");
    defer t.allocator.free(beta);
    try t.expect(f.w.tabs.currentPane().isSelected(beta));

    const r = tr.findText("alpha").?;
    tr.doubleClick(r.x + r.w / 2, r.y + r.h / 2);
    tr.settle(0.3);
    const alpha = try f.path("alpha");
    defer t.allocator.free(alpha);
    try t.expectEqualStrings(alpha, f.w.tabs.currentPath());

    _ = tr.shortcut(.{ .key = ui.Shortcut.left, .alt = true });
    tr.settle(0.3);
    try t.expectEqualStrings(f.root, f.w.tabs.currentPath());
    try t.expect(tr.hasText("gamma.txt"));
}

test "tab shortcuts open, close and reopen tabs" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    const n = f.w.tabs.tabs.items.len;
    try t.expect(tr.shortcut(.{ .key = 't', .cmd = true }));
    try t.expectEqual(n + 1, f.w.tabs.tabs.items.len);
    try t.expect(tr.shortcut(.{ .key = 'w', .cmd = true }));
    try t.expectEqual(n, f.w.tabs.tabs.items.len);
    try t.expect(tr.shortcut(.{ .key = 't', .cmd = true, .shift = true }));
    try t.expectEqual(n + 1, f.w.tabs.tabs.items.len);
    tr.settle(0.3);
}

test "new folder dialog and F2 rename through the window" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();

    try t.expect(tr.shortcut(.{ .key = 'n', .cmd = true, .shift = true }));
    tr.settle(0.3);
    try t.expect(f.w.ui.dialog != null);
    tr.typeText("Fresh");
    tr.key(.enter);
    tr.settle(0.3);
    try t.expect(f.w.ui.dialog == null);
    try t.expect(f.has("Fresh"));
    try t.expect(tr.hasText("Fresh"));

    try tr.clickText("gamma.txt");
    tr.key(.f2);
    try t.expect(f.w.ui.inline_rename != null);
    tr.settle(0.2);
    tr.typeText("delta");
    tr.key(.enter);
    tr.settle(0.3);
    try t.expect(f.w.ui.inline_rename == null);
    try t.expect(f.has("delta.txt"));
    try t.expect(!f.has("gamma.txt"));
}

test "copy, paste and delete with the keyboard" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try tr.clickText("beta.txt");
    try t.expect(tr.shortcut(.{ .key = 'c', .cmd = true }));
    try t.expect(tr.hasText("alpha"));
    const r = tr.findText("alpha").?;
    tr.doubleClick(r.x + r.w / 2, r.y + r.h / 2);
    tr.settle(0.3);
    try t.expect(tr.shortcut(.{ .key = 'v', .cmd = true }));
    try f.settle();
    tr.settle(0.3);
    try t.expect(tr.hasText("beta.txt"));

    // Delete: to the Recycle Bin (the fake one), no question asked.
    try tr.clickText("beta.txt");
    tr.key(.delete);
    tr.settle(0.3);
    try t.expect(f.w.confirm == null);
    try f.settle();
    tr.settle(0.3);
    try t.expect(!tr.hasText("beta.txt"));
    try t.expectEqual(@as(usize, 1), f.os.originals.count());

    // Shift+Delete: for good, after the confirm.
    try t.expect(actions.createEntry(f.w, "gamma.txt", false));
    try f.settle();
    tr.settle(0.3);
    f.w.tabs.clearSelection(null);
    tr.settle(0.1);
    try tr.clickText("gamma.txt");
    try t.expect(tr.shortcut(.{ .key = ui.Shortcut.delete, .shift = true }));
    tr.settle(0.3);
    try t.expect(f.w.confirm != null);
    actions.confirmDelete(f.w);
    try f.settle();
    tr.settle(0.3);
    try t.expect(!tr.hasText("gamma.txt"));
    try t.expectEqual(@as(usize, 1), f.os.originals.count());
}

test "sorting by a header and switching view modes" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try t.expectEqual(app.folder_layouts.SortKey.name, f.w.tabs.layout(null).sort_key);
    try tr.clickText("Size");
    tr.settle(0.2);
    try t.expectEqual(app.folder_layouts.SortKey.size, f.w.tabs.layout(null).sort_key);

    try f.ex.layouts.setViewMode(f.root, .grid);
    tr.settle(0.3);
    try t.expect(tr.hasText("beta.txt"));
    try f.ex.layouts.setViewMode(f.root, .columns);
    tr.settle(0.3);
    try t.expect(tr.hasText("beta.txt"));
    _ = tr.shortcut(.{ .key = 'p', .alt = true, .shift = true });
    tr.settle(0.3);
    try t.expect(f.w.tabs.activeTab().dual_pane);
    try t.expect(tr.hasText("gamma.txt"));
    tr.resize(820, 520);
    tr.settle(0.3);
}
