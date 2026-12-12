//! Localized titles and icons of pane paths (folders and virtual views),
//! shared by the tab strip, the breadcrumb, the sidebar and pane headers.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const tabs_ops = @import("../../app/tabs_ops.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;

pub fn tagName(c: app.tags.Color) []const u8 {
    return switch (c) {
        .red => L.tags.text(.red),
        .orange => L.tags.text(.orange),
        .yellow => L.tags.text(.yellow),
        .green => L.tags.text(.green),
        .blue => L.tags.text(.blue),
        .purple => L.tags.text(.purple),
    };
}

/// A pane title as shown (frame memory where formatted).
pub fn title(c: *ui.Context, t: tabs_ops.PaneTitle) []const u8 {
    return switch (t) {
        .folder => |f| if (f.len > 0) f else "/",
        .settings => L.common.text(.settings),
        .trash => L.common.text(.recycleBin),
        .linux => L.sidebar.text(.wsl),
        .home => L.common.text(.home),
        .tag => |name| if (app.tags.colorFromPath(c.print("{s}{s}", .{ app.paths.tag_prefix, name }))) |col| tagName(col) else name,
        .disktree => |name| L.tabs.t(c, .diskTreePrefix, .{ .name = name }),
    };
}

pub fn pathTitle(c: *ui.Context, path: []const u8) []const u8 {
    return title(c, tabs_ops.paneTitle(path));
}

pub const Look = struct { icon: []const u8, tone: icons.Tone };

pub fn look(path: []const u8) Look {
    return switch (tabs_ops.paneTitle(path)) {
        .settings => .{ .icon = "settings", .tone = .primary },
        .trash => .{ .icon = "trash-2", .tone = .muted },
        .linux => .{ .icon = "linux", .tone = .primary },
        .home => .{ .icon = "home", .tone = .primary },
        .tag => .{ .icon = "tag", .tone = .primary },
        .disktree => .{ .icon = "chart-pie", .tone = .primary },
        .folder => if (app.paths.isArchiveView(path))
            .{ .icon = "file-archive", .tone = .archive }
        else if (isDriveRoot(path))
            .{ .icon = "hard-drive", .tone = .muted }
        else
            .{ .icon = "folder", .tone = .folder },
    };
}

pub fn isDriveRoot(path: []const u8) bool {
    const t = std.mem.trimEnd(u8, path, "\\/");
    return (t.len == 2 and t[1] == ':') or t.len == 0;
}

pub fn shortcutLabel(comptime mac: []const u8) []const u8 {
    return ui.keys.label(mac);
}
