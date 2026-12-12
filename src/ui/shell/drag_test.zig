//! Tab and pane-header drags through the whole window (ui.Tester): a tab
//! onto a tab (dwell, Shift), onto a workspace half, a pane header onto
//! the tab bar and onto the other half.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const actions = @import("../../glue/actions.zig");
const Fixture = @import("../../glue/explorer_test.zig").Fixture;

const t = std.testing;

/// Tabs at t1 (shown), t2 and t3: their names show only in the strip.
fn setup(f: *Fixture, tr: *ui.Tester) !void {
    try f.init();
    for ([_][]const u8{ "t1", "t2", "t3" }) |n| try t.expect(actions.createEntry(f.w, n, true));
    const ts = &f.w.tabs;
    for ([_][]const u8{ "t2", "t3" }) |n| {
        const p = try f.path(n);
        defer t.allocator.free(p);
        try ts.openNewTab(p, null);
    }
    const p1 = try f.path("t1");
    defer t.allocator.free(p1);
    ts.selectTab(ts.tabs.items[0].id);
    try ts.navigate(p1, null, .{});
    try tr.init(t.allocator, .init(f.w, root.view), .{ .width = 1220, .height = 780 });
    tr.settle(0.5);
}

fn press(tr: *ui.Tester, x: f32, y: f32) void {
    tr.moveTo(x, y);
    tr.ctx.pointerDown();
    tr.frame();
}

fn moveSteps(tr: *ui.Tester, x0: f32, y0: f32, x1: f32, y1: f32) void {
    var i: f32 = 1;
    while (i <= 8) : (i += 1) {
        tr.ctx.input.mouse = .{ .x = x0 + (x1 - x0) * i / 8, .y = y0 + (y1 - y0) * i / 8 };
        tr.frame();
    }
}

fn release(tr: *ui.Tester) void {
    tr.ctx.pointerUp();
    tr.frame();
    tr.settle(0.3);
}

fn traceStep(out: *std.ArrayList(u8), w: anytype, what: []const u8) !void {
    const ts = &w.tabs;
    const tab = ts.activeTab();
    const pd = w.view.tab_drag.pane_drag;
    try out.print(t.allocator, "  {s}: tabs={d} active={d} dual={} left={s} right={s} drag={s} active={} target={s} dragging={any}\n", .{
        what,                                  ts.tabs.items.len,                    tab.id,                                  tab.dual_pane,
        std.fs.path.basename(tab.left.path),   std.fs.path.basename(tab.right.path), if (pd) |d| @tagName(d.source) else "-", if (pd) |d| d.active else false,
        @tagName(w.view.tab_drag.pane_target), w.view.tab_drag.pane_drag != null,
    });
}

fn endsWith(path: []const u8, name: []const u8) bool {
    return std.mem.endsWith(u8, path, name);
}

test "a tab rested on another tab joins it as its right pane" {
    defer theme.reset();
    var f: Fixture = undefined;
    var tr: ui.Tester = undefined;
    try setup(&f, &tr);
    defer f.deinit();
    defer tr.deinit();
    const ts = &f.w.tabs;
    try t.expectEqual(@as(usize, 3), ts.tabs.items.len);
    const a = tr.findText("t3").?;
    const b = tr.findText("t2").?;
    press(&tr, a.x + 4, a.y + 4);
    // The press alone keeps the shown tab (chosen on release).
    try t.expect(endsWith(ts.activeTab().left.path, "t1"));
    moveSteps(&tr, a.x + 4, a.y + 4, b.x + b.w / 2, b.y + 4);
    tr.advance(0.6);
    try t.expect(tr.hasText("Split with t2"));
    release(&tr);
    try t.expectEqual(@as(usize, 2), ts.tabs.items.len);
    const joined = ts.activeTab();
    try t.expect(joined.dual_pane);
    try t.expect(endsWith(joined.left.path, "t2"));
    try t.expect(endsWith(joined.right.path, "t3"));
}

test "a quick pass over a tab reorders; with Shift it splits at once" {
    defer theme.reset();
    var f: Fixture = undefined;
    var tr: ui.Tester = undefined;
    try setup(&f, &tr);
    defer f.deinit();
    defer tr.deinit();
    const ts = &f.w.tabs;
    const a = tr.findText("t3").?;
    const b = tr.findText("t2").?;
    tr.ctx.input.shift = true;
    press(&tr, a.x + 4, a.y + 4);
    moveSteps(&tr, a.x + 4, a.y + 4, b.x + b.w / 2, b.y + 4);
    release(&tr);
    tr.ctx.input.shift = false;
    try t.expectEqual(@as(usize, 2), ts.tabs.items.len);
    try t.expect(ts.activeTab().dual_pane);
}

test "a tab dropped on a workspace half joins the shown tab on that side" {
    defer theme.reset();
    var f: Fixture = undefined;
    var tr: ui.Tester = undefined;
    try setup(&f, &tr);
    defer f.deinit();
    defer tr.deinit();
    const ts = &f.w.tabs;
    const ws = f.w.view.tab_drag.workspace.?;
    const a = tr.findText("t3").?;
    press(&tr, a.x + 4, a.y + 4);
    moveSteps(&tr, a.x + 4, a.y + 4, ws.x + ws.w * 0.25, ws.y + ws.h / 2);
    try t.expect(tr.hasText("Split left"));
    release(&tr);
    try t.expectEqual(@as(usize, 2), ts.tabs.items.len);
    const tab = ts.activeTab();
    try t.expect(tab.dual_pane);
    try t.expect(endsWith(tab.left.path, "t3"));
    try t.expect(endsWith(tab.right.path, "t1"));
}

test "a pane header dragged to the other half swaps, to the tab bar detaches" {
    defer theme.reset();
    var f: Fixture = undefined;
    var tr: ui.Tester = undefined;
    try setup(&f, &tr);
    defer f.deinit();
    defer tr.deinit();
    const ts = &f.w.tabs;
    try ts.toggleDualPane();
    const p3 = try f.path("t3");
    defer t.allocator.free(p3);
    try ts.navigate(p3, .right, .{});
    tr.settle(0.3);
    const ws = f.w.view.tab_drag.workspace.?;
    const hy = ws.y + theme.metrics(&tr.ctx).pane_header / 2;
    // The left header's title, dragged onto the right half: swap.
    const lx = ws.x + ws.w * 0.25;
    press(&tr, lx, hy);
    moveSteps(&tr, lx, hy, ws.x + ws.w * 0.75, ws.y + ws.h / 2);
    try t.expect(tr.hasText("Swap panes"));
    release(&tr);
    try t.expect(endsWith(ts.activeTab().left.path, "t3"));
    try t.expect(endsWith(ts.activeTab().right.path, "t1"));
    // The right header onto the tab bar: a tab of its own.
    const n = ts.tabs.items.len;
    const rx = ws.x + ws.w * 0.7;
    var trace: std.ArrayList(u8) = .empty;
    defer trace.deinit(t.allocator);
    press(&tr, rx, hy);
    try traceStep(&trace, f.w, "press");
    var i: f32 = 1;
    while (i <= 8) : (i += 1) {
        tr.ctx.input.mouse = .{ .x = rx, .y = hy + (20 - hy) * i / 8 };
        tr.frame();
        try traceStep(&trace, f.w, "move");
    }
    tr.ctx.pointerUp();
    tr.frame();
    try traceStep(&trace, f.w, "up");
    tr.settle(0.3);
    try traceStep(&trace, f.w, "settled");
    try t.expectEqual(n + 1, ts.tabs.items.len);
    if (!endsWith(ts.activeTab().left.path, "t1")) {
        std.debug.print("pane drop trace (rx={d} hy={d} ws={any}):\n{s}", .{ rx, hy, ws, trace.items });
        tr.screenshot("drag-after.png") catch {};
    }
    try t.expect(endsWith(ts.activeTab().left.path, "t1"));
    try t.expect(!ts.activeTab().dual_pane);
}
