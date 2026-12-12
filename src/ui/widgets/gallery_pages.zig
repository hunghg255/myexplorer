//! The gallery's other pages: the grid with group headers and a marquee,
//! Miller columns, the treemap, and menus with the feedback visuals.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");
const vlist = @import("virtual_list.zig");
const marquee = @import("marquee.zig");
const miller = @import("miller.zig");
const treemap = @import("treemap.zig");
const menu_row = @import("menu_row.zig");
const feedback = @import("feedback.zig");
const Entry = @import("gallery.zig").Entry;

pub const Pages = struct {
    list: vlist.State = .{},
    sel: vlist.Selection = .{},
    marquee: marquee.State = .{},
    groups: [2]vlist.Group = .{
        .{ .label = "Folders", .start = 0, .count = 4 },
        .{ .label = "Files", .start = 4, .count = 12 },
    },
    miller: miller.State = .{},
    miller_cols: [4]miller.Column = .{ .{ .count = 6, .selected = 3 }, .{ .count = 5, .selected = 1 }, .{ .count = 8, .selected = 2 }, .{ .count = 7 } },
    miller_n: usize = 4,
    depth: u8 = 2,
    tree_clicked: ?[]const u8 = null,
    menu: ui.OverlayState = .{ .open = true },
    tag_on: [6]bool = .{ false, true, false, false, true, false },
    progress: f32 = 0.42,

    pub fn deinit(p: *Pages, gpa: std.mem.Allocator) void {
        p.sel.deinit(gpa);
        p.marquee.deinit();
    }

    pub fn grid(p: *Pages, c: *ui.Context, entries: []const Entry) void {
        const th = c.theme;
        p.sel.resize(c.gpa, entries.len) catch {};
        _ = c.open(.{ .width = .fill, .height = .fill, .background = th.surface }, "grid-page");
        defer c.end();
        var vl = vlist.begin(c, &p.list, .{ .count = entries.len, .mode = .grid, .groups = &p.groups, .cell_width = 116, .cell_height = 116, .padding = .all(12), .selection = &p.sel });
        while (vl.next()) |item| {
            const e = entries[item.index];
            const fi = icons.forFile(e.name, e.is_dir, e.kind);
            _ = c.open(.{ .height = .{ .px = 60 }, .justify = .center }, null);
            icons.withGitBadge(c, fi.name, .{ .size = 48, .tone = fi.tone }, e.git);
            c.end();
            _ = c.open(.{ .direction = .row, .gap = 4, .align_items = .center }, null);
            icons.tagDots(c, e.tags, 8);
            common.fitText(c, e.name, .{ .size = theme.fontSize(c, 12) }, 96);
            c.end();
        }
        var r = vl.end();
        _ = marquee.update(c, &p.marquee, &p.list, &p.sel, &r, .{});
        r.apply(&p.sel, &p.list);
        if (r.header_toggled) |g| p.groups[g].collapsed = !p.groups[g].collapsed;
        marquee.draw(c, &p.marquee, &p.list);
    }

    pub fn millerPage(p: *Pages, c: *ui.Context) void {
        const th = c.theme;
        const names = [_][]const []const u8{
            &.{ "Desktop", "Documents", "Downloads", "Projects", "Pictures", "Music" },
            &.{ "archive", "myexplorer", "velofiles", "zig", "notes" },
            &.{ "assets", "docs", "src", "tests", "tools", "build.zig", "README.md", "LICENSE" },
            &.{ "app", "core", "ui", "i18n", "platform", "main.zig", "tests.zig" },
        };
        _ = c.open(.{ .width = .fill, .height = .fill, .background = th.surface }, "miller-page");
        defer c.end();
        var m = miller.begin(c, &p.miller, p.miller_cols[0..p.miller_n], .{});
        while (m.nextColumn()) |ci| while (m.next()) |row| {
            const name = names[ci][row];
            const dir = std.mem.indexOfScalar(u8, name, '.') == null and !std.mem.eql(u8, name, "LICENSE");
            const fi = icons.forFile(name, dir, .code);
            icons.icon(c, fi.name, .{ .size = 15, .tone = fi.tone });
            ui.text(c, name, .{ .size = theme.fontSize(c, 13) });
            if (dir) {
                ui.spacer(c);
                icons.icon(c, "chevron-right", .{ .size = 12, .tone = .muted });
            }
        };
        const r = m.end();
        if (r.select) |s| {
            p.miller_cols[s.column].selected = s.row;
            p.miller_n = @min(s.column + 2, p.miller_cols.len);
        }
        if (r.back) |ci| p.miller_n = ci + 1;
    }

    pub fn treemapPage(p: *Pages, c: *ui.Context) void {
        const th = c.theme;
        _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(12), .gap = 8, .background = th.surface }, "treemap-page");
        defer c.end();
        _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center }, null);
        ui.text(c, "Disk usage", .{ .size = theme.fontSize(c, 15), .weight = .semibold });
        ui.text(c, "C:\\Users\\alice", .{ .size = theme.fontSize(c, 12), .color = th.muted });
        c.end();
        const r = treemap.treemap(c, &treemap.demo_tree, .{ .depth = p.depth });
        if (r.clicked) |n| p.tree_clicked = n.label;
    }

    pub fn feedbackPage(p: *Pages, c: *ui.Context) void {
        const th = c.theme;
        _ = c.open(.{ .width = .fill, .height = .fill, .background = th.background }, "feedback-page");
        defer c.end();
        _ = c.open(.{ .width = .fill, .grow = 1, .padding = .all(16), .gap = 12 }, null);
        {
            _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center }, null);
            const b = ui.button(c, "Tag", .{});
            if (b.clicked) p.menu.toggle();
            if (menu_row.surface(c, &p.menu, b, .{})) |panel| {
                defer panel.end();
                _ = menu_row.row(c, "Cut", .{ .icon = "scissors", .shortcut = "Ctrl+X" });
                _ = menu_row.row(c, "Copy", .{ .icon = "copy", .shortcut = "Ctrl+C" });
                _ = menu_row.row(c, "Paste", .{ .icon = "clipboard-paste", .shortcut = "Ctrl+V", .disabled = true });
                menu_row.separator(c);
                menu_row.heading(c, "Tags");
                const names = [_][]const u8{ "Red", "Orange", "Yellow", "Green", "Blue", "Purple" };
                for (names, 0..) |n, i| {
                    c.next_key_int = i;
                    if (menu_row.row(c, n, .{ .dot = theme.tag_colors[i], .checked = p.tag_on[i] })) p.tag_on[i] = !p.tag_on[i];
                }
                menu_row.separator(c);
                _ = menu_row.row(c, "Open with", .{ .icon = "app-window", .submenu = true });
                _ = menu_row.row(c, "Move to Recycle Bin", .{ .icon = "trash-2", .shortcut = "Del", .danger = true });
            }
            c.end();
        }
        c.end();
        feedback.dragGhost(c, .{ .label = "screenshot.png", .icon = "file-image", .icon_tone = .media, .count = 3, .copy = true, .hint = "Copy to Documents", .at = .{ .x = 300, .y = 90 } });
        _ = feedback.toastStack(c, &.{ .{ .message = "Copied 3 items to Documents", .kind = .success, .action = "Undo" }, .{ .message = "Could not open C:\\System Volume Information: access is denied.", .kind = .err } }, .{ .bottom = 64 });
        _ = feedback.progressBanner(c, .{ .title = "Copying 3 items to Documents", .detail = "18.2 MB of 43.0 MB", .progress = p.progress, .pausable = true });
    }
};
