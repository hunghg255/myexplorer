//! Lucide icons Settings, the launcher and the banners draw that
//! icons.zig does not map. `install()` hands myzig a lookup that asks
//! icons.zig first, then these: call it in place of `icons.install()`.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const icons = @import("icons.zig");

const extra = [_][]const u8{
    "arrow-down-wide-narrow", "circle-alert",  "circle-arrow-down", "circle-check", "circle-slash",
    "clock",                  "cloud-moon",    "cpu",               "eraser",       "files",
    "folder-git-2",           "github",        "history",           "house",        "languages",
    "layers",                 "loader",        "log-in",            "log-out",      "panel-bottom",
    "panels-top-left",        "puzzle",        "radio",             "ruler",        "search-x",
    "shapes",                 "shield-check",  "sparkles",          "square",       "type",
    "user",                   "wand-sparkles",
};

const map = blk: {
    var pairs: [extra.len]struct { []const u8, []const u8 } = undefined;
    for (extra, &pairs) |n, *p| p.* = .{ n, ui.lucide.svg(n) };
    break :blk std.StaticStringMap([]const u8).initComptime(pairs);
};

pub fn lookup(name: []const u8) ?[]const u8 {
    return icons.lookup(name) orelse map.get(name);
}

/// Hands icons.zig's icons and these to myzig: once, before the first frame.
pub fn install() void {
    ui.app_icons.* = lookup;
}

test "the extra icons resolve, and icons.zig's still do" {
    for (extra) |n| try std.testing.expect(lookup(n) != null);
    try std.testing.expect(lookup("folder") != null);
    try std.testing.expect(lookup("no-such-icon") == null);
}
