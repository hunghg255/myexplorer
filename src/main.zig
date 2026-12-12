//! myexplorer: entry point.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;

const Shell = struct {
    fn view(_: *Shell, c: *ui.Context) void {
        ui.column(c, .{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center });
        defer ui.end(c);
        ui.text(c, "myexplorer", .{ .size = 28, .weight = .bold });
    }
};

pub fn main(init: std.process.Init) !void {
    const app = try myzig.App.create(init, .{ .name = "myexplorer" });
    defer app.destroy();
    var shell: Shell = .{};
    _ = try app.newWindow(.{
        .title = "myexplorer",
        .width = 1200,
        .height = 760,
        .content = .{ .view = .init(&shell, Shell.view) },
    });
    try app.run();
}

test {
    _ = @import("tests.zig");
}
