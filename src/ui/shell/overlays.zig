//! What lies over the window: the transfer progress banner (above the
//! status bar), toasts, and the dialogs: confirm a permanent delete, name a
//! new folder or file, answer a transfer conflict.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const feedback = @import("../widgets/feedback.zig");
const fs = @import("../../core/fs/fs.zig");
const L = @import("../../i18n/i18n.zig").L;
const quicklook = @import("../quicklook/quicklook.zig");
const Win = glue.Win;
const actions = glue.actions;

/// The transfers of this window, newest last.
pub fn banner(w: *Win, c: *ui.Context) void {
    const ex = w.ex;
    const a = c.alloc();
    var open: std.ArrayList([]const u8) = .empty;
    for (ex.wins.items) |o| open.append(a, o.id) catch {};
    const list = ex.transfers.forWindow(a, w.id, open.items) catch return;
    for (list, 0..) |t, i| {
        c.next_key_int = i;
        _ = c.open(.{ .width = .fill, .padding = .xy(8, 4) }, null);
        const folder = app.paths.folderTitle(t.dest_dir);
        const title = switch (t.kind) {
            .copy => L.transfer.t(c, .copyingTo, .{ .folder = folder }),
            .move => L.transfer.t(c, .movingTo, .{ .folder = folder }),
            .delete => L.transfer.text(.deletingItems),
            .trash => L.transfer.text(.trashingItems),
            .compress => L.transfer.text(.compressingArchive),
            .extract => L.transfer.text(.extractingArchive),
        };
        var b1: [32]u8 = undefined;
        var b2: [32]u8 = undefined;
        const detail = if (t.cancelling)
            L.transfer.text(.cancelling)
        else if (t.total_bytes > 0)
            c.print("{s} / {s}  ·  {d} / {d}", .{ app.format.bytes(&b1, t.transferred_bytes), app.format.bytes(&b2, t.total_bytes), t.processed_items, t.total_items })
        else
            c.print("{d} / {d}", .{ t.processed_items, t.total_items });
        const progress: ?f32 = if (t.total_bytes > 0)
            @floatCast(@as(f64, @floatFromInt(t.transferred_bytes)) / @as(f64, @floatFromInt(t.total_bytes)))
        else if (t.total_items > 0)
            @floatCast(@as(f64, @floatFromInt(t.processed_items)) / @as(f64, @floatFromInt(t.total_items)))
        else
            null;
        const r = feedback.progressBanner(c, .{
            .title = title,
            .detail = detail,
            .progress = progress,
            .icon = switch (t.kind) {
                .move => "scissors",
                .delete, .trash => "trash-2",
                .compress, .extract => "file-archive",
                .copy => "copy",
            },
            .cancel_label = L.common.text(.cancel),
            .pausable = t.canPause(),
            .paused = t.paused,
            .pause_label = (if (t.paused) L.transfer.text(.@"resume") else L.transfer.text(.pause)),
        });
        c.end();
        if (r.cancel) actions.cancelTransfer(w, t.task_key);
        if (r.toggle_pause) actions.togglePauseTransfer(w, t.task_key);
    }
}

pub fn view(w: *Win, c: *ui.Context) void {
    toasts(w, c);
    quickLook(w, c);
    confirmDialog(w, c);
    recycleFallback(w, c);
    entryDialog(w, c);
    conflictDialog(w, c);
    @import("../dialogs/dialogs.zig").view(w, c);
}

fn toasts(w: *Win, c: *ui.Context) void {
    const items = w.ui.toasts.items.items;
    if (items.len == 0) return;
    const list = c.alloc().alloc(feedback.Toast, items.len) catch return;
    for (items, list) |t, *o| o.* = .{ .message = t.message, .kind = switch (t.tone) {
        .success => .success,
        .info => .info,
        .warning => .warning,
        .@"error" => .err,
    } };
    const r = feedback.toastStack(c, list, .{ .bottom = @max(theme.metrics(c).status_bar, w.view.dock_height) + 12, .dismiss_label = L.toast.text(.dismiss) });
    if (r.dismissed) |i| if (i < items.len) w.ui.toasts.dismiss(items[i].id);
}

fn dialogTitle(c: *ui.Context, icon: []const u8, tone: icons.Tone, title: []const u8) void {
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    icons.icon(c, icon, .{ .size = 18, .tone = tone });
    ui.text(c, title, .{ .size = theme.fontSize(c, 15), .weight = .semibold, .wrap = true });
    c.end();
}

fn confirmDialog(w: *Win, c: *ui.Context) void {
    const v = &w.view;
    const confirm = w.confirm orelse {
        v.confirm_dlg.open = false;
        return;
    };
    if (!v.confirm_dlg.open and !v.confirm_dlg.shown) v.confirm_dlg.show();
    const d = ui.dialog(c, &v.confirm_dlg, .{ .width = .{ .px = 400 } }) orelse {
        w.clearConfirm();
        return;
    };
    dialogTitle(c, "trash-2", .destructive, if (confirm.paths.len == 1)
        L.actions.t(c, .deletePermOneTitle, .{ .name = confirm.names })
    else
        L.actions.t(c, .deletePermManyTitle, .{ .count = c.print("{d}", .{confirm.paths.len}) }));
    ui.text(c, L.actions.text(.deletePermDesc), .{ .size = theme.fontSize(c, 13), .color = c.theme.muted, .wrap = true });
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 8 } }, null);
    const cancel = ui.button(c, L.common.text(.cancel), .{ .size = 13 }).clicked;
    const ok = ui.button(c, L.common.text(.deletePermanently), .{ .size = 13, .variant = .danger }).clicked or c.input.key == .enter;
    c.end();
    d.end();
    if (ok) {
        if (c.input.key == .enter) c.input.key = null;
        v.confirm_dlg.close();
        actions.confirmDelete(w);
    } else if (cancel or !v.confirm_dlg.open) {
        v.confirm_dlg.close();
        w.clearConfirm();
    }
}

/// The bin refused a recycle (too large, no bin on the drive): delete for
/// good instead? (VeloFiles' recycle fallback alert.)
fn recycleFallback(w: *Win, c: *ui.Context) void {
    const dlg = &w.view.trash.fallback_dlg;
    const prompt = if (w.recycle_fallback) |*p| p else {
        dlg.open = false;
        return;
    };
    if (!dlg.open and !dlg.shown) dlg.show();
    const d = ui.dialog(c, dlg, .{ .width = .{ .px = 440 } }) orelse return glue.trash_ops.answerFallback(w, false);
    const text = glue.trash_ops.fallbackText(c, prompt);
    dialogTitle(c, "alert-circle", .warning, text.title);
    ui.text(c, text.desc, .{ .size = theme.fontSize(c, 13), .color = c.theme.muted, .wrap = true });
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 8 } }, null);
    const cancel = ui.button(c, L.common.text(.cancel), .{ .size = 13 }).clicked;
    const ok = ui.button(c, L.common.text(.deletePermanently), .{ .size = 13, .variant = .danger }).clicked;
    c.end();
    d.end();
    if (ok or cancel or !dlg.open) {
        dlg.close();
        glue.trash_ops.answerFallback(w, ok);
    }
}

/// The Quick Look modal of `w.ui.quick_look` (Space).
fn quickLook(w: *Win, c: *ui.Context) void {
    const e = w.ui.quick_look orelse {
        if (w.ql.path != null) w.ql.clear();
        return;
    };
    const visible = w.tabs.visibleEntries(null);
    const r = quicklook.view(c, &w.ql, .{ .entry = e, .can_step = visible.len > 1, .tz_min = w.ex.tz_min });
    if (r.step != 0) {
        if (w.ui.stepQuickLook(visible, r.step) catch null) |next| w.tabs.setSelection(&.{next.path}, null, next.path, next.path) catch {};
    } else if (r.open_external) {
        // The entry's strings belong to the Quick Look state: open first.
        actions.openEntry(w, e, w.tabs.activePane());
        w.ui.closeQuickLook();
        w.ql.clear();
    } else if (r.open_with) {
        glue.shell_actions.run(w, .open_with, e.path);
    } else if (r.unlock_archive) {
        if (app.archive_path.parse(c.alloc(), e.path) catch null) |p| glue.archive_ops.unlock(w, p.archive, false);
        w.ql.clear();
    } else if (r.close) {
        w.ui.closeQuickLook();
        w.ql.clear();
    }
}

fn entryDialog(w: *Win, c: *ui.Context) void {
    const v = &w.view;
    const dlg = w.ui.dialog orelse {
        v.entry_dlg.open = false;
        return;
    };
    const folder = switch (dlg) {
        .new_folder => true,
        .new_file => false,
        else => return,
    };
    if (!v.entry_dlg.open and !v.entry_dlg.shown) {
        v.entry_dlg.show();
        v.dialog_name.set(if (folder) L.dialogs.text(.newFolderDefault) else "");
        v.dialog_name.select(0, v.dialog_name.len);
        v.dialog_focus = true;
    }
    const d = ui.dialog(c, &v.entry_dlg, .{ .width = .{ .px = 380 } }) orelse {
        w.ui.closeDialog();
        return;
    };
    dialogTitle(c, if (folder) "folder-plus" else "file-plus", if (folder) .folder else .primary, (if (folder) L.dialogs.text(.newFolderTitle) else L.dialogs.text(.newFileTitle)));
    _ = c.open(.{ .width = .fill }, "dialog-name-input");
    if (v.dialog_focus) {
        c.focus = c.peekId(null);
        v.dialog_focus = false;
    }
    const r = ui.textField(c, &v.dialog_name, .{ .width = .fill, .placeholder = L.dialogs.text(.enterName) });
    c.end();
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 8 } }, null);
    const cancel = ui.button(c, L.common.text(.cancel), .{ .size = 13 }).clicked;
    const ok = ui.button(c, L.common.text(.create), .{ .size = 13, .variant = .primary }).clicked or r.submitted;
    c.end();
    d.end();
    if (ok) {
        if (actions.createEntry(w, v.dialog_name.text(), folder)) {
            v.entry_dlg.close();
            w.ui.closeDialog();
        }
    } else if (cancel or !v.entry_dlg.open) {
        v.entry_dlg.close();
        w.ui.closeDialog();
    }
}

fn conflictDialog(w: *Win, c: *ui.Context) void {
    const v = &w.view;
    const p = w.ui.conflict orelse {
        v.conflict_dlg.open = false;
        return;
    };
    if (!v.conflict_dlg.open and !v.conflict_dlg.shown) v.conflict_dlg.show();
    const d = ui.dialog(c, &v.conflict_dlg, .{ .width = .{ .px = 460 }, .dismissible = false }) orelse {
        actions.answerConflict(w, .cancel, false);
        return;
    };
    const th = c.theme;
    dialogTitle(c, "alert-circle", .warning, L.conflict.t(c, .title, .{ .name = p.source.name }));
    ui.text(c, L.conflict.t(c, .conflictOf, .{ .current = c.print("{d}", .{p.conflict_index + 1}), .total = c.print("{d}", .{p.total_conflicts}) }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    entryCard(c, L.conflict.text(.incoming), p.source);
    entryCard(c, L.conflict.text(.existing), p.existing);
    ui.text(c, L.conflict.t(c, .inFolder, .{ .folder = p.dest_dir }), .{ .size = theme.fontSize(c, 12), .color = th.muted, .wrap = true });
    if (p.total_conflicts > 1) _ = ui.checkbox(c, L.conflict.t(c, .applyAll, .{ .count = c.print("{d}", .{p.total_conflicts}) }), &v.conflict_all);
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 8 } }, null);
    var choice: ?app.ui_state.ConflictChoice = null;
    if (ui.button(c, L.common.text(.cancel), .{ .size = 13, .variant = .ghost }).clicked) choice = .cancel;
    if (ui.button(c, L.conflict.text(.skip), .{ .size = 13 }).clicked) choice = .skip;
    if (ui.button(c, L.conflict.text(.keepBoth), .{ .size = 13 }).clicked) choice = .keep_both;
    if (ui.button(c, L.conflict.text(.overwrite), .{ .size = 13, .variant = .primary }).clicked) choice = .overwrite;
    c.end();
    d.end();
    if (choice == null and !v.conflict_dlg.open) choice = .cancel;
    if (choice) |ch| {
        v.conflict_dlg.close();
        const all = v.conflict_all;
        v.conflict_all = false;
        actions.answerConflict(w, ch, all);
    }
}

fn entryCard(c: *ui.Context, heading: []const u8, e: fs.FileEntry) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    _ = c.open(.{ .direction = .row, .width = .fill, .padding = .all(10), .gap = 10, .align_items = .center, .radius = 8, .background = tk.secondary }, null);
    const fi = icons.forFile(e.name, e.is_dir, icons.kindOf(e.kind));
    icons.icon(c, fi.name, .{ .size = 22, .tone = fi.tone });
    _ = c.open(.{ .gap = 2, .grow = 1 }, null);
    ui.text(c, heading, .{ .size = theme.fontSize(c, 11), .weight = .semibold, .color = th.muted });
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 13), .weight = .medium });
    var b: [32]u8 = undefined;
    var d: [32]u8 = undefined;
    const date = app.format.date(&d, e.modified_ms, 0);
    ui.text(c, if (e.is_dir) date else c.print("{s}  ·  {s}", .{ app.format.bytes(&b, e.size), date }), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    c.end();
    c.end();
}
