//! The sidebar inside the window: Home and Recycle Bin navigate.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const Fixture = @import("../../glue/explorer_test.zig").Fixture;

const t = std.testing;

test "sidebar Home opens the home view, dark theme renders" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var tr: ui.Tester = undefined;
    try tr.init(t.allocator, .init(f.w, root.view), .{ .width = 1220, .height = 780, .dark = true });
    defer tr.deinit();
    tr.settle(0.3);
    try t.expect(tr.hasText("Home"));
    const r = tr.findText("Home").?;
    tr.click(r.x + r.w / 2, r.y + r.h / 2);
    tr.settle(0.3);
    try t.expect(app.paths.isNonDirectoryPath(f.w.tabs.currentPath()));
}
