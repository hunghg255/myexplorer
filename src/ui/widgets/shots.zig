//! Screenshots of widget views for looking at them: written only when the
//! environment names a directory (`MYEXPLORER_WIDGET_SHOTS=/tmp/x`), so
//! tests touch no files otherwise.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;

/// Writes `<dir>/widgets-<name>.png` of the tester's last frame when the
/// environment asks for it.
pub fn snap(t: *ui.Tester, name: []const u8) !void {
    const gpa = std.testing.allocator;
    const dir = std.testing.environ.getAlloc(gpa, "MYEXPLORER_WIDGET_SHOTS") catch return;
    defer gpa.free(dir);
    if (dir.len == 0) return;
    const path = try gpa.print("{s}/widgets-{s}.png", .{ dir, name });
    defer gpa.free(path);
    try t.screenshot(path);
}
