//! The window driven by ui.Tester with the fake OS shell (glue/os_fake.zig):
//! Delete to the Recycle Bin and its fallback alert, the Recycle Bin view
//! (restore, delete permanently, empty), the shell's rows in the context
//! menu, system icons, the OS clipboard, drives and WSL, Quick Look, and
//! Settings and the launcher. Offscreen, in a temp dir; never the real
//! clipboard, bin or a window.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const actions = glue.actions;
const L = @import("../../i18n/i18n.zig").L;
const Fixture = @import("../../glue/explorer_test.zig").Fixture;
const fs = @import("../../core/fs/fs.zig");
const Harness = @import("../../glue/services_fixture.zig").Harness;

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

fn exists(f: *Fixture, name: []const u8) bool {
    const p = f.path(name) catch return false;
    defer t.allocator.free(p);
    return fs.exists(t.io, p);
}

fn rightClickText(tr: *ui.Tester, s: []const u8) !void {
    const r = tr.findText(s) orelse return error.TextNotFound;
    tr.rightClick(r.x + r.w / 2, r.y + r.h / 2);
    tr.settle(0.3);
}

fn hover(tr: *ui.Tester, s: []const u8) !void {
    const r = tr.findText(s) orelse return error.TextNotFound;
    tr.moveTo(r.x + r.w / 2, r.y + r.h / 2);
    tr.settle(0.5);
}

test "Delete recycles, the Recycle Bin restores, deletes and empties" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();

    try tr.clickText("beta.txt");
    tr.key(.delete);
    try f.settle();
    tr.settle(0.3);
    try t.expect(!exists(&f, "beta.txt"));
    try t.expect(tr.containsText(L.actions.text(.trashedOne)));
    try tr.clickText("gamma.txt");
    tr.key(.delete);
    try f.settle();
    try t.expectEqual(@as(usize, 2), f.os.originals.count());

    // The view lists both, with where they came from.
    try f.w.tabs.navigate(app.paths.trash_view, null, .{});
    tr.settle(0.5);
    try t.expect(tr.hasText("beta.txt"));
    try t.expect(tr.hasText("gamma.txt"));
    try t.expect(tr.hasText(L.trash.text(.originalLocation)));
    for (f.ex.bin.items) |it| try t.expectEqualStrings(f.root, it.original_dir);

    // Restore one (the pointer moves there first, as a real one does).
    try hover(&tr, "beta.txt");
    try tr.clickText("beta.txt");
    try t.expectEqual(@as(usize, 1), f.w.trash.selected.items.len);
    tr.settle(0.2);
    try tr.clickText(L.trash.t(&tr.ctx, .restoreCount, .{ .count = "1" }));
    tr.settle(0.5);
    try t.expect(exists(&f, "beta.txt"));
    try t.expect(!tr.hasText("beta.txt"));
    try t.expect(tr.hasText("gamma.txt"));

    // Delete one permanently, after the confirm.
    try hover(&tr, "gamma.txt");
    try tr.clickText("gamma.txt");
    tr.settle(0.1);
    tr.key(.delete);
    tr.settle(0.3);
    try t.expectEqual(glue.trash_bin.Confirm.delete, f.w.trash.confirm);
    try t.expect(tr.hasText(L.trash.text(.confirmDeleteOne)));
    try tr.clickText(L.common.text(.deletePermanently));
    tr.settle(0.5);
    try t.expect(tr.hasText(L.trash.text(.emptyTitle)));
    try t.expectEqual(@as(usize, 0), f.os.originals.count());

    // Empty: back to the files, recycle, then empty with the confirm.
    try f.w.tabs.navigate(f.root, null, .{});
    tr.settle(0.5);
    try tr.clickText("beta.txt");
    tr.settle(0.1);
    tr.key(.delete);
    try f.settle();
    try t.expectEqual(@as(usize, 1), f.os.originals.count());
    try f.w.tabs.navigate(app.paths.trash_view, null, .{});
    tr.settle(0.5);
    try tr.clickText(L.trash.text(.empty));
    tr.settle(0.3);
    try t.expect(tr.hasText(L.trash.text(.emptyAction)));
    try tr.clickText(L.trash.text(.emptyAction));
    tr.settle(0.5);
    try t.expect(tr.hasText(L.trash.text(.emptyTitle)));
}

test "a refused recycle offers a permanent delete" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    f.os.trash_error = "RECYCLE_TOO_LARGE:1024";
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try tr.clickText("beta.txt");
    tr.key(.delete);
    try f.settle();
    tr.settle(0.5);
    try t.expect(f.w.recycle_fallback != null);
    try t.expect(tr.hasText(L.actions.text(.recycleTooLargeTitle)));
    try t.expect(exists(&f, "beta.txt"));
    try tr.clickText(L.common.text(.deletePermanently));
    try f.settle();
    tr.settle(0.5);
    try t.expect(f.w.recycle_fallback == null);
    try t.expect(!exists(&f, "beta.txt"));
}

test "the context menu shows the shell's rows and runs them" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try rightClickText(&tr, "beta.txt");
    // Packaged commands in the main menu, the classic verbs under More options.
    try t.expect(tr.hasText("Open with Code"));
    try t.expect(tr.hasText(L.common.text(.moveToRecycleBin)));
    try t.expect(tr.hasText(L.common.text(.openWith)));
    try hover(&tr, L.shellMenu.text(.moreOptions));
    try t.expect(tr.hasText("Scan with Defender"));
    try t.expect(tr.hasText("Send to"));
    if (@import("builtin").os.tag == .windows) try t.expect(tr.hasText(L.shellMenu.text(.showNativeMenu)));
    try tr.clickText("Scan with Defender");
    tr.settle(0.3);
    try t.expectEqual(@as(u32, 4), f.os.invoked); // the row's id
    try t.expect(!tr.hasText(L.shellMenu.text(.moreOptions)));

    // A pinned verb shows in the main menu.
    try f.ex.prefs.togglePinnedVerb("verb:scan", "Scan with Defender", "", "", false);
    try rightClickText(&tr, "gamma.txt");
    try t.expect(tr.hasText("Scan with Defender"));
    tr.key(.escape);
    tr.settle(0.3);

    // Shift+right-click: the native menu.
    tr.ctx.input.shift = true;
    try rightClickText(&tr, "gamma.txt");
    tr.ctx.input.shift = false;
    try t.expectEqual(@as(u32, 1), f.os.native_calls);
    try t.expect(!tr.hasText(L.shellMenu.text(.moreOptions)));
}

test "system icons draw Lucide until the shell's arrive" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    f.ex.prefs.icon_style = .system;
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    // The fake answers at once: after the first frame's flush, the
    // folder and .txt icons are in the cache, as images.
    try t.expect(f.os.icon_requests > 0);
    var kb: [64]u8 = undefined;
    const key = glue.sys_icons.keyOf(&kb, "x.txt", false, "txt").?;
    const e = f.ex.icons.map.get(key) orelse return error.NotCached;
    try t.expect(e == .ready);
    tr.settle(0.2);
    try t.expect(tr.ctx.text.images.decoded.get(e.ready.key) != null);
    // Lucide style asks nothing more.
    const before = f.os.icon_requests;
    f.ex.prefs.icon_style = .lucide;
    try t.expect(actions.createEntry(f.w, "delta.md", false));
    tr.settle(0.3);
    try t.expectEqual(before, f.os.icon_requests);
}

test "Ctrl+C writes the OS clipboard, Ctrl+V reads it when ours is empty" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try tr.clickText("beta.txt");
    try t.expect(tr.shortcut(.{ .key = 'x', .cmd = true }));
    try t.expectEqual(@as(u32, 1), f.os.clip_writes);
    try t.expect(f.os.clip_cut);
    try t.expectEqual(@as(usize, 1), f.os.clip.items.len);

    // Another app copied a file: pasted from the OS clipboard.
    const src = try f.path("alpha/outside.txt");
    defer t.allocator.free(src);
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = src, .data = "x" });
    f.ex.clipboard.clear();
    try f.os.setClipboard(&.{src}, false);
    try t.expect(tr.shortcut(.{ .key = 'v', .cmd = true }));
    try f.settle();
    tr.settle(0.3);
    try t.expect(exists(&f, "outside.txt"));
    try t.expect(exists(&f, "alpha/outside.txt"));
}

test "drives, cloud and WSL fill the sidebar; linux:// lists distros" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ex.shared.last_drives_refresh_ms = 0;
    f.ex.refreshDrives();
    try t.expect(f.ex.shared.drives.len >= 2);
    try t.expect(f.ex.shared.wsl.len == 1);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try t.expect(tr.containsText("OneDrive"));
    try f.w.tabs.navigate(app.paths.linux_view, null, .{});
    tr.settle(0.5);
    try t.expect(tr.containsText("Ubuntu"));
}

test "Space opens Quick Look, Right steps, Escape closes" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try seed(&f);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try tr.clickText("beta.txt");
    try t.expect(tr.shortcut(.{ .key = ' ' }));
    tr.settle(0.5);
    const ql = f.w.ui.quick_look orelse return error.NotOpen;
    try t.expectEqualStrings("beta.txt", ql.name);
    try t.expect(tr.shortcut(.{ .key = ui.Shortcut.right }));
    tr.settle(0.5);
    try t.expectEqualStrings("gamma.txt", f.w.ui.quick_look.?.name);
    tr.key(.escape);
    tr.settle(0.5);
    try t.expect(f.w.ui.quick_look == null);
}

test "settings:// shows Settings and Alt+Space opens the launcher" {
    defer theme.reset();
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    h.f.ex.services = h.svc;
    defer h.f.ex.services = null;
    var tr: ui.Tester = undefined;
    try open(&tr, &h.f);
    defer tr.deinit();
    try h.f.w.tabs.openSettings();
    tr.settle(0.5);
    try t.expect(app.paths.isSettingsView(h.f.w.tabs.currentPath()));
    try t.expect(tr.containsText(L.settings.text(.about_tagline)) or tr.containsText(L.settings.text(.sections_general)));
    h.f.ex.prefs.quick_search_enabled = true;
    try t.expect(tr.shortcut(.{ .key = ' ', .alt = true }));
    tr.settle(0.5);
    try t.expect(h.svc.search.launcher.open);
}
