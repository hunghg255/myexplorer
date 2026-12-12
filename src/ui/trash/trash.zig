//! The Recycle Bin view (`trash://`, VeloFiles' TrashView): a toolbar
//! (filter, sort, select all, restore, delete permanently, empty,
//! refresh) over the items with their original location, date deleted and
//! size. Click, Ctrl+click and Shift+click select; right click opens the
//! item menu. The bin is listed by glue/trash_bin.zig when its version
//! moves; restore, delete and empty run as jobs there.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const command_bar = @import("../shell/command_bar.zig");
const L = @import("../../i18n/i18n.zig").L;
const Win = glue.Win;
const bin = glue.trash_bin;
const Item = bin.Item;

const col_original = 300;
const col_date = 150;
const col_size = 90;

pub fn view(w: *Win, c: *ui.Context) void {
    const ex = w.ex;
    const v = &w.trash;
    const items = bin.visible(c.alloc(), ex.bin.items, v);
    _ = c.open(.{ .width = .fill, .height = .fill }, "trash-view");
    defer c.end();
    toolbar(w, c, items);
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = c.theme.border }, .none, null);
    if (ex.bin.loaded == null) return stateBox(c, "loader-circle", L.trash.text(.loading), "");
    if (ex.bin.err) |e| return stateBox(c, "alert-circle", glue.native_errors.shown(e), "");
    if (ex.bin.items.len == 0) return stateBox(c, "trash-2", L.trash.text(.emptyTitle), L.trash.text(.emptyDesc));
    header(w, c);
    if (items.len == 0) return stateBox(c, "search", L.trash.text(.noMatchTitle), L.trash.text(.noMatchDesc));
    _ = c.open(.{ .width = .fill, .height = .fill, .scroll = true, .padding = .xy(8, 4) }, "trash-rows");
    for (items, 0..) |it, i| row(w, c, items, it, i);
    c.end();
    menu(w, c, items);
    confirm(w, c);
}

fn stateBox(c: *ui.Context, icon: []const u8, title: []const u8, desc: []const u8) void {
    _ = c.open(.{ .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .gap = 6, .padding = .all(16) }, "trash-state");
    icons.icon(c, icon, .{ .size = 32, .tone = .muted });
    ui.text(c, title, .{ .size = theme.fontSize(c, 14), .weight = .semibold, .wrap = true });
    if (desc.len > 0) ui.text(c, desc, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted, .wrap = true });
    c.end();
}

fn count(c: *ui.Context, n: usize) []const u8 {
    return c.print("{d}", .{n});
}

fn toolbar(w: *Win, c: *ui.Context, items: []const Item) void {
    const ex = w.ex;
    const v = &w.trash;
    const t = &w.view.trash;
    const th = c.theme;
    const m = theme.metrics(c);
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = m.command_bar + 6 }, .padding = .xy(8, 4), .gap = 6, .align_items = .center, .background = th.surface.alpha(theme.active(c).materials.surface) }, "trash-toolbar");
    defer c.end();
    _ = c.open(.{ .direction = .row, .width = .{ .px = 220 }, .gap = 4, .align_items = .center }, "trash-filter-input");
    if (!std.mem.eql(u8, t.filter.text(), v.filter.items)) t.filter.set(v.filter.items);
    const r = ui.textField(c, &t.filter, .{ .width = .fill, .size = 12, .placeholder = L.trash.text(.filterPlaceholder), .label = L.trash.text(.filterA11y) });
    if (r.changed) v.setFilter(t.filter.text());
    if (v.filter.items.len > 0 and common.iconButton(c, "x", .{ .size = 22, .icon_size = 12, .label = L.trash.text(.clearFilterA11y) }).clicked) {
        v.setFilter("");
        t.filter.clear();
    }
    c.end();
    ui.text(c, L.trash.text(.sortLabel), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    const sorts = [_][]const u8{ L.common.text(.name), L.trash.text(.sortOriginalPath), L.trash.text(.sortDeleted), L.common.text(.size) };
    var sort: usize = @backingInt(v.sort);
    _ = c.open(.{}, "trash-sort");
    if (ui.select(c, &sort, &sorts, &t.sort_select, .{ .width = .{ .px = 130 }, .size = 12, .label = L.trash.t(c, .sortByA11y, .{ .label = sorts[sort] }) }).changed) {
        v.sort = std.enums.values(bin.SortKey)[@min(sort, 3)];
    }
    c.end();
    if (common.iconButton(c, if (v.asc) "arrow-up" else "arrow-down-wide-narrow", .{ .size = 26, .icon_size = 14, .label = L.commandBar.text(.sort) }).clicked) v.asc = !v.asc;
    ui.spacer(c);
    const n = v.selected.items.len;
    const all = n > 0 and n >= items.len;
    if (command_bar.button(c, if (all) "square" else "check", .{ .label = if (all) L.trash.text(.deselectAll) else L.trash.text(.selectAll), .tip = L.trash.text(.selectAllA11y), .disabled = items.len == 0, .key = "trash-select-all" }).clicked) {
        if (all) v.clearSelection() else v.selectAll(items);
    }
    const busy = ex.bin.busy;
    if (command_bar.button(c, "undo-2", .{ .label = if (n > 0) L.trash.t(c, .restoreCount, .{ .count = count(c, n) }) else L.trash.text(.restore), .disabled = n == 0 or busy, .key = "trash-restore" }).clicked) bin.restoreSelected(w);
    if (command_bar.button(c, "trash-2", .{ .label = L.trash.t(c, .deleteCountEllipsis, .{ .count = count(c, n) }), .disabled = n == 0 or busy, .tone = .destructive, .key = "trash-delete" }).clicked) {
        v.askDelete(@ptrCast(v.selected.items));
    }
    if (command_bar.button(c, "eraser", .{ .label = L.trash.text(.empty), .disabled = ex.bin.items.len == 0 or busy, .tone = .destructive, .key = "trash-empty" }).clicked) v.confirm = .empty;
    if (common.iconButton(c, "refresh-cw", .{ .size = 26, .icon_size = 14, .label = L.trash.text(.refreshA11y) }).clicked) {
        ex.shared.bumpTrash();
        ex.redraw();
    }
}

fn header(w: *Win, c: *ui.Context) void {
    const th = c.theme;
    _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 28 }, .padding = .xy(16, 0), .gap = 8, .align_items = .center }, "trash-header");
    defer c.end();
    headCell(w, c, .name, L.common.text(.name), .grow);
    headCell(w, c, .original, L.trash.text(.originalLocation), .{ .px = col_original });
    headCell(w, c, .deleted, L.trash.text(.dateDeleted), .{ .px = col_date });
    headCell(w, c, .size, L.common.text(.size), .{ .px = col_size });
    _ = th;
}

const Width = union(enum) { grow, px: f32 };

fn headCell(w: *Win, c: *ui.Context, key: bin.SortKey, title: []const u8, width: Width) void {
    const v = &w.trash;
    const th = c.theme;
    c.next_key_int = @backingInt(key);
    const box = c.open(.{
        .direction = .row,
        .width = switch (width) {
            .grow => .fill,
            .px => |p| .{ .px = p },
        },
        .grow = if (width == .grow) 1 else 0,
        .gap = 4,
        .align_items = .center,
        .justify = if (key == .size) .end else .start,
        .control = true,
    }, null);
    const it = c.interact(box, .{ .focusable = true, .keys = true });
    ui.text(c, title, .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = if (it.hovered) th.text else th.muted });
    if (v.sort == key) icons.icon(c, if (v.asc) "chevron-up" else "chevron-down", .{ .size = 12, .tone = .muted });
    c.end();
    c.describe(it.id, .{ .role = .button, .label = L.trash.t(c, .sortByA11y, .{ .label = title }) });
    if (it.clicked) v.setSort(key);
}

fn row(w: *Win, c: *ui.Context, list: []const Item, it: Item, i: usize) void {
    const v = &w.trash;
    const th = c.theme;
    const tk = theme.tokens(c);
    const sel = v.isSelected(it.id);
    c.next_key_int = i;
    const box = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = theme.metrics(c).row }, .padding = .xy(8, 0), .gap = 8, .align_items = .center, .radius = theme.metrics(c).radius, .control = true, .background = if (sel) tk.selection else null }, null);
    const in = c.interact(box, .{ .focusable = true });
    if (in.hovered and !sel) c.node(box).style.background = tk.hover;
    _ = c.open(.{ .direction = .row, .grow = 1, .width = .fill, .gap = 8, .align_items = .center, .clip = true }, null);
    // The same icon the file list shows: by the kind its extension gives.
    const ext = std.fs.path.extension(it.name);
    var lb: [16]u8 = undefined;
    const low = if (ext.len > 1 and ext.len <= lb.len) std.ascii.lowerString(&lb, ext[1..]) else "";
    const fi = icons.forFile(it.name, it.is_dir, icons.kindOf(fs.classifyKind(it.is_dir, low)));
    icons.icon(c, fi.name, .{ .size = 16, .tone = fi.tone });
    ui.text(c, it.name, .{ .size = theme.fontSize(c, 13) });
    c.end();
    cell(c, it.original_dir, col_original, false);
    var db: [32]u8 = undefined;
    cell(c, c.alloc().dupe(u8, app.format.date(&db, it.deleted_ms, w.ex.tz_min)) catch "", col_date, false);
    var sb: [32]u8 = undefined;
    cell(c, if (it.is_dir and it.size == 0) "—" else c.alloc().dupe(u8, app.format.bytes(&sb, it.size)) catch "", col_size, true);
    c.end();
    c.describe(in.id, .{ .role = .row, .label = it.name, .checked = if (sel) .on else .off });
    _ = th;
    if (common.rightClicked(c, in)) {
        if (!sel) v.click(list, i, false, false);
        w.view.trash.setMenuId(it.id);
        w.view.trash.menu.openAt(c.input.mouse);
    } else if (in.double_clicked) {
        bin.restoreIds(w, &.{it.id});
    } else if (in.clicked) {
        v.click(list, i, c.input.adding(), c.input.shift);
    }
}

fn cell(c: *ui.Context, text: []const u8, width: f32, end: bool) void {
    _ = c.open(.{ .direction = .row, .width = .{ .px = width }, .justify = if (end) .end else .start, .clip = true }, null);
    common.fitText(c, text, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted }, width);
    c.end();
}

fn menu(w: *Win, c: *ui.Context, list: []const Item) void {
    const v = &w.trash;
    const t = &w.view.trash;
    const m = ui.menu(c, &t.menu) orelse return;
    defer m.end();
    const id = t.menuId();
    const item = for (list) |it| {
        if (std.mem.eql(u8, it.id, id)) break it;
    } else return;
    const n = @max(v.selected.items.len, 1);
    const ids: []const []const u8 = if (v.selected.items.len > 0) @ptrCast(v.selected.items) else &.{item.id};
    if (m.item(if (n > 1) L.trash.t(c, .restoreCount, .{ .count = count(c, n) }) else L.trash.text(.restore), .{ .icon = "undo-2" })) bin.restoreIds(w, ids);
    if (m.item(L.trash.text(.copyOriginalPath), .{ .icon = "copy" })) bin.copyOriginalPath(w, item.original_path);
    m.separator();
    if (m.item(L.trash.t(c, .deleteCountEllipsis, .{ .count = count(c, n) }), .{ .icon = "trash-2" })) v.askDelete(ids);
}

/// The delete-permanently and empty confirms.
fn confirm(w: *Win, c: *ui.Context) void {
    const v = &w.trash;
    const t = &w.view.trash;
    if (v.confirm == .none) {
        t.confirm_dlg.open = false;
        return;
    }
    if (!t.confirm_dlg.open) t.confirm_dlg.show();
    const d = ui.dialog(c, &t.confirm_dlg, .{ .width = .{ .px = 420 } }) orelse {
        v.confirm = .none;
        return;
    };
    const empty = v.confirm == .empty;
    const n = if (empty) w.ex.bin.items.len else v.confirm_ids.items.len;
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    icons.icon(c, "trash-2", .{ .size = 18, .tone = .destructive });
    const title = if (empty)
        L.trash.t(c, .confirmEmptyTitle, .{ .count = count(c, n) })
    else if (n == 1)
        L.trash.text(.confirmDeleteOne)
    else
        L.trash.t(c, .confirmDeleteMany, .{ .count = count(c, n) });
    ui.text(c, title, .{ .size = theme.fontSize(c, 15), .weight = .semibold, .wrap = true });
    c.end();
    ui.text(c, if (empty) L.trash.text(.confirmEmptyDesc) else L.trash.text(.confirmDeleteDesc), .{ .size = theme.fontSize(c, 13), .color = c.theme.muted, .wrap = true });
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 8 } }, null);
    const cancel = ui.button(c, L.common.text(.cancel), .{ .size = 13 }).clicked;
    const ok = ui.button(c, if (empty) L.trash.text(.emptyAction) else L.common.text(.deletePermanently), .{ .size = 13, .variant = .danger }).clicked or c.input.key == .enter;
    c.end();
    d.end();
    if (ok) {
        if (c.input.key == .enter) c.input.key = null;
        t.confirm_dlg.close();
        if (empty) bin.confirmEmpty(w) else bin.confirmDelete(w);
    } else if (cancel or !t.confirm_dlg.open) {
        t.confirm_dlg.close();
        v.confirm = .none;
    }
}

/// Ctrl+A, Delete and Escape in the Recycle Bin (keymap.zig).
pub fn keys(w: *Win, c: *ui.Context) void {
    const v = &w.trash;
    if (v.confirm != .none or c.text_had_keys) return;
    if (c.shortcut(.{ .key = 'a', .cmd = true })) return v.selectAll(bin.visible(c.alloc(), w.ex.bin.items, v));
    if (c.input.key == .delete and v.selected.items.len > 0) {
        c.input.key = null;
        c.changed = true;
        return v.askDelete(@ptrCast(v.selected.items));
    }
    if (c.input.key == .escape and v.selected.items.len > 0) {
        c.input.key = null;
        c.changed = true;
        v.clearSelection();
    }
}
