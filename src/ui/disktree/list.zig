//! The DiskTree list panel: Items / Largest files / Most files tabs, the
//! filter (name or .ext) with the category pills, and the rows. A folder
//! row drills in on click; a file row reveals it on double click; right
//! click opens the context menu. With a filter, the subtree's matching
//! files replace the tab's rows.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const dt = @import("../../core/disktree/disktree.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const root = @import("disktree.zig");
const Win = glue.Win;
const Session = glue.disktree_state.Session;

const pills = [_]dt.Category{ .media, .code, .archive, .document, .app, .other };

fn catLabel(cat: dt.Category) []const u8 {
    return switch (cat) {
        .media => L.diskTree.text(.catMedia),
        .code => L.diskTree.text(.catCode),
        .archive => L.diskTree.text(.catArchive),
        .document => L.diskTree.text(.catDocument),
        .app => L.diskTree.text(.catApp),
        .other, .folder => L.diskTree.text(.catOther),
    };
}

pub fn view(w: *Win, c: *ui.Context, s: *Session, v: dt.NodeView) void {
    _ = c.open(.{ .width = .{ .px = 360 }, .height = .fill, .padding = .all(8), .gap = 8 }, "disktree-list");
    defer c.end();
    var tab: usize = @backingInt(s.list_tab);
    const labels = [_][]const u8{ L.diskTree.text(.itemsTab), L.diskTree.text(.largestTab), L.diskTree.text(.sortMostFiles) };
    if (ui.tabs(c, &labels, &tab, .{}).changed) s.list_tab = std.enums.values(glue.disktree_state.ListTab)[@min(tab, 2)];
    filterBar(w, c, s);
    categoryPills(c, s);
    _ = c.open(.{ .width = .fill, .height = .fill, .scroll = true, .gap = 1 }, "disktree-rows");
    defer c.end();
    if (s.filterActive()) return matches(w, c, s);
    switch (s.list_tab) {
        .items => {
            if (v.children.len == 0) return root.stateBox(c, "folder-open", L.diskTree.text(.emptyFolder), "");
            for (v.children, 0..) |ch, i| {
                const share: f32 = @floatCast(ch.share_of_parent);
                const value = if (s.metric == .files) L.diskTree.t(c, .filesCount, .{ .count = c.print("{d}", .{ch.file_count}) }) else bytesText(c, ch.size);
                row(w, c, s, i, .{ .path = ch.path, .name = ch.name, .is_dir = ch.is_dir, .category = ch.category, .share = share, .value = value });
            }
        },
        .largest => {
            if (v.largest_files.len == 0) return root.stateBox(c, "file", L.diskTree.text(.noFilesFound), "");
            const top: f64 = @floatFromInt(@max(v.largest_files[0].size, 1));
            for (v.largest_files, 0..) |f, i| {
                const share: f32 = @floatCast(@as(f64, @floatFromInt(f.size)) / top);
                row(w, c, s, i, .{ .path = f.path, .name = f.name, .is_dir = false, .category = f.category, .share = share, .value = bytesText(c, f.size), .sub = f.parent_path });
            }
        },
        .most_files => {
            if (v.crowded_folders.len == 0) return root.stateBox(c, "folder", L.diskTree.text(.noSubfoldersWithFiles), "");
            const top: f64 = @floatFromInt(@max(v.crowded_folders[0].total_files, 1));
            for (v.crowded_folders, 0..) |f, i| {
                const share: f32 = @floatCast(@as(f64, @floatFromInt(f.total_files)) / top);
                row(w, c, s, i, .{ .path = f.path, .name = f.name, .is_dir = true, .category = .folder, .share = share, .value = L.diskTree.t(c, .filesCount, .{ .count = c.print("{d}", .{f.total_files}) }), .sub = f.parent_path });
            }
        },
    }
}

fn bytesText(c: *ui.Context, n: u64) []const u8 {
    var b: [32]u8 = undefined;
    return c.alloc().dupe(u8, app.format.bytes(&b, n)) catch "";
}

fn filterBar(w: *Win, c: *ui.Context, s: *Session) void {
    const d = &w.view.disktree;
    // The field follows the session (another tab, cleared filters).
    if (!std.mem.eql(u8, d.filter.text(), s.filter.items)) d.filter.set(s.filter.items);
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 4, .align_items = .center }, "disktree-filter-input");
    const r = ui.textField(c, &d.filter, .{ .width = .fill, .size = 12, .placeholder = L.diskTree.text(.filterPlaceholder), .label = L.diskTree.text(.filterA11y) });
    if (r.changed) s.setFilter(d.filter.text());
    if (s.filterActive() and common.iconButton(c, "x", .{ .size = 22, .icon_size = 12, .label = L.diskTree.text(.resetFiltersA11y) }).clicked) {
        s.clearFilters();
        d.filter.clear();
    }
    c.end();
}

/// The category filters, in two rows of three.
fn categoryPills(c: *ui.Context, s: *Session) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .gap = 4 }, "disktree-pills");
    defer c.end();
    for (0..2) |r| {
        _ = c.open(.{ .direction = .row, .gap = 4 }, null);
        defer c.end();
        for (pills[r * 3 .. r * 3 + 3], r * 3..) |cat, i| {
            const on = s.category == cat;
            const col = root.categoryColor(c, cat);
            c.next_key_int = i;
            const box = c.open(.{ .direction = .row, .height = .{ .px = 22 }, .padding = .xy(8, 0), .gap = 5, .align_items = .center, .radius = 11, .control = true, .background = if (on) col.alpha(0.18) else null, .border = if (on) col else th.border }, "disktree-pill");
            const it = c.interact(box, .{ .focusable = true, .keys = true });
            icons.dot(c, col, 7);
            ui.text(c, catLabel(cat), .{ .size = theme.fontSize(c, 11), .color = if (on) th.text else th.muted });
            c.end();
            c.describe(it.id, .{ .role = .button, .label = L.diskTree.t(c, .filterCategoryA11y, .{ .label = catLabel(cat) }) });
            if (it.clicked) s.toggleCategory(cat);
        }
    }
}

fn matches(w: *Win, c: *ui.Context, s: *Session) void {
    const r = s.search orelse return;
    if (r.items.len == 0) return root.stateBox(c, "search", L.diskTree.text(.noMatchingFiles), "");
    const size = bytesText(c, r.total_bytes);
    ui.text(c, if (r.total_matches == 1) L.diskTree.t(c, .matchOne, .{ .size = size }) else L.diskTree.t(c, .matchMany, .{ .count = c.print("{d}", .{r.total_matches}), .size = size }), .{ .size = theme.fontSize(c, 11), .color = c.theme.muted });
    const top: f64 = @floatFromInt(@max(r.items[0].size, 1));
    for (r.items, 0..) |f, i| {
        const share: f32 = @floatCast(@as(f64, @floatFromInt(f.size)) / top);
        row(w, c, s, i, .{ .path = f.path, .name = f.name, .is_dir = false, .category = f.category, .share = share, .value = bytesText(c, f.size), .sub = f.parent_path });
    }
}

const Row = struct {
    path: []const u8,
    name: []const u8,
    is_dir: bool,
    category: dt.Category,
    /// 0..1, the bar's length.
    share: f32,
    value: []const u8,
    sub: []const u8 = "",
};

fn row(w: *Win, c: *ui.Context, s: *Session, i: usize, r: Row) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    c.next_key_int = i;
    const box = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(6, 4), .gap = 8, .align_items = .center, .radius = 4, .control = true }, "disktree-row");
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    if (it.hovered) c.node(box).style.background = tk.hover;
    const col = root.categoryColor(c, if (r.is_dir) .folder else r.category);
    icons.icon(c, if (r.is_dir) "folder" else "file", .{ .size = 15, .tone = if (r.is_dir) .folder else .default });
    _ = c.open(.{ .grow = 1, .gap = 3 }, null);
    common.fitText(c, r.name, .{ .size = theme.fontSize(c, 12), .weight = if (r.is_dir) .medium else .regular }, 200);
    if (r.sub.len > 0) common.fitText(c, L.diskTree.t(c, .inParent, .{ .parent = app.paths.folderTitle(r.sub) }), .{ .size = theme.fontSize(c, 10), .color = th.muted }, 200);
    _ = c.open(.{ .width = .{ .px = 200 }, .height = .{ .px = 3 }, .radius = 2, .background = th.border }, null);
    _ = c.leaf(.{ .width = .{ .px = 200 * std.math.clamp(r.share, 0, 1) }, .height = .fill, .radius = 2, .background = col }, .none, null);
    c.end();
    c.end();
    _ = c.open(.{ .width = .{ .px = 72 }, .align_items = .end }, null);
    ui.text(c, r.value, .{ .size = theme.fontSize(c, 11), .color = th.muted });
    c.end();
    c.end();
    c.describe(it.id, .{ .role = .button, .label = if (r.is_dir) L.diskTree.t(c, .drillIntoA11y, .{ .name = r.name }) else r.name });
    if (it.clicked and r.is_dir) root.focusCopy(s, r.path);
    if (it.double_clicked and !r.is_dir) glue.actions_extra.reveal(w, r.path, false);
    if (it.hovered and c.input.right_pressed) {
        c.input.right_pressed = false;
        root.openMenu(w, r.path, r.is_dir, c.input.mouse);
    }
}
