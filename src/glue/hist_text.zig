//! A history record's label in the shown language (`actions.hist*`), for
//! the undo / redo menu items and toasts.
const std = @import("std");
const app = @import("../app/app.zig");
const L = @import("../i18n/i18n.zig").L;
const Allocator = std.mem.Allocator;
const Label = app.history.Label;

/// The label of `l`, allocated in `a`.
pub fn alloc(a: Allocator, l: Label) Allocator.Error![]u8 {
    var nb: [24]u8 = undefined;
    const count = std.fmt.bufPrint(&nb, "{d}", .{l.count}) catch "";
    return switch (l.which) {
        .rename_one => L.actions.alloc(a, .histRenameOne, .{ .from = l.from_name, .to = l.to_name }),
        .batch_rename => L.actions.alloc(a, .histBatchRename, .{ .count = count }),
        .copy_one => L.actions.alloc(a, .histCopyOne, .{ .name = l.to_name }),
        .copy_many => L.actions.alloc(a, .histCopyMany, .{ .count = count }),
        .move_one => L.actions.alloc(a, .histMoveOne, .{ .name = l.to_name }),
        .move_many => L.actions.alloc(a, .histMoveMany, .{ .count = count }),
    };
}

test "labels are localized" {
    const gpa = std.testing.allocator;
    const s = try alloc(gpa, .{ .which = .rename_one, .count = 1, .from_name = "a", .to_name = "b" });
    defer gpa.free(s);
    try std.testing.expectEqualStrings("rename “a” → “b”", s);
    const m = try alloc(gpa, .{ .which = .move_many, .count = 3, .from_name = "", .to_name = "" });
    defer gpa.free(m);
    try std.testing.expectEqualStrings("move 3 items", m);
}
