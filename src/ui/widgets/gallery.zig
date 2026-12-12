//! A gallery of the app's widgets, as an explorer window would put them
//! together: the tab strip, the address bar's breadcrumb, a resizable
//! sidebar, the details list with its header, the grid with a marquee,
//! Miller columns, a treemap and the feedback visuals. `gallery_test.zig`
//! drives it and snapshots each page. Sample data only; strings here are
//! demo content, not the app's (which come from the i18n catalog).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("common.zig");
const tab_strip = @import("tab_strip.zig");
const breadcrumb = @import("breadcrumb.zig");
const split = @import("split.zig");
const columns_header = @import("columns_header.zig");
const vlist = @import("virtual_list.zig");
const marquee = @import("marquee.zig");
const menu_row = @import("menu_row.zig");
const pages = @import("gallery_pages.zig");

pub const Page = enum { explorer, grid, miller, treemap, feedback };

pub const Entry = struct {
    name: []const u8,
    kind: icons.Kind,
    is_dir: bool = false,
    size: []const u8 = "",
    modified: []const u8 = "2026-12-01 09:30",
    type_name: []const u8 = "",
    git: ?icons.GitStatus = null,
    tags: []const theme.TagColor = &.{},
};

pub const sample = [_]Entry{
    .{ .name = "src", .kind = .folder, .is_dir = true, .type_name = "File folder", .git = .modified },
    .{ .name = "docs", .kind = .folder, .is_dir = true, .type_name = "File folder", .git = .clean },
    .{ .name = "assets", .kind = .folder, .is_dir = true, .type_name = "File folder", .tags = &.{.blue} },
    .{ .name = "third_party", .kind = .folder, .is_dir = true, .type_name = "File folder", .git = .ignored },
    .{ .name = "build.zig", .kind = .code, .size = "2.1 KB", .type_name = "Zig source", .git = .modified },
    .{ .name = "build.zig.zon", .kind = .code, .size = "412 B", .type_name = "ZON file" },
    .{ .name = "README.md", .kind = .document, .size = "6.8 KB", .type_name = "Markdown", .tags = &.{ .green, .purple } },
    .{ .name = "package.json", .kind = .code, .size = "1.2 KB", .type_name = "JSON file", .git = .added },
    .{ .name = "screenshot.png", .kind = .image, .size = "842 KB", .type_name = "PNG image", .git = .untracked },
    .{ .name = "demo.mp4", .kind = .video, .size = "48.3 MB", .type_name = "MP4 video" },
    .{ .name = "theme.mp3", .kind = .audio, .size = "3.9 MB", .type_name = "MP3 audio" },
    .{ .name = "release.zip", .kind = .archive, .size = "12.4 MB", .type_name = "ZIP archive", .tags = &.{.red} },
    .{ .name = "setup.ps1", .kind = .file, .size = "3.3 KB", .type_name = "PowerShell", .git = .conflict },
    .{ .name = "config.toml", .kind = .file, .size = "740 B", .type_name = "TOML file" },
    .{ .name = "data.csv", .kind = .file, .size = "220 KB", .type_name = "CSV file" },
    .{ .name = "notes.txt", .kind = .document, .size = "1.1 KB", .type_name = "Text file" },
};

pub const Gallery = struct {
    gpa: std.mem.Allocator,
    page: Page = .explorer,
    look: theme.Active = theme.build(.{ .preference = .light }),
    // Explorer.
    strip: tab_strip.State = .{},
    tabs: [6]tab_strip.Tab = .{
        .{ .title = "Home", .icon = "home", .tone = .primary, .pinned = true, .key = 1 },
        .{ .title = "myexplorer", .key = 2 },
        .{ .title = "Downloads", .key = 3 },
        .{ .title = "Settings", .icon = "settings", .tone = .primary, .key = 4 },
        .{ .title = "Linux", .icon = "linux", .tone = .primary, .key = 5 },
        .{ .title = "Disk usage", .icon = "chart-pie", .tone = .primary, .key = 6 },
    },
    tab_count: usize = 4,
    active_tab: usize = 1,
    crumbs: breadcrumb.State = .{},
    sidebar_w: f32 = 220,
    details_w: f32 = 260,
    details_open: bool = true,
    columns: [4]columns_header.Column = .{
        .{ .title = "Name", .width = 260, .default = 260, .min = 120 },
        .{ .title = "Date modified", .width = 150, .default = 150 },
        .{ .title = "Type", .width = 130, .default = 130 },
        .{ .title = "Size", .width = 90, .default = 90, .alignment = .end },
    },
    sort: ?columns_header.Sort = .{ .column = 0 },
    list: vlist.State = .{},
    sel: vlist.Selection = .{},
    marquee: marquee.State = .{},
    view_mode: usize = 0,
    // Other pages.
    p: pages.Pages = .{},
    // What the tests read.
    navigated: ?usize = null,
    opened: ?usize = null,

    pub fn init(gpa: std.mem.Allocator) Gallery {
        icons.install();
        return .{ .gpa = gpa };
    }

    pub fn deinit(g: *Gallery) void {
        g.sel.deinit(g.gpa);
        g.marquee.deinit();
        g.p.deinit(g.gpa);
    }

    pub fn view(g: *Gallery, c: *ui.Context) void {
        theme.apply(c, &g.look);
        const tk = theme.tokens(c);
        ui.column(c, .{ .width = .fill, .height = .fill, .background = c.theme.background });
        defer ui.end(c);
        g.titleBar(c);
        switch (g.page) {
            .explorer => g.explorer(c),
            .grid => g.p.grid(c, &sample),
            .miller => g.p.millerPage(c),
            .treemap => g.p.treemapPage(c),
            .feedback => g.p.feedbackPage(c),
        }
        _ = tk;
    }

    fn titleBar(g: *Gallery, c: *ui.Context) void {
        _ = c.open(.{ .direction = .row, .width = .fill, .align_items = .center }, "title");
        defer c.end();
        _ = c.open(.{ .padding = .{ .left = 8, .top = 6 } }, null);
        _ = common.iconButton(c, "panel-left", .{ .size = 28, .icon_size = 16, .selected = true, .label = "Toggle sidebar" });
        c.end();
        const r = tab_strip.tabStrip(c, &g.strip, g.tabs[0..g.tab_count], g.active_tab, .{});
        if (r.selected) |i| g.active_tab = i;
        if (r.new_tab and g.tab_count < g.tabs.len) {
            g.tab_count += 1;
            g.active_tab = g.tab_count - 1;
        }
        if (r.closed) |i| if (g.tab_count > 1) {
            std.mem.copyForwards(tab_strip.Tab, g.tabs[i .. g.tab_count - 1], g.tabs[i + 1 .. g.tab_count]);
            g.tab_count -= 1;
            g.active_tab = @min(g.active_tab, g.tab_count - 1);
        };
        // Room for the window's caption buttons.
        _ = c.leaf(.{ .width = .{ .px = 138 } }, .none, null);
    }

    fn addressBar(g: *Gallery, c: *ui.Context) void {
        const th = c.theme;
        _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = theme.metrics(c).address_bar }, .padding = .xy(8, 6), .gap = 4, .align_items = .center, .background = th.surface }, "address");
        defer c.end();
        _ = common.iconButton(c, "arrow-left", .{ .label = "Back", .shortcut = "Alt+Left" });
        _ = common.iconButton(c, "arrow-right", .{ .label = "Forward", .disabled = true });
        _ = common.iconButton(c, "arrow-up", .{ .label = "Up", .shortcut = "Alt+Up" });
        _ = common.iconButton(c, "refresh-cw", .{ .label = "Refresh", .shortcut = "F5" });
        const segments = [_]breadcrumb.Segment{ .{ .label = "C:", .icon = "hard-drive" }, .{ .label = "Users" }, .{ .label = "alice" }, .{ .label = "Projects" }, .{ .label = "myexplorer" } };
        const r = breadcrumb.breadcrumb(c, &g.crumbs, &segments, .{
            .edit_text = "C:\\Users\\alice\\Projects\\myexplorer",
            .suggestions = if (g.crumbs.editing) &.{ .{ .label = "C:", .path = "C:\\", .icon = "hard-drive", .detail = "120 GB free" }, .{ .label = "Projects", .path = "C:\\Users\\alice\\Projects" }, .{ .label = "Documents", .path = "C:\\Users\\alice\\Documents" } } else &.{},
            .suggestions_header = "Folders and drives",
            .suggestions_hint = "Tab completes, Enter opens",
            .menu_items = &.{ .{ .label = "src" }, .{ .label = "docs" }, .{ .label = "assets" } },
        });
        if (r.navigate) |i| g.navigated = i;
        searchPill(c);
        _ = common.iconButton(c, "columns-2", .{ .label = "Dual pane", .shortcut = "Alt+Shift+P" });
        if (common.iconButton(c, "panel-right", .{ .label = "Details pane", .selected = g.details_open }).clicked) g.details_open = !g.details_open;
    }

    fn explorer(g: *Gallery, c: *ui.Context) void {
        const th = c.theme;
        const tk = theme.tokens(c);
        g.addressBar(c);
        _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
        var sp = split.split(c, &g.sidebar_w, .{ .min = 196, .max = 340, .other_min = 420, .default = 220 });
        sidebar(c);
        sp.second();
        {
            var inner = split.split(c, &g.details_w, .{ .side = .end, .min = 220, .max = 380, .other_min = 260, .collapsed = !g.details_open, .key = "details" });
            g.fileList(c);
            inner.second();
            if (inner.visible) details(c, g);
            _ = inner.end();
        }
        _ = sp.end();
        // The status bar.
        _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = theme.metrics(c).status_bar }, .padding = .xy(12, 0), .gap = 12, .align_items = .center, .background = th.background, .border = tk.sidebar_border }, "status");
        ui.text(c, c.print("{d} items", .{sample.len}), .{ .size = theme.fontSize(c, 12), .color = th.muted });
        if (g.sel.count() > 0) ui.text(c, c.print("{d} selected", .{g.sel.count()}), .{ .size = theme.fontSize(c, 12), .color = th.muted });
        ui.spacer(c);
        _ = c.open(.{ .direction = .row, .gap = 6, .align_items = .center, .padding = .xy(8, 2), .radius = 999, .background = tk.git.clean.alpha(0.12) }, null);
        icons.icon(c, "git-branch", .{ .size = 12, .color = tk.git.clean });
        ui.text(c, "main", .{ .size = theme.fontSize(c, 11), .weight = .medium, .color = tk.git.clean });
        c.end();
        _ = menu_row.segmented(c, &.{ .{ .icon = "list", .tip = "Details" }, .{ .icon = "layout-grid", .tip = "Grid" }, .{ .icon = "columns-3", .tip = "Columns" } }, &g.view_mode);
        c.end();
    }

    fn fileList(g: *Gallery, c: *ui.Context) void {
        const th = c.theme;
        g.sel.resize(g.gpa, sample.len) catch {};
        _ = c.open(.{ .width = .fill, .height = .fill, .background = th.surface }, "files");
        defer c.end();
        const hr = columns_header.header(c, &g.columns, &g.sort, .{ .inset = 8 });
        _ = hr;
        _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
        var vl = vlist.begin(c, &g.list, .{ .count = sample.len, .selection = &g.sel, .padding = .{ .left = 4, .right = 4, .top = 2 }, .row_height = theme.metrics(c).row });
        while (vl.next()) |item| fileRow(c, g, sample[item.index]);
        var r = vl.end();
        _ = marquee.update(c, &g.marquee, &g.list, &g.sel, &r, .{});
        r.apply(&g.sel, &g.list);
        if (r.activated) |i| g.opened = i;
        marquee.draw(c, &g.marquee, &g.list);
    }

    fn fileRow(c: *ui.Context, g: *Gallery, e: Entry) void {
        const th = c.theme;
        const fi = icons.forFile(e.name, e.is_dir, e.kind);
        const st: ui.TextStyle = .{ .size = theme.fontSize(c, 13) };
        // Cells line up with the header: the list's and the row's padding
        // (12) less the header's inset (8) come off the name column.
        _ = c.open(.{ .direction = .row, .width = .fill, .align_items = .center }, null);
        defer c.end();
        _ = c.open(.{ .direction = .row, .width = .{ .px = g.columns[0].width - 4 }, .gap = 8, .align_items = .center }, null);
        icons.withGitBadge(c, fi.name, .{ .size = 15, .tone = fi.tone, .frame = 16 }, e.git);
        common.fitText(c, e.name, st, g.columns[0].width - 60);
        icons.tagDots(c, e.tags, 8);
        c.end();
        cell(c, e.modified, g.columns[1].width, false);
        cell(c, e.type_name, g.columns[2].width, false);
        cell(c, e.size, g.columns[3].width, true);
        _ = th;
    }

    fn cell(c: *ui.Context, s: []const u8, w: f32, end: bool) void {
        _ = c.open(.{ .direction = .row, .width = .{ .px = w }, .padding = .xy(8, 0), .justify = if (end) .end else .start }, null);
        common.fitText(c, s, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted }, w - 16);
        c.end();
    }
};

fn searchPill(c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .width = .{ .px = 200 }, .height = .{ .px = 32 }, .padding = .xy(12, 0), .gap = 8, .align_items = .center, .radius = 999, .background = th.surface, .border = theme.tokens(c).input_border }, "search");
    icons.icon(c, "search", .{ .size = 14, .tone = .muted });
    ui.text(c, "Filter this folder", .{ .size = theme.fontSize(c, 13), .color = th.muted });
    c.end();
}

fn sidebar(c: *ui.Context) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(8), .gap = 2, .background = tk.sidebar_bg }, "sidebar");
    defer c.end();
    navItem(c, "home", "Home", true, .primary);
    _ = c.leaf(.{ .height = .{ .px = 6 } }, .none, null);
    const quick = [_][3][]const u8{ .{ "desktop", "Desktop", "primary" }, .{ "downloads", "Downloads", "success" }, .{ "documents", "Documents", "code" }, .{ "pictures", "Pictures", "archive" }, .{ "music", "Music", "media" }, .{ "videos", "Videos", "destructive" } };
    for (quick, 0..) |q, i| {
        c.next_key_int = i;
        navItem(c, icons.forQuickAccess(q[0]), q[1], false, std.meta.stringToEnum(icons.Tone, q[2]).?);
    }
    menu_row.separator(c);
    menu_row.heading(c, "Tags");
    for ([_]theme.TagColor{ .red, .green, .blue }, 0..) |t, i| {
        c.next_key_int = 100 + i;
        _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 28 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center }, null);
        icons.tagDot(c, t, 8);
        ui.text(c, @tagName(t), .{ .size = theme.fontSize(c, 13) });
        ui.spacer(c);
        ui.text(c, c.print("{d}", .{3 + i * 4}), .{ .size = theme.fontSize(c, 11), .color = th.muted });
        c.end();
    }
    menu_row.separator(c);
    menu_row.heading(c, "This PC");
    navItem(c, "hard-drive", "Local Disk (C:)", false, .muted);
    _ = c.open(.{ .width = .fill, .padding = .{ .left = 34, .right = 10 } }, null);
    @import("feedback.zig").bar(c, 0.72, false);
    c.end();
    navItem(c, "linux", "Linux", false, .default);
    navItem(c, "trash-2", "Recycle Bin", false, .muted);
}

fn navItem(c: *ui.Context, icon: []const u8, label: []const u8, on: bool, tone: icons.Tone) void {
    const tk = theme.tokens(c);
    const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 30 }, .padding = .xy(10, 0), .gap = 10, .align_items = .center, .radius = theme.metrics(c).radius }, null);
    const it = c.interact(box, .{});
    const hover = c.animate(it.id, 0, if (it.hovered) 1 else 0, theme.Motion.speed(theme.Motion.fast));
    if (on) c.node(box).style.background = tk.sidebar_accent else if (hover > 0.01) c.node(box).style.background = tk.hover.alpha(tk.hover.a * hover);
    icons.icon(c, icon, .{ .size = 16, .tone = tone });
    ui.text(c, label, .{ .size = theme.fontSize(c, 13), .weight = if (on) .medium else .regular });
    c.end();
}

fn details(c: *ui.Context, g: *Gallery) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(16), .gap = 10, .background = th.surface }, "details-pane");
    defer c.end();
    const e = sample[g.sel.first() orelse 4];
    const fi = icons.forFile(e.name, e.is_dir, e.kind);
    _ = c.open(.{ .width = .fill, .height = .{ .px = 140 }, .align_items = .center, .justify = .center, .radius = theme.metrics(c).radius_lg, .background = th.background }, null);
    icons.withGitBadge(c, fi.name, .{ .size = 72, .tone = fi.tone }, e.git);
    c.end();
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    ui.text(c, e.type_name, .{ .size = theme.fontSize(c, 12), .color = th.muted });
    icons.tagDots(c, e.tags, 10);
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    for ([_][2][]const u8{ .{ "Size", e.size }, .{ "Modified", e.modified } }, 0..) |kv, i| {
        c.next_key_int = i;
        _ = c.open(.{ .direction = .row, .width = .fill }, null);
        ui.text(c, kv[0], .{ .size = theme.fontSize(c, 12), .color = th.muted });
        ui.spacer(c);
        ui.text(c, if (kv[1].len > 0) kv[1] else "-", .{ .size = theme.fontSize(c, 12) });
        c.end();
    }
}
