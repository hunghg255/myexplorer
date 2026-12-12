//! Details pane (right): the chosen entry's facts (kind, size, modified,
//! path), the count and size of several, or the folder's contents.
const std = @import("std");
const quicklook = @import("../quicklook/quicklook.zig");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const labels = @import("../shell/labels.zig");
const entry = @import("entry.zig");
const select = @import("select.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;

pub fn view(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    const ts = &w.tabs;
    const id = ts.activePane();
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(16), .gap = 12, .scroll = true, .background = tk.sidebar_bg }, "details-pane");
    defer c.end();
    const chosen = select.chosen(w, c, id);
    const path = ts.paneState(id).path;
    if (chosen.len == 1) return one(w, c, chosen[0]);
    if (chosen.len > 1) {
        var bytes: u64 = 0;
        for (chosen) |e| bytes += if (e.is_dir) (if (w.ex.sizes.sizeFor(e.path, e.modified_ms)) |s| s.bytes else 0) else e.size;
        big(c, "copy", .primary, L.statusBar.t(c, .selectedCount, .{ .count = c.print("{d}", .{chosen.len}) }));
        var b: [32]u8 = undefined;
        fact(c, L.common.text(.size), app.format.bytes(&b, bytes));
        for (chosen[0..@min(chosen.len, 8)], 0..) |e, i| {
            c.next_key_int = i;
            const fi = entry.icon(e);
            _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center }, null);
            icons.icon(c, fi.name, .{ .size = 14, .tone = fi.tone });
            common.fitText(c, e.name, .{ .size = theme.fontSize(c, 12) }, 200);
            c.end();
        }
        if (chosen.len > 8) ui.text(c, L.detailsPane.t(c, .moreSelected, .{ .count = c.print("{d}", .{chosen.len - 8}) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
        return;
    }
    // The folder itself.
    const lk = labels.look(path);
    big(c, lk.icon, lk.tone, labels.pathTitle(c, path));
    ui.text(c, L.detailsPane.text(.currentFolder), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    if (app.paths.isNonDirectoryPath(path)) return;
    var folders: usize = 0;
    var files: usize = 0;
    var bytes: u64 = 0;
    for (ts.visibleEntries(id)) |e| if (e.is_dir) {
        folders += 1;
    } else {
        files += 1;
        bytes += e.size;
    };
    fact(c, L.detailsPane.text(.contents), L.detailsPane.t(c, .contentsValue, .{ .folders = c.print("{d}", .{folders}), .files = c.print("{d}", .{files}) }));
    var b: [32]u8 = undefined;
    fact(c, L.detailsPane.text(.filesTotalSize), app.format.bytes(&b, bytes));
    fact(c, L.common.text(.path), path);
}

fn one(w: *Win, c: *ui.Context, e: fs.FileEntry) void {
    if (!e.is_dir) {
        // A preview of the file (Quick Look's panel), above its facts.
        quicklook.panel(c, &w.ql_panel, e);
    } else {
        const fi = entry.icon(e);
        _ = c.open(.{ .width = .fill, .height = .{ .px = 120 }, .align_items = .center, .justify = .center, .radius = 10, .background = c.theme.surface }, null);
        icons.icon(c, fi.name, .{ .size = 64, .tone = fi.tone });
        c.end();
    }
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 15), .weight = .semibold, .wrap = true });
    fact(c, L.common.text(.type), entry.kindText(c, e));
    fact(c, L.common.text(.size), entry.sizeText(w, c, e));
    fact(c, L.common.text(.dateModified), entry.dateText(w, c, e));
    fact(c, L.common.text(.path), e.path);
    const tags = entry.tagColors(w, c, e.path);
    if (tags.len > 0) {
        _ = c.open(.{ .direction = .row, .gap = 6, .align_items = .center }, null);
        ui.text(c, L.common.text(.tags), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted });
        icons.tagDots(c, tags, 10);
        c.end();
    }
    _ = c.open(.{ .direction = .row, .gap = 8, .padding = .{ .top = 4 } }, null);
    if (ui.button(c, L.common.text(.open), .{ .size = 13, .variant = .primary }).clicked) glue.actions.openEntry(w, e, null);
    if (ui.button(c, L.common.text(.copyPath), .{ .size = 13 }).clicked) w.ex.copyText(e.path);
    c.end();
}

fn big(c: *ui.Context, icon: []const u8, tone: icons.Tone, title: []const u8) void {
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    icons.icon(c, icon, .{ .size = 28, .tone = tone });
    ui.text(c, title, .{ .size = theme.fontSize(c, 15), .weight = .semibold, .wrap = true });
    c.end();
}

fn fact(c: *ui.Context, label: []const u8, value: []const u8) void {
    _ = c.open(.{ .width = .fill, .gap = 2 }, null);
    ui.text(c, label, .{ .size = theme.fontSize(c, 11), .weight = .medium, .color = c.theme.muted });
    ui.text(c, value, .{ .size = theme.fontSize(c, 13), .wrap = true });
    c.end();
}
