//! ui.Tester tests of the virtual list.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const icons = @import("../icons.zig");
const vlist = @import("virtual_list.zig");

const testing = std.testing;

const Demo = struct {
    gpa: std.mem.Allocator,
    list: vlist.State = .{},
    sel: vlist.Selection = .{},
    count: usize = 100_000,
    mode: vlist.Mode = .rows,
    groups: [3]vlist.Group = .{
        .{ .label = "Folders", .start = 0, .count = 4 },
        .{ .label = "Documents", .start = 4, .count = 6 },
        .{ .label = "Pictures", .start = 10, .count = 30 },
    },
    grouped: bool = false,
    activated: ?usize = null,
    built: usize = 0,

    fn view(d: *Demo, c: *ui.Context) void {
        d.sel.resize(d.gpa, d.count) catch {};
        var vl = vlist.begin(c, &d.list, .{
            .count = d.count,
            .mode = d.mode,
            .groups = if (d.grouped) &d.groups else &.{},
            .cell_width = 100,
            .cell_height = 100,
            .selection = &d.sel,
        });
        d.built = 0;
        while (vl.next()) |item| {
            d.built += 1;
            ui.text(c, c.print("item {d}", .{item.index}), .{ .size = 12 });
        }
        const r = vl.end();
        r.apply(&d.sel, &d.list);
        if (r.activated) |i| d.activated = i;
        if (r.header_toggled) |g| d.groups[g].collapsed = !d.groups[g].collapsed;
    }
};

fn center(r: ui.Rect) [2]f32 {
    return .{ r.x + r.w / 2, r.y + r.h / 2 };
}

test "100k rows build a screenful; clicks and shift select" {
    var d: Demo = .{ .gpa = testing.allocator };
    defer d.sel.deinit(testing.allocator);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    t.frame();
    try testing.expect(d.built < 30);
    try t.clickText("item 2");
    try testing.expect(d.sel.isSelected(2));
    const p = center(t.findText("item 5").?);
    t.ctx.input.shift = true;
    t.click(p[0], p[1]);
    t.ctx.input.shift = false;
    try testing.expectEqual(@as(usize, 4), d.sel.count());
    // Clicking blank space below nothing is impossible here; Ctrl toggles.
    t.ctx.input.ctrl = true;
    try t.clickText("item 3");
    t.ctx.input.ctrl = false;
    try testing.expect(!d.sel.isSelected(3));
}

test "keys move the cursor and reveal it" {
    var d: Demo = .{ .gpa = testing.allocator };
    defer d.sel.deinit(testing.allocator);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 400, .height = 300 });
    defer t.deinit();
    try t.clickText("item 0");
    t.key(.down);
    t.key(.down);
    try testing.expectEqual(@as(?usize, 2), d.list.cursor);
    try testing.expect(d.sel.isSelected(2) and !d.sel.isSelected(0));
    t.key(.end);
    t.frame();
    try testing.expectEqual(@as(?usize, 99_999), d.list.cursor);
    try testing.expect(t.hasText("item 99999"));
    t.key(.enter);
    try testing.expectEqual(@as(?usize, 99_999), d.activated);
    try testing.expect(t.shortcut(.{ .key = 'a', .cmd = true }));
    t.frame();
    try testing.expectEqual(@as(usize, 100_000), d.sel.count());
}

test "a grid has columns by width and moves by them" {
    var d: Demo = .{ .gpa = testing.allocator, .count = 50, .mode = .grid };
    defer d.sel.deinit(testing.allocator);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 440, .height = 300 });
    defer t.deinit();
    t.frame();
    try testing.expectEqual(@as(usize, 4), d.list.geometry.cols);
    try t.clickText("item 1");
    t.key(.down);
    try testing.expectEqual(@as(?usize, 5), d.list.cursor);
    t.key(.right);
    try testing.expectEqual(@as(?usize, 6), d.list.cursor);
    const r1 = t.findText("item 1").?;
    const r5 = t.findText("item 5").?;
    try testing.expectApproxEqAbs(r1.x + r1.w / 2, r5.x + r5.w / 2, 0.5);
    try testing.expect(r5.y > r1.y + 90);
    t.resize(700, 300);
    t.frame();
    try testing.expectEqual(@as(usize, 6), d.list.geometry.cols);
}

test "group headers collapse their items" {
    icons.install();
    var d: Demo = .{ .gpa = testing.allocator, .count = 40, .grouped = true };
    defer d.sel.deinit(testing.allocator);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&d, Demo.view), .{ .width = 400, .height = 400 });
    defer t.deinit();
    try testing.expect(t.hasText("Documents"));
    try testing.expect(t.hasText("item 5"));
    try t.clickText("Documents");
    try testing.expect(d.groups[1].collapsed);
    t.frame();
    try testing.expect(!t.hasText("item 5"));
    try testing.expect(t.hasText("item 10"));
    // A blank click clears the selection.
    try t.clickText("item 11");
    try testing.expectEqual(@as(usize, 1), d.sel.count());
}
