//! The Quick Launcher (VeloFiles QuickLauncherModal, `quick-launcher-modal`):
//! a query field with the scope pill (All / Apps / Files, Tab cycles), the
//! index status chip and hit count, the install-service button, the ranked
//! results (calculator, apps, files, folders, favorites, `tag:` views) with
//! their icons, a reveal button, and the footer hints. Keys: Up/Down step,
//! Enter opens, Shift/Ctrl+Enter reveals, Tab scope, Esc closes.
//! `modal` draws it over a window; `windowView` fills the floating popup
//! window (glue/launcher_window.zig).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const search = @import("../../core/search/search.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const Search = @import("../../glue/search_glue.zig").Search;
const Win = @import("../../glue/window.zig").Win;

pub const State = @import("state.zig").State;
pub const window_width = 712;
pub const window_height = 562;

/// The launcher over window `w` (when it is open and not floating).
pub fn modal(s: *Search, w: *Win, c: *ui.Context) void {
    const v = &s.view;
    if (!s.launcher.open or s.ex.prefs.floating_launcher) {
        if (v.dialog.open) v.dialog.close();
        return;
    }
    if (!v.dialog.open and !v.dialog.shown) v.dialog.show();
    const d = ui.dialog(c, &v.dialog, .{ .width = .{ .px = 640 }, .padding = .all(0), .gap = 0, .escape = false }) orelse {
        s.close();
        return;
    };
    _ = c.open(.{ .width = .fill, .height = .{ .px = 480 } }, "quick-launcher-modal");
    panel(s, w, c);
    c.end();
    d.end();
    if (!v.dialog.open) s.close();
}

/// The floating launcher window's whole view.
pub fn windowView(s: *Search, c: *ui.Context) void {
    @import("../root.zig").applyTheme(s.ex, c);
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .height = .fill, .background = theme.tokens(c).popover, .border = th.border, .radius = 12, .clip = true }, "quick-launcher-window");
    panel(s, null, c);
    c.end();
}

/// Takes the launcher's keys before the field does.
fn keys(s: *Search, w: ?*Win, c: *ui.Context) void {
    const S = ui.Shortcut;
    if (c.input.shortcut) |sc| if (sc.key == S.enter and (sc.shift or sc.cmd or sc.ctrl)) {
        c.input.shortcut = null;
        c.shortcut_taken = true;
        c.changed = true;
        return s.activate(w, true);
    };
    const k = c.input.key orelse return;
    switch (k) {
        .up, .down => s.moveSelection(if (k == .up) -1 else 1),
        .enter => s.activate(w, c.input.shift or c.input.ctrl or c.input.cmd),
        .tab => s.cycleScope(),
        .escape => s.close(),
        else => return,
    }
    c.input.key = null;
    c.changed = true;
}

fn panel(s: *Search, w: ?*Win, c: *ui.Context) void {
    keys(s, w, c);
    const th = c.theme;
    const v = &s.view;
    _ = c.open(.{ .width = .fill, .height = .fill }, null);
    defer c.end();
    // The query row.
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 56 }, .padding = .xy(18, 0), .gap = 12, .align_items = .center }, null);
    icons.icon(c, "search", .{ .size = 18, .tone = .muted });
    _ = c.open(.{ .grow = 1 }, "launcher-search-input");
    if (v.focus_seen != s.launcher.focus_seq) {
        c.focus = c.peekId(null);
        v.focus_seen = s.launcher.focus_seq;
    }
    const r = ui.textField(c, &v.input, .{ .width = .fill, .size = theme.fontSize(c, 16), .bare = true, .placeholder = L.launcher.text(.placeholder), .label = L.launcher.text(.inputA11y) });
    c.end();
    if (r.changed) s.setQuery(v.input.text());
    if (v.input.len > 0) {
        if (common.iconButton(c, "x", .{ .size = 24, .icon_size = 14, .round = true, .tone = .muted, .label = L.launcher.text(.clearQueryA11y) }).clicked) {
            v.input.clear();
            s.setQuery("");
        }
    }
    scopePill(s, c);
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    statusRow(s, c);
    if (s.launcher.notice) |n| {
        _ = c.open(.{ .width = .fill, .padding = .xy(18, 6), .background = theme.tokens(c).selection }, "launcher-notice");
        ui.text(c, n, .{ .size = theme.fontSize(c, 12), .wrap = true });
        c.end();
    }
    results(s, w, c);
    // Footer.
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 32 }, .padding = .xy(18, 0), .align_items = .center }, null);
    ui.text(c, L.launcher.text(.footerHints), .{ .size = theme.fontSize(c, 11), .color = th.muted });
    c.end();
}

fn scopePill(s: *Search, c: *ui.Context) void {
    const th = c.theme;
    const scopes = [_]app.launcher.Scope{ .all, .apps, .files };
    _ = c.open(.{ .direction = .row, .gap = 2, .padding = .all(2), .radius = 8, .background = theme.tokens(c).secondary }, "launcher-scope");
    for (scopes, 0..) |sc, i| {
        c.next_key_int = i;
        const on = s.launcher.scope == sc;
        const label = switch (sc) {
            .all => L.launcher.text(.scopeAll),
            .apps => L.launcher.text(.scopeApps),
            .files => L.launcher.text(.scopeFiles),
        };
        const box = c.open(.{ .padding = .xy(10, 4), .radius = 6, .control = true, .background = if (on) th.surface else null }, null);
        const it = c.interact(box, .{ .focusable = true, .keys = true });
        ui.text(c, label, .{ .size = theme.fontSize(c, 12), .weight = if (on) .semibold else .regular, .color = if (on) th.text else th.muted });
        c.end();
        c.describe(it.id, .{ .role = .button, .label = L.launcher.t(c, .scopeA11y, .{ .label = label }), .selected = on });
        if (it.clicked) s.setScope(sc);
    }
    c.end();
}

/// The status chip's words for an index status.
pub fn statusText(c: *ui.Context, st: ?search.IndexStatus) []const u8 {
    const x = st orelse return L.launcher.text(.statusIdle);
    const files = c.print("{d}", .{x.indexed_files});
    return switch (x.state) {
        .indexing => if (x.service_connected) L.launcher.text(.statusServiceIndexing) else L.launcher.text(.statusIndexing),
        .ready => switch (x.mode) {
            .service => c.print("{s} · {s}{s}", .{ L.launcher.text(.statusService), L.launcher.t(c, .statusFiles, .{ .count = files }), if (x.usn_watching) c.print(" · {s}", .{L.launcher.text(.statusLive)}) else "" }),
            .ntfs_mft => c.print("{s} · {s}{s}", .{ L.launcher.text(.statusMft), L.launcher.t(c, .statusFiles, .{ .count = files }), if (x.usn_watching) c.print(" · {s}", .{L.launcher.text(.statusLive)}) else "" }),
            .fallback => L.launcher.t(c, .statusUserFolders, .{ .count = files }),
            .idle => L.launcher.text(.statusIdle),
        },
        else => L.launcher.text(.statusIdle),
    };
}

fn statusRow(s: *Search, c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .width = .fill, .padding = .xy(18, 8), .gap = 8, .align_items = .center }, "launcher-status");
    const indexing = s.state() == .indexing;
    _ = c.open(.{ .direction = .row, .gap = 6, .padding = .xy(8, 3), .radius = 10, .background = theme.tokens(c).secondary, .align_items = .center }, null);
    if (indexing) ui.spinner(c, .{ .size = 10 }) else icons.dot(c, if (s.state() == .ready) th.success else th.muted, 6);
    ui.text(c, statusText(c, s.status), .{ .size = theme.fontSize(c, 11), .color = th.muted });
    c.end();
    if (s.meta()) |m| if (s.launcher.query.items.len > 0)
        ui.text(c, L.launcher.t(c, .hitsMeta, .{ .count = c.print("{d}", .{m.count}), .ms = c.print("{d:.1}", .{m.ms}) }), .{ .size = theme.fontSize(c, 11), .color = th.muted });
    _ = c.leaf(.{ .grow = 1 }, .none, null);
    const st = s.status;
    const installed = if (st) |x| x.service_installed else false;
    if (s.running and !installed and st != null and st.?.mode == .fallback) {
        const busy = s.service_action != .none;
        if (ui.button(c, if (busy) L.common.text(.working) else L.launcher.text(.installService), .{ .size = 12, .icon = "shield", .disabled = busy }).clicked) s.installService();
    }
    c.end();
}

fn results(s: *Search, w: ?*Win, c: *ui.Context) void {
    const th = c.theme;
    const list = s.items();
    const sel = if (list.len == 0) 0 else @min(s.launcher.selected, list.len - 1);
    reveal(s, c, sel);
    _ = c.open(.{ .width = .fill, .grow = 1, .padding = .xy(8, 4), .gap = row_gap, .scroll = true }, "launcher-results");
    defer c.end();
    if (list.len == 0) return empty(s, c);
    for (list, 0..) |item, i| {
        c.next_key_int = i;
        const on = i == sel;
        const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = row_h }, .padding = .xy(10, 0), .gap = 12, .align_items = .center, .radius = 8, .control = true }, null);
        const it = c.interact(box, .{});
        if (on) c.node(box).style.background = theme.tokens(c).selection else if (it.hovered) c.node(box).style.background = theme.tokens(c).hover;
        const ic = iconOf(item);
        icons.icon(c, ic.name, .{ .size = 20, .tone = ic.tone, .frame = 24 });
        _ = c.open(.{ .grow = 1, .gap = 1 }, null);
        _ = c.open(.{ .direction = .row, .gap = 6, .align_items = .center }, null);
        common.fitText(c, item.title, .{ .size = theme.fontSize(c, 14), .weight = .medium }, 420);
        for (item.tags) |tg| icons.tagDot(c, @fromBackingInt(@as(u3, @intCast(@backingInt(tg)))), 7);
        c.end();
        const sub = if (item.kind == .calc) L.launcher.text(.calcSubtitle) else if (item.kind == .tag_view) L.launcher.t(c, .openTagViewSub, .{ .label = item.title }) else item.subtitle;
        if (sub.len > 0) common.fitText(c, sub, .{ .size = theme.fontSize(c, 11), .color = th.muted }, 440);
        c.end();
        ui.text(c, badge(item.kind), .{ .size = theme.fontSize(c, 10), .color = th.muted });
        var revealed = false;
        if ((item.kind == .file or item.kind == .app or item.kind == .folder) and (on or it.hovered)) {
            const rb = common.iconButton(c, "folder-open", .{ .size = 26, .icon_size = 14, .tone = .muted, .label = L.launcher.text(.revealTooltip) });
            if (rb.clicked) {
                revealed = true;
                s.activateIndex(i, w, true);
            }
        }
        c.end();
        if (it.clicked and !revealed) return s.activateIndex(i, w, false);
    }
}

const row_h = 46;
const row_gap = 2;

/// Scrolls the results so the selected row shows (rows have one height).
fn reveal(s: *Search, c: *ui.Context, sel: usize) void {
    if (s.view.scrolled_to == sel) return;
    s.view.scrolled_to = sel;
    const id = c.peekId("launcher-results");
    const view_h = (c.rects.get(id) orelse return).h - 8;
    const top: f32 = @as(f32, @floatFromInt(sel)) * (row_h + row_gap);
    const at = c.scroll.get(id) orelse 0;
    var to = at;
    if (top < at) to = top else if (top + row_h > at + view_h) to = top + row_h - view_h;
    if (to != at) c.scroll.put(c.gpa, id, @max(0, to)) catch {};
}

fn empty(s: *Search, c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .padding = .xy(12, 28), .gap = 8, .align_items = .center }, "launcher-empty");
    defer c.end();
    const q = std.mem.trim(u8, s.launcher.query.items, " \t");
    if (s.state() == .indexing) {
        ui.spinner(c, .{ .size = 16 });
        ui.text(c, L.launcher.text(.buildingIndex), .{ .size = theme.fontSize(c, 13), .color = th.muted });
    } else if (q.len > 0 and !s.searching()) {
        icons.icon(c, "search", .{ .size = 20, .tone = .muted });
        ui.text(c, L.launcher.text(.noResults), .{ .size = theme.fontSize(c, 13), .color = th.muted });
    } else if (q.len == 0) {
        ui.text(c, L.launcher.text(.searchHint), .{ .size = theme.fontSize(c, 12), .color = th.muted, .wrap = true });
    }
    if (s.status) |st| if (st.mode == .fallback and !st.service_installed)
        ui.text(c, L.launcher.text(.fallbackHint), .{ .size = theme.fontSize(c, 11), .color = th.muted, .wrap = true });
}

fn badge(k: app.launcher.Kind) []const u8 {
    return switch (k) {
        .calc => L.launcher.text(.badgeCalculator),
        .app => L.launcher.text(.badgeApp),
        .folder => L.launcher.text(.badgeFolder),
        .file => L.launcher.text(.badgeFile),
        .favorite => L.launcher.text(.badgeFavorite),
        .tag_view => L.common.text(.tags),
    };
}

/// The row icon of an item.
pub fn iconOf(item: app.launcher.Item) icons.FileIcon {
    return switch (item.kind) {
        .calc => .{ .name = "calculator", .tone = .primary },
        .app => .{ .name = "app-window", .tone = .primary },
        .folder => .{ .name = "folder", .tone = .folder },
        .favorite => .{ .name = "star", .tone = .warning },
        .tag_view => .{ .name = "tag", .tone = .primary },
        .file => icons.forFile(item.title, false, kindOfExt(item.extension)),
    };
}

fn kindOfExt(ext: []const u8) icons.Kind {
    const groups = .{
        .{ icons.Kind.image, &[_][]const u8{ "png", "jpg", "jpeg", "gif", "bmp", "webp", "svg", "ico", "heic" } },
        .{ icons.Kind.video, &[_][]const u8{ "mp4", "mkv", "mov", "avi", "webm" } },
        .{ icons.Kind.audio, &[_][]const u8{ "mp3", "wav", "flac", "ogg", "m4a" } },
        .{ icons.Kind.archive, &[_][]const u8{ "zip", "7z", "rar", "tar", "gz", "xz", "zst", "bz2" } },
        .{ icons.Kind.code, &[_][]const u8{ "zig", "c", "h", "cpp", "rs", "go", "py", "js", "ts", "tsx", "java", "cs", "html", "css" } },
        .{ icons.Kind.document, &[_][]const u8{ "txt", "pdf", "doc", "docx", "rtf", "ppt", "pptx" } },
        .{ icons.Kind.executable, &[_][]const u8{ "exe", "msi", "lnk", "com" } },
    };
    inline for (groups) |g| for (g[1]) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return g[0];
    return .file;
}

test {
    _ = @import("launcher_test.zig");
}
