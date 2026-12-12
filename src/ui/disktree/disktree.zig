//! DiskTreeView (`disktree-view`) of a disktree:// tab: the controls
//! (up, breadcrumbs, metric, sort, depth, options, rescan, open, close),
//! the scan's progress / failure, then the list panel beside the treemap
//! of the focused folder. Right click on a tile or a row opens the menu
//! (drill in, open, reveal, delete). The session lives in glue
//! (`disktree_state`), one per tab.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const command_bar = @import("../shell/command_bar.zig");
const glue = @import("../../glue/glue.zig");
const dt = @import("../../core/disktree/disktree.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const menu_row = @import("../widgets/menu_row.zig");
const treemap = @import("../widgets/treemap.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const Session = glue.disktree_state.Session;

pub const list = @import("list.zig");

pub fn view(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .height = .fill, .background = th.surface.alpha(theme.active(c).materials.surface) }, "disktree-view");
    defer c.end();
    if (!w.ex.prefs.disk_tree_enabled) return;
    const s = w.disktree.active(w) orelse {
        c.animationFrame();
        return;
    };
    s.refreshView(w.ex);
    controls(w, c, s);
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    switch (s.state) {
        .scanning => return progress(c, w, s),
        .failed, .cancelled => return failed(c, w, s),
        .done => {},
    }
    const v = s.view orelse {
        stateBox(c, "alert-circle", s.view_error orelse L.diskTree.text(.scanFailed), "");
        return;
    };
    summary(c, v);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .fill }, "disktree-body");
    list.view(w, c, s, v);
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = th.border }, .none, null);
    map(w, c, s, v);
    c.end();
    menu(w, c, s);
}

fn controls(w: *Win, c: *ui.Context, s: *Session) void {
    const th = c.theme;
    const m = theme.metrics(c);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.command_bar }, .padding = .xy(8, 4), .gap = 6, .align_items = .center }, "disktree-controls");
    defer c.end();
    const sm: common.IconButtonOptions = .{ .size = 26, .icon_size = 14 };
    var o = sm;
    o.label = L.diskTree.text(.upToParent);
    o.disabled = s.focused.items.len == 0;
    if (common.iconButton(c, "arrow-up", o).clicked) s.up();
    icons.icon(c, "chart-pie", .{ .size = 15, .tone = .primary });
    crumbs(c, s);
    ui.spacer(c);
    if (s.state != .done) {
        if (s.scanning()) return;
    }
    var metric: usize = @backingInt(s.metric);
    const msegs = [_]menu_row.Segment{ .{ .label = L.diskTree.text(.metricSize) }, .{ .label = L.diskTree.text(.metricFiles) } };
    if (menu_row.segmented(c, &msegs, &metric)) {
        s.metric = if (metric == 0) .size else .files;
        w.ex.prefs.disk_tree_metric = if (metric == 0) .size else .files;
    }
    const sorts = [_][]const u8{ if (s.metric == .files) L.diskTree.text(.sortMostFiles) else L.diskTree.text(.sortLargest), L.diskTree.text(.sortOldest), L.diskTree.text(.sortNewest) };
    var sort: usize = @backingInt(s.sort);
    _ = c.open(.{}, "disktree-sort");
    if (ui.select(c, &sort, &sorts, &w.view.disktree.sort_select, .{ .width = .{ .px = 130 }, .size = 12, .label = L.diskTree.text(.sortOrderA11y) }).changed) {
        s.sort = std.enums.values(dt.Sort)[@min(sort, 2)];
    }
    c.end();
    o = sm;
    o.label = L.diskTree.text(.decreaseDepth);
    o.disabled = s.depth <= 1;
    if (common.iconButton(c, "minus", o).clicked) s.depth -= 1;
    ui.text(c, L.diskTree.t(c, .depthValue, .{ .depth = c.print("{d}", .{s.depth}) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    o = sm;
    o.label = L.diskTree.text(.increaseDepth);
    o.disabled = s.depth >= 3;
    if (common.iconButton(c, "plus", o).clicked) s.depth += 1;
    var hidden = s.include_hidden;
    if (ui.checkbox(c, L.diskTree.text(.hiddenFiles), &hidden)) {
        s.include_hidden = hidden;
        s.rescan(w.ex);
    }
    var apparent = s.apparent_size;
    if (ui.checkbox(c, L.diskTree.text(.apparentSize), &apparent)) {
        s.apparent_size = apparent;
        s.rescan(w.ex);
    }
    workers(w, c);
    o = sm;
    o.label = L.diskTree.text(.rescanTooltip);
    if (common.iconButton(c, "refresh-cw", o).clicked) s.rescan(w.ex);
    o = sm;
    o.label = L.diskTree.text(.openFolder);
    if (common.iconButton(c, "folder-open", o).clicked) glue.actions.openInNewTab(w, s.focusedPath());
    o = sm;
    o.label = L.diskTree.text(.closeTab);
    if (common.iconButton(c, "x", o).clicked) w.tabs.closeTab(s.tab_id) catch {};
}

/// The focused folder's ancestors up to the scanned root.
/// The scan workers preset ("Balanced · 4w"): a menu of the presets with
/// their worker counts on this machine; the next scan uses it.
fn workers(w: *Win, c: *ui.Context) void {
    const P = app.prefs;
    const D = L.diskTree;
    const prefs = &w.ex.prefs;
    const cpus = glue.disktree_state.cpuCount();
    const names = [_][]const u8{ D.text(.workerMiser), D.text(.workerBalanced), D.text(.workerAggressive), D.text(.workerMax) };
    const cur = prefs.disk_tree_worker_preset;
    const label = D.t(c, .workerShort, .{ .preset = names[@backingInt(cur)], .count = c.print("{d}", .{P.diskTreeWorkers(cur, cpus)}) });
    const b = command_bar.button(c, "zap", .{ .label = label, .chevron = true, .tip = D.text(.workersA11y), .key = "disktree-workers" });
    const m = ui.buttonMenu(c, &w.view.disktree.worker_menu, b) orelse return;
    defer m.end();
    _ = m.item(c.print("{s} · {s}", .{ D.text(.scanWorkers), D.t(c, .cpusBadge, .{ .count = c.print("{d}", .{cpus}) }) }), .{ .disabled = true });
    m.separator();
    for (std.enums.values(P.WorkerPreset), names) |v, n| {
        const k = P.diskTreeWorkers(v, cpus);
        const count = if (k == 1) D.text(.workerCountOne) else D.t(c, .workerCountMany, .{ .count = c.print("{d}", .{k}) });
        if (m.item(n, .{ .checked = cur == v, .shortcut = count })) prefs.set(.disk_tree_worker_preset, v);
    }
}

fn crumbs(c: *ui.Context, s: *Session) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .gap = 2, .align_items = .center }, "disktree-crumbs");
    defer c.end();
    const v = s.view orelse {
        common.fitText(c, s.root, .{ .size = theme.fontSize(c, 13), .weight = .semibold }, 420);
        return;
    };
    var go: ?[]const u8 = null;
    for (v.breadcrumbs, 0..) |b, i| {
        const last = i + 1 == v.breadcrumbs.len;
        if (i > 0) icons.icon(c, "chevron-right", .{ .size = 11, .tone = .muted });
        c.next_key_int = i;
        const box = c.open(.{ .padding = .xy(5, 2), .radius = 4, .control = true }, null);
        const it = c.interact(box, .{ .focusable = !last });
        if (it.hovered and !last) c.node(box).style.background = theme.tokens(c).hover;
        common.fitText(c, b.name, .{ .size = theme.fontSize(c, 13), .weight = if (last) .semibold else .regular, .color = if (last) th.text else th.muted }, 200);
        c.end();
        if (it.clicked and !last) go = b.path;
    }
    if (go) |p| focusCopy(s, p);
}

/// Focuses `path`, which may live in the session's own view arena.
pub fn focusCopy(s: *Session, path: []const u8) void {
    const copy = s.gpa.dupe(u8, path) catch return;
    defer s.gpa.free(copy);
    s.focus(copy);
}

fn summary(c: *ui.Context, v: dt.NodeView) void {
    const th = c.theme;
    var b: [32]u8 = undefined;
    _ = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(14, 6), .gap = 8, .align_items = .center }, "disktree-summary");
    ui.text(c, v.name, .{ .size = theme.fontSize(c, 14), .weight = .semibold });
    ui.text(c, L.diskTree.t(c, .summary, .{ .size = app.format.bytes(&b, v.total_bytes), .files = v.file_count, .dirs = v.dir_count }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    c.end();
}

fn progress(c: *ui.Context, w: *Win, s: *Session) void {
    const th = c.theme;
    var b: [32]u8 = undefined;
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 10 }, "disktree-progress");
    ui.spinner(c, .{ .size = 28 });
    ui.text(c, L.diskTree.t(c, .scanning, .{ .path = s.root }), .{ .size = theme.fontSize(c, 14), .weight = .semibold, .wrap = true });
    ui.text(c, L.diskTree.t(c, .scanProgress, .{ .files = s.files, .dirs = s.dirs, .size = app.format.bytes(&b, s.bytes) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    _ = c.open(.{}, "disktree-cancel-btn");
    if (ui.button(c, L.diskTree.text(.cancelScan), .{ .size = 13 }).clicked) s.cancel(w.ex);
    c.end();
    c.end();
    c.animationFrame();
}

fn failed(c: *ui.Context, w: *Win, s: *Session) void {
    const cancelled = s.state == .cancelled;
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 8 }, "disktree-failed");
    icons.icon(c, if (cancelled) "x" else "alert-circle", .{ .size = 36, .tone = if (cancelled) .muted else .destructive });
    ui.text(c, if (cancelled) L.diskTree.text(.scanCancelled) else L.diskTree.text(.scanFailed), .{ .size = theme.fontSize(c, 15), .weight = .semibold });
    if (!cancelled) if (s.error_message) |m| ui.text(c, glue.native_errors.shown(m), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted, .wrap = true });
    _ = c.open(.{}, "disktree-retry-btn");
    if (ui.button(c, L.diskTree.text(.retryScan), .{ .size = 13, .variant = .primary, .icon = "refresh-cw" }).clicked) s.rescan(w.ex);
    c.end();
    c.end();
}

pub fn stateBox(c: *ui.Context, icon: []const u8, title: []const u8, desc: []const u8) void {
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 6, .padding = .all(16) }, "disktree-state");
    icons.icon(c, icon, .{ .size = 32, .tone = .muted });
    common.centeredText(c, title, .{ .size = theme.fontSize(c, 14), .weight = .semibold }, 420);
    if (desc.len > 0) common.centeredText(c, desc, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted }, 420);
    c.end();
}

pub fn categoryColor(c: *ui.Context, cat: dt.Category) ui.Color {
    const k = theme.tokens(c).disk.categories;
    return switch (cat) {
        .media => k.media,
        .code => k.code,
        .archive => k.archive,
        .document => k.document,
        .app => k.app,
        .other => k.other,
        .folder => k.folder,
    };
}

/// The treemap's tree, children contiguous, in the order of `items`
/// so that a tile's index names its item.
pub const Tree = struct {
    roots: []const treemap.Node,
    all: []treemap.Node,
    items: []const dt.TreemapItem,

    pub fn itemOf(t: Tree, n: *const treemap.Node) ?dt.TreemapItem {
        const base = @intFromPtr(t.all.ptr);
        const at = @intFromPtr(n);
        if (at < base) return null;
        const i = (at - base) / @sizeOf(treemap.Node);
        return if (i < t.items.len) t.items[i] else null;
    }
};

/// Orders the flat treemap items breadth first (siblings together) and
/// links each node to its children.
pub fn buildTree(c: *ui.Context, a: std.mem.Allocator, flat: []const dt.TreemapItem, metric: dt.Metric) !Tree {
    var order: std.ArrayList(usize) = .empty;
    for (flat, 0..) |it, i| if (it.parent.len == 0) try order.append(a, i);
    const tops = order.items.len;
    var ranges: std.ArrayList([2]usize) = .empty;
    var at: usize = 0;
    while (at < order.items.len) : (at += 1) {
        const parent = flat[order.items[at]];
        const start = order.items.len;
        if (parent.is_dir and parent.id.len > 0) {
            for (flat, 0..) |it, i| if (std.mem.eql(u8, it.parent, parent.id)) try order.append(a, i);
        }
        try ranges.append(a, .{ start, order.items.len });
    }
    const all = try a.alloc(treemap.Node, order.items.len);
    const items = try a.alloc(dt.TreemapItem, order.items.len);
    var b: [32]u8 = undefined;
    for (order.items, 0..) |fi, i| {
        const it = flat[fi];
        items[i] = it;
        const r = ranges.items[i];
        all[i] = .{
            .label = it.name,
            .value = @floatFromInt(@max(it.value, 1)),
            .detail = if (metric == .files) L.diskTree.t(c, .filesCount, .{ .count = it.file_count }) else try a.dupe(u8, app.format.bytes(&b, it.total_bytes)),
            .children = all[r[0]..r[1]],
            .other = it.is_other,
            .color = if (it.is_dir or it.is_other) null else categoryColor(c, it.category),
        };
    }
    return .{ .roots = all[0..tops], .all = all, .items = items };
}

fn map(w: *Win, c: *ui.Context, s: *Session, v: dt.NodeView) void {
    _ = c.open(.{ .width = .fill, .height = .fill, .padding = .all(8), .grow = 1 }, "disktree-treemap-panel");
    defer c.end();
    if (v.treemap_nodes.len == 0) return stateBox(c, "folder-open", if (v.total_bytes == 0) L.diskTree.text(.emptyFolderZero) else L.diskTree.text(.emptyFolder), "");
    const tree = buildTree(c, c.alloc(), v.treemap_nodes, s.metric) catch return;
    const tk = theme.tokens(c);
    const r = treemap.treemap(c, tree.roots, .{ .depth = s.depth, .palette = &tk.disk.items, .other_color = tk.disk.other, .key = "disktree-treemap" });
    if (r.clicked) |n| if (tree.itemOf(n)) |it| {
        if (it.drill_path.len > 0) focusCopy(s, it.drill_path);
    };
    if (r.menu) |n| if (tree.itemOf(n)) |it| {
        if (!it.is_other) openMenu(w, it.path, it.is_dir, r.menu_at);
    };
}

pub fn openMenu(w: *Win, path: []const u8, is_dir: bool, at: ui.Point) void {
    const d = &w.view.disktree;
    d.setMenuPath(path, is_dir);
    d.menu.openAt(at);
}

/// The context menu of a tile or a row.
fn menu(w: *Win, c: *ui.Context, s: *Session) void {
    const d = &w.view.disktree;
    const m = ui.menu(c, &d.menu) orelse return;
    defer m.end();
    var buf: [1024]u8 = undefined;
    const p = d.menuPath();
    @memcpy(buf[0..p.len], p);
    const path = buf[0..p.len];
    if (path.len == 0) return;
    if (d.menu_is_dir) {
        if (m.item(L.diskTree.text(.drillIntoFolder), .{ .icon = "chevron-right" })) focusCopy(s, path);
        if (m.item(L.diskTree.text(.openFolderInApp), .{ .icon = "folder-open" })) glue.actions.openInNewTab(w, path);
    }
    if (m.item(L.diskTree.text(.revealInApp), .{ .icon = "external-link" })) glue.actions_extra.reveal(w, path, false);
    if (s.focused.items.len > 0 and m.item(L.diskTree.text(.upToParentMenu), .{ .icon = "arrow-up" })) s.up();
    m.separator();
    if (m.item(L.common.text(.copyPath), .{ .icon = "copy" })) w.ex.copyText(path);
    if (m.item(L.common.text(.deletePermanentlyEllipsis), .{ .icon = "trash-2" })) glue.actions_extra.requestDeletePath(w, path);
}

test {
    _ = list;
}
