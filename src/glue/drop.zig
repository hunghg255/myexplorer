//! A file drag let go on a target (app/drag_drop rules): transfer into a
//! folder, pin folders, tag, add to the shelf, open folders in tabs.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const actions = @import("actions.zig");
const Win = @import("window.zig").Win;
const dd = app.drag_drop;

/// The drag of `paths` (the real folders among them found in the window's listings).
pub fn fileDrag(w: *Win, a: std.mem.Allocator, paths: []const []const u8, copy: bool, from_sidebar: bool) dd.FileDrag {
    var dirs: std.ArrayList([]const u8) = .empty;
    for (paths) |p| if (isDir(w, p)) dirs.append(a, p) catch {};
    const clean = dd.cleanDirPaths(a, dirs.items) catch &.{};
    return .{ .paths = paths, .dir_paths = clean, .mode = dd.modeFor(copy), .from_sidebar_shortcut = from_sidebar };
}

fn isDir(w: *Win, path: []const u8) bool {
    for (&w.tabs.views) |*v| for (v.visible()) |e| if (std.mem.eql(u8, e.path, path)) return e.is_dir;
    // Sidebar shortcuts are folders.
    return w.ex.prefs.isFavorite(path);
}

pub fn drop(w: *Win, drag: dd.FileDrag, target: dd.Target) void {
    if (!dd.canDrop(drag, target)) return;
    const ex = w.ex;
    switch (dd.dropAction(drag, target)) {
        .none => {},
        .add_to_shelf => {
            var entries: std.ArrayList(fs.FileEntry) = .empty;
            defer entries.deinit(ex.gpa);
            for (drag.paths) |p| if (entryOf(w, p)) |e| entries.append(ex.gpa, e) catch {};
            _ = ex.shelf.addEntries(entries.items, w.id) catch {};
        },
        .pin_folders => {
            for (drag.dir_paths) |p| if (!ex.prefs.isFavorite(p)) {
                _ = ex.prefs.toggleFavorite(p, null) catch {};
            };
            ex.saveNow();
        },
        .open_folders_in_tabs => for (drag.dir_paths) |p| w.tabs.openNewTab(p, null) catch {},
        .tag => |color| {
            _ = ex.tags.addTag(drag.paths, color) catch {};
            ex.saveNow();
        },
        .transfer => |t| actions.dropInto(w, drag.paths, t.dest, t.mode == .copy),
    }
    ex.redraw();
}

fn entryOf(w: *Win, path: []const u8) ?fs.FileEntry {
    for (&w.tabs.views) |*v| for (v.visible()) |e| if (std.mem.eql(u8, e.path, path)) return e;
    return null;
}
