//! The gallery driven by ui.Tester: every page builds and answers, in
//! light, dark and dark gray; with MYEXPLORER_WIDGET_SHOTS set, each is
//! written as widgets-<page>-<look>.png there (`shots.zig`).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const gallery = @import("gallery.zig");
const shots = @import("shots.zig");

const testing = std.testing;

fn open(t: *ui.Tester, g: *gallery.Gallery, w: f32, h: f32, dark: bool) !void {
    try t.init(testing.allocator, .init(g, gallery.Gallery.view), .{ .width = w, .height = h, .dark = dark });
}

test "explorer page: tabs, breadcrumb, header, list and selection" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    var t: ui.Tester = undefined;
    try open(&t, &g, 1220, 720, false);
    defer t.deinit();
    t.settle(1);
    try testing.expect(t.hasText("myexplorer"));
    try testing.expect(t.hasText("Date modified"));
    try t.clickText("README.md");
    try testing.expect(g.sel.isSelected(6));
    try t.clickText("Users");
    try testing.expectEqual(@as(?usize, 1), g.navigated);
    try t.clickText("Downloads");
    try testing.expectEqual(@as(usize, 2), g.active_tab);
    try t.clickText("Size");
    try testing.expectEqual(@as(usize, 3), g.sort.?.column);
    try t.clickText("build.zig");
    t.settle(1);
    try shots.snap(&t, "explorer-light");
}

test "explorer page in dark and dark gray, accents and compact rows" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    g.look = theme.build(.{ .preference = .dark, .accent = .purple });
    var t: ui.Tester = undefined;
    try open(&t, &g, 1220, 720, true);
    defer t.deinit();
    try t.clickText("package.json");
    t.settle(1);
    try testing.expect(t.ctx.theme.dark);
    try testing.expectEqual(ui.Color.hex(0xa78bfa), t.ctx.theme.accent);
    try shots.snap(&t, "explorer-dark");
    g.look = theme.build(.{ .preference = .dark_gray, .accent = .green, .density = .compact, .font_size = 13 });
    t.settle(1);
    try testing.expectEqual(ui.Color.hex(0x26282c), t.ctx.theme.background);
    try shots.snap(&t, "explorer-darkgray");
}

test "breadcrumb edit mode with suggestions" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    var t: ui.Tester = undefined;
    try open(&t, &g, 1220, 520, false);
    defer t.deinit();
    t.frame();
    g.crumbs.startEdit("C:\\Users\\alice\\Projects\\myexplorer");
    t.settle(1);
    try testing.expect(t.hasText("Folders and drives"));
    try shots.snap(&t, "breadcrumb-edit");
    t.key(.escape);
    try testing.expect(!g.crumbs.editing);
}

test "grid page: groups, marquee" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    g.page = .grid;
    var t: ui.Tester = undefined;
    try open(&t, &g, 900, 560, false);
    defer t.deinit();
    t.settle(1);
    try testing.expect(t.hasText("Folders"));
    try testing.expect(g.p.list.geometry.cols >= 6);
    // A marquee from the empty right part of the first row.
    t.ctx.input.mouse = .{ .x = 860, .y = 110 };
    t.ctx.updateHot();
    t.ctx.pointerDown();
    t.frame();
    t.ctx.input.mouse = .{ .x = 150, .y = 330 };
    t.frame();
    t.frame();
    try shots.snap(&t, "grid-marquee");
    try testing.expect(g.p.sel.count() >= 4);
    t.ctx.pointerUp();
    t.frame();
    try testing.expect(!g.p.marquee.active);
}

test "miller page" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    g.page = .miller;
    var t: ui.Tester = undefined;
    try open(&t, &g, 900, 420, false);
    defer t.deinit();
    t.settle(2);
    try testing.expect(t.hasText("main.zig"));
    try shots.snap(&t, "miller");
    try t.clickText("velofiles");
    try testing.expectEqual(@as(?usize, 2), g.p.miller_cols[1].selected);
    try testing.expectEqual(@as(usize, 3), g.p.miller_n);
}

test "treemap page, light and dark" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    g.page = .treemap;
    var t: ui.Tester = undefined;
    try open(&t, &g, 900, 560, false);
    defer t.deinit();
    t.settle(1);
    try t.clickText("Steam");
    try testing.expectEqualStrings("Steam", g.p.tree_clicked.?);
    const v = t.findText("Videos").?;
    t.moveTo(v.x + 20, v.y + 60);
    t.settle(1);
    try shots.snap(&t, "treemap-light");
    g.look = theme.build(.{ .preference = .dark });
    g.p.depth = 3;
    t.settle(1);
    try shots.snap(&t, "treemap-dark");
}

test "feedback page: menu, toasts, banner, ghost" {
    var g = gallery.Gallery.init(testing.allocator);
    defer g.deinit();
    defer theme.reset();
    g.page = .feedback;
    var t: ui.Tester = undefined;
    try open(&t, &g, 900, 560, false);
    defer t.deinit();
    t.settle(1);
    try testing.expect(t.hasText("Ctrl+X"));
    try testing.expect(t.hasText("screenshot.png"));
    try testing.expect(t.hasText("Copying 3 items to Documents"));
    try shots.snap(&t, "feedback-light");
    try t.clickText("Yellow");
    try testing.expect(g.p.tag_on[2]);
    g.look = theme.build(.{ .preference = .dark, .accent = .orange });
    g.p.menu.open = true;
    t.settle(1);
    try shots.snap(&t, "feedback-dark");
}
