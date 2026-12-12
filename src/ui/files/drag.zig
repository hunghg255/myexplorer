//! Dragging files inside the window: a press on an entry arms a drag
//! (select.beginDrag); past 6 px it is active, views add the drop targets
//! they draw (folders, panes, sidebar rows, the tab bar), and letting go
//! drops on the best target under the pointer (app/drag_drop rules).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const feedback = @import("../widgets/feedback.zig");
const L = @import("../../i18n/i18n.zig").L;
const sidebar = @import("../sidebar/sidebar.zig");
const Win = glue.Win;
const dd = app.drag_drop;

const threshold: f32 = 6;

/// The rect box `box` had in the last frame.
pub fn lastRect(c: *ui.Context, box: u32) ?dd.Rect {
    const r = c.rects.get(c.node(box).id) orelse return null;
    return .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h };
}

/// Makes box `box` a drop target; highlights it while hovered.
pub fn target(w: *Win, c: *ui.Context, box: u32, t: dd.Target) void {
    if (!w.view.drag.active) return;
    const rect = lastRect(c, box) orelse return;
    var x = t;
    x.rect = rect;
    w.view.addTarget(x);
    if (w.view.hovered(t.id)) {
        const tk = theme.tokens(c);
        const n = c.node(box);
        n.style.background = tk.drop_fill;
        n.style.border = tk.drop_border;
    }
}

/// A folder entry's row or cell (priority 30).
pub fn folderTarget(w: *Win, c: *ui.Context, box: u32, e: fs.FileEntry) void {
    if (!e.is_dir or app.paths.isArchiveView(e.path)) return;
    target(w, c, box, .{ .id = e.path, .kind = .folder, .dest_path = e.path, .priority = 30, .rect = undefined });
}

/// Called last in the frame: arms, moves, draws and drops the drag.
pub fn finish(w: *Win, c: *ui.Context) void {
    const v = &w.view;
    const d = &v.drag;
    if (!d.pending and !d.active) return;
    if (!c.input.down and !c.input.released) {
        v.clearDrag();
        return;
    }
    const mouse = c.input.mouse;
    if (d.pending and !d.active) {
        const dx = mouse.x - d.start.x;
        const dy = mouse.y - d.start.y;
        if (dx * dx + dy * dy < threshold * threshold) {
            if (c.input.released) v.clearDrag();
            return;
        }
        // A marquee or a rename in progress keeps the press.
        if (w.ui.inline_rename != null or v.panes[d.from_pane].marquee.active) {
            v.clearDrag();
            return;
        }
        d.active = true;
        d.pending = false;
        c.changed = true;
        return;
    }
    if (d.from_sidebar) return sidebarDrag(w, c);
    // Out of the window (±4 px): the OS drag takes over (other apps).
    if (!c.input.released and dd.leftWindow(mouse.x, mouse.y, c.size.w, c.size.h)) {
        const a0 = c.alloc();
        const paths = app.strings.dupeList(a0, d.paths.items) catch return;
        v.clearDrag();
        c.changed = true;
        _ = glue.shell_actions.dragOut(w, paths);
        return;
    }
    d.copy = c.input.adding();
    const a = c.alloc();
    const fd = glue.drop.fileDrag(w, a, d.paths.items, d.copy, d.from_sidebar);
    const hit = dd.hitTest(mouse.x, mouse.y, fd, v.targets.items);
    if (hit != v.hover_target) c.changed = true;
    v.hover_target = hit;
    if (c.input.released) {
        if (hit) |i| glue.drop.drop(w, fd, v.targets.items[i]);
        v.clearDrag();
        c.changed = true;
        return;
    }
    var hint: []const u8 = "";
    if (hit) |i| {
        const t = v.targets.items[i];
        const name = if (t.label.len > 0) t.label else app.paths.folderTitle(t.dest_path);
        hint = switch (dd.dropAction(fd, t)) {
            .transfer => |x| if (x.mode == .copy) L.dragGhost.t(c, .copyTo, .{ .label = name }) else L.dragGhost.t(c, .moveTo, .{ .label = name }),
            .pin_folders => L.dragGhost.text(.pinToFavorites),
            .open_folders_in_tabs => L.dragGhost.text(.openInNewTab),
            .add_to_shelf => L.dragGhost.text(.addToShelf),
            .tag => |col| L.dragGhost.t(c, .addTag, .{ .label = @tagName(col) }),
            .none => "",
        };
    }
    feedback.dragGhost(c, .{ .label = d.label, .icon = d.icon, .count = d.paths.items.len, .copy = d.copy, .hint = hint });
    c.animationFrame();
}

/// A sidebar shortcut dragged over the grid and Favorites slots.
fn sidebarDrag(w: *Win, c: *ui.Context) void {
    const v = &w.view;
    const mouse = c.input.mouse;
    var hit: ?usize = null;
    for (v.targets.items, 0..) |t, i| {
        if (t.priority != 40 or !t.rect.contains(mouse.x, mouse.y)) continue;
        hit = i;
    }
    if (hit != v.hover_target) c.changed = true;
    v.hover_target = hit;
    if (c.input.released) {
        if (hit) |i| _ = sidebar.dropShortcut(w, v.targets.items[i]);
        v.clearDrag();
        c.changed = true;
        return;
    }
    feedback.dragGhost(c, .{ .label = v.drag.label, .icon = "folder", .icon_tone = .folder });
    c.animationFrame();
}
