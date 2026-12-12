//! The bridge between a pane's selection (paths, in the tabs store) and its
//! list widget's bitset, and what list results do: choose, open, menus,
//! start a file drag, focus the pane.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const vlist = @import("../widgets/virtual_list.zig");
const marquee = @import("../widgets/marquee.zig");
const PaneUi = @import("../shell/state.zig").PaneUi;
const shell_menu = @import("shell_menu.zig");
const Win = glue.Win;
const PaneId = app.pane.PaneId;

pub fn idOf(i: usize) PaneId {
    return if (i == 0) .left else .right;
}

/// Rebuilds the bitset from the pane's selected paths when either changed.
pub fn sync(w: *Win, c: *ui.Context, id: PaneId) void {
    const ts = &w.tabs;
    const p = &w.view.panes[@backingInt(id)];
    const list = ts.visibleEntries(id);
    const pane = ts.paneState(id);
    var h = std.hash.Wyhash.init(ts.version);
    h.update(std.mem.asBytes(&@intFromPtr(list.ptr)));
    h.update(std.mem.asBytes(&list.len));
    h.update(std.mem.asBytes(&w.listing_gen));
    const sig = h.final() | 1;
    if (sig == p.sel_sig and p.sel.len() == list.len) return;
    p.sel_sig = sig;
    p.sel.resize(p.gpa, list.len) catch return;
    p.sel.clear();
    p.sel.anchor = null;
    p.sel.cursor = null;
    if (pane.selected.items.len == 0 and pane.focus == null) {
        p.list.cursor = null;
        return;
    }
    var set: std.StringHashMapUnmanaged(void) = .empty;
    const a = c.alloc();
    for (pane.selected.items) |s| set.put(a, s, {}) catch {};
    for (list, 0..) |e, i| {
        if (set.contains(e.path)) p.sel.bits.set(i);
        if (pane.anchor) |an| if (std.mem.eql(u8, an, e.path)) {
            p.sel.anchor = i;
        };
        if (pane.focus) |f| if (std.mem.eql(u8, f, e.path)) {
            p.sel.cursor = i;
        };
    }
    p.list.cursor = p.sel.cursor;
}

/// Writes the bitset back to the pane (after the list changed it).
pub fn writeBack(w: *Win, c: *ui.Context, id: PaneId) void {
    const ts = &w.tabs;
    const p = &w.view.panes[@backingInt(id)];
    const list = ts.visibleEntries(id);
    const a = c.alloc();
    var paths: std.ArrayList([]const u8) = .empty;
    var it = p.sel.iterator();
    while (it.next()) |i| if (i < list.len) paths.append(a, list[i].path) catch {};
    const cur = p.list.cursor orelse p.sel.cursor;
    const focus_path: ?[]const u8 = if (cur) |i| (if (i < list.len) list[i].path else null) else null;
    const anchor: ?[]const u8 = if (p.sel.anchor) |i| (if (i < list.len) list[i].path else null) else focus_path;
    ts.setSelection(paths.items, id, anchor, focus_path) catch {};
    // The store's version moved: keep the bitset as it is.
    sync(w, c, id);
}

/// A list's result for pane `id`: selection, marquee, open, menus, drag.
pub fn handle(w: *Win, c: *ui.Context, id: PaneId, r: *vlist.Result, with_marquee: bool) void {
    const ts = &w.tabs;
    const idx = @backingInt(id);
    const p = &w.view.panes[idx];
    const list = ts.visibleEntries(id);
    const before = selectionHash(p);
    const cursor_before = p.list.cursor;
    if (with_marquee and w.ui.inline_rename == null and !w.view.drag.pending) _ = marquee.update(c, &p.marquee, &p.list, &p.sel, r, .{});
    r.apply(&p.sel, &p.list);
    if (r.pressed != null or r.blank_pressed or r.menu != null or r.blank_menu) {
        if (ts.activePane() != id or ts.keyboard_zone != .files) ts.setActivePane(id);
        ts.setKeyboardZone(.files);
    }
    if (selectionHash(p) != before or p.list.cursor != cursor_before) writeBack(w, c, id);
    if (r.activated) |i| if (i < list.len) {
        // Opening clears a rename in progress.
        if (w.ui.inline_rename != null) glue.actions.commitRename(w);
        glue.actions.openEntry(w, list[i], id);
        return;
    };
    if (r.pressed) |i| if (i < list.len and !c.input.shift and !c.input.adding()) beginDrag(w, c, id, i);
    // Shift+right-click: the native Windows menu (VeloFiles' useShellMenu).
    if ((r.menu != null or r.blank_menu) and c.input.shift) {
        p.entry_menu.close();
        p.blank_menu.close();
        if (r.menu != null) {
            var paths: std.ArrayList([]const u8) = .empty;
            for (chosen(w, c, id)) |e| paths.append(c.alloc(), e.path) catch {};
            if (paths.items.len > 0) shell_menu.native(w, paths.items, false);
        } else shell_menu.native(w, &.{ts.paneState(id).path}, true);
        return;
    }
    if (r.menu) |_| {
        p.blank_menu.close();
        p.entry_menu.openAt(r.menu_at);
    } else if (r.blank_menu) {
        p.entry_menu.close();
        if (p.sel.count() > 0) {
            p.sel.clear();
            writeBack(w, c, id);
        }
        p.blank_menu.openAt(c.input.mouse);
    }
}

fn selectionHash(p: *const PaneUi) u64 {
    var h = std.hash.Wyhash.init(0);
    var it = p.sel.iterator();
    while (it.next()) |i| h.update(std.mem.asBytes(&i));
    return h.final();
}

/// A press on an entry: a drag starts once the pointer moves far enough.
pub fn beginDrag(w: *Win, c: *ui.Context, id: PaneId, i: usize) void {
    const ts = &w.tabs;
    const v = &w.view;
    const list = ts.visibleEntries(id);
    if (app.paths.isVirtualView(ts.paneState(id).path)) return;
    v.clearDrag();
    v.drag.pending = true;
    v.drag.start = c.input.mouse;
    v.drag.from_pane = @intCast(@backingInt(id));
    v.drag.from_sidebar = false;
    const p = &v.panes[@backingInt(id)];
    var it = p.sel.iterator();
    while (it.next()) |k| if (k < list.len) {
        const copy = v.gpa.dupe(u8, list[k].path) catch continue;
        v.drag.paths.append(v.gpa, copy) catch v.gpa.free(copy);
    };
    if (v.drag.paths.items.len == 0) {
        const copy = v.gpa.dupe(u8, list[i].path) catch return;
        v.drag.paths.append(v.gpa, copy) catch v.gpa.free(copy);
    }
    const e = list[i];
    v.drag.label = e.name;
    v.drag.icon = app.format.iconForEntry(e).name;
}

/// Scrolls the focused entry into view when the store asks (selection_scroll_seq).
pub fn reveal(w: *Win, id: PaneId) void {
    const ts = &w.tabs;
    const p = &w.view.panes[@backingInt(id)];
    if (p.scroll_seq == ts.selection_scroll_seq) return;
    p.scroll_seq = ts.selection_scroll_seq;
    if (p.sel.cursor orelse p.sel.first()) |i| p.list.reveal = i;
}

/// Gives the list the keyboard when the store asks (focus_pane_seq).
pub fn focus(w: *Win, c: *ui.Context, id: PaneId, list_id: u64) void {
    const ts = &w.tabs;
    const p = &w.view.panes[@backingInt(id)];
    if (p.focus_seq == ts.focus_pane_seq) return;
    if (ts.activePane() != id) return;
    p.focus_seq = ts.focus_pane_seq;
    if (list_id != 0) c.focus = list_id;
}

/// The entries chosen in pane `id`, in order (frame memory).
pub fn chosen(w: *Win, c: *ui.Context, id: PaneId) []const fs.FileEntry {
    const list = w.tabs.visibleEntries(id);
    const p = &w.view.panes[@backingInt(id)];
    var out: std.ArrayList(fs.FileEntry) = .empty;
    var it = p.sel.iterator();
    while (it.next()) |i| if (i < list.len) out.append(c.alloc(), list[i]) catch {};
    return out.items;
}
