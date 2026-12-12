//! Settings > Files & folders: hidden items, coloured file tags, folder
//! sizes, Windows Quick Access sync and the pinned context menu items
//! (reorder with the arrows, unpin, clear all, submenu badge).
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const w_ = @import("widgets.zig");

pub const kw_hidden = "files hidden items dotfiles system show";
pub const kw_tags = "files tags colored colour color labels dots red orange yellow green blue purple";
pub const kw_sizes = "files folder sizes auto calculate recursive cache";
pub const kw_quick = "files windows quick access sync pinned folders favorites import";
pub const kw_pinned = "files pinned context menu items extensions right click more options reorder unpin";

pub fn draw(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    if (x.show(.files, kw_hidden)) {
        if (w_.switchCard(c, L.settings.text(.hidden_title), L.settings.text(.hidden_desc), p.show_hidden, "settings-hidden")) |v| p.set(.show_hidden, v);
    }
    if (x.show(.files, kw_tags)) {
        if (w_.switchCard(c, L.settings.text(.fileTags_title), L.settings.text(.fileTags_desc), p.file_tags_enabled, "settings-file-tags")) |v| p.set(.file_tags_enabled, v);
    }
    if (x.show(.files, kw_sizes)) {
        if (w_.switchCard(c, L.settings.text(.folderSizes_title), L.settings.text(.folderSizes_desc), p.auto_calculate_folder_sizes, "settings-folder-sizes")) |v| p.set(.auto_calculate_folder_sizes, v);
    }
    if (x.show(.files, kw_quick)) quickAccess(x, c);
    if (x.show(.files, kw_pinned)) pinned(x, c);
}

fn quickAccess(x: *w_.Ctx, c: *ui.Context) void {
    const st = &x.svc.settings;
    const k = w_.card(c, L.settings.text(.quickAccess_title), L.settings.text(.quickAccess_desc), "settings-quick-access");
    const busy = st.quick_access == .syncing;
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    switch (st.quick_access) {
        .none, .syncing => {},
        .added => |n| w_.note(c, switch (n) {
            0 => L.settings.text(.quickAccess_upToDate),
            1 => L.settings.text(.quickAccess_syncedOne),
            else => L.settings.t(c, .quickAccess_syncedMany, .{ .count = c.print("{d}", .{n}) }),
        }),
        .failed => |m| ui.text(c, L.settings.t(c, .quickAccess_syncFailed, .{ .@"error" = m }), .{ .size = theme.fontSize(c, 12), .color = c.theme.danger }),
    }
    if (w_.action(c, if (busy) "loader" else "refresh-cw", if (busy) L.settings.text(.quickAccess_syncing) else L.settings.text(.quickAccess_syncNow), .normal, busy, "settings-quick-access-sync")) st.syncQuickAccess();
    c.end();
    k.body();
    k.end();
}

fn pinned(x: *w_.Ctx, c: *ui.Context) void {
    const p = x.prefs();
    const verbs = p.pinned_verbs.items;
    const k = w_.card(c, L.settings.text(.pinnedMenu_title), L.settings.text(.pinnedMenu_desc), "settings-pinned-menu");
    if (verbs.len > 0) {
        if (w_.action(c, "trash-2", L.common.text(.clearAll), .danger, false, "settings-pinned-clear")) p.clearPinnedVerbs();
    }
    k.body();
    if (verbs.len == 0) {
        _ = c.open(.{ .width = .fill, .padding = .all(12), .radius = 8, .border = c.theme.border, .background = theme.tokens(c).secondary }, null);
        w_.note(c, L.settings.text(.pinnedMenu_empty));
        c.end();
    } else {
        // Acted on after the list: the list is not changed while drawn.
        var act: ?struct { i: usize, op: enum { up, down, unpin } } = null;
        _ = c.open(.{ .width = .fill, .gap = 4 }, "settings-pinned-list");
        for (verbs, 0..) |vb, i| {
            c.next_key_int = i;
            _ = c.open(.{ .direction = .row, .width = .fill, .height = .{ .px = 36 }, .padding = .xy(10, 0), .gap = 8, .align_items = .center, .radius = 8, .border = c.theme.border, .background = c.theme.surface }, null);
            icons.icon(c, "grip-vertical", .{ .size = 14, .tone = .muted });
            icons.icon(c, "puzzle", .{ .size = 14, .tone = .muted });
            _ = c.open(.{ .grow = 1 }, null);
            ui.text(c, vb.label, .{ .size = theme.fontSize(c, 13) });
            c.end();
            if (vb.has_submenu) w_.badge(c, L.settings.text(.pinnedMenu_submenu));
            if (common.iconButton(c, "chevron-up", .{ .size = 24, .icon_size = 13, .disabled = i == 0, .label = L.settings.t(c, .pinnedMenu_dragA11y, .{ .label = vb.label }) }).clicked) act = .{ .i = i, .op = .up };
            if (common.iconButton(c, "chevron-down", .{ .size = 24, .icon_size = 13, .disabled = i + 1 == verbs.len, .label = L.settings.t(c, .pinnedMenu_dragA11y, .{ .label = vb.label }) }).clicked) act = .{ .i = i, .op = .down };
            if (common.iconButton(c, "pin-off", .{ .size = 24, .icon_size = 13, .tone = .muted, .label = L.settings.t(c, .pinnedMenu_unpinA11y, .{ .label = vb.label }) }).clicked) act = .{ .i = i, .op = .unpin };
            c.end();
        }
        c.end();
        if (act) |a| {
            const vb = verbs[a.i];
            switch (a.op) {
                .up => p.movePinnedVerb(vb.key, true, null),
                .down => p.movePinnedVerb(vb.key, false, null),
                .unpin => p.togglePinnedVerb(vb.key, vb.label, vb.icon_uri, vb.shortcut, vb.has_submenu) catch {},
            }
        }
    }
    k.end();
}
