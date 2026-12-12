//! BatchRenameDialog (`batch-rename-dialog`): mode tabs (replace, prefix
//! and suffix, numbering, case and extension), their options, and a live
//! preview of every new name with its status (app/batch_rename.zig plans
//! it, collisions with the folder included). Rename applies the ready
//! items through a two-phase rename with one undo record.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const L = @import("../../i18n/i18n.zig").L;
const parts = @import("parts.zig");
const state = @import("state.zig");
const Win = glue.Win;
const br = app.batch_rename;

const separators = [_][]const u8{ "_", "-", " ", "" };

/// The planner options from the dialog's fields.
pub fn options(b: *const state.BatchUi) br.Options {
    const start = std.fmt.parseInt(i64, app.strings.trim(b.start.text()), 10) catch 1;
    return .{
        .mode = std.enums.values(br.Mode)[@min(b.mode, 3)],
        .find = b.find.text(),
        .replace = b.replace.text(),
        .case_sensitive = b.case_sensitive,
        .include_extension = b.include_ext,
        .prefix = b.prefix.text(),
        .suffix = b.suffix.text(),
        .base_name = b.base.text(),
        .start_number = start,
        .pad_digits = @intCast(b.pad + 1),
        .number_position = if (b.position == 1) .prefix else .suffix,
        .separator = separators[@min(b.sep, 3)],
        .case_transform = std.enums.values(br.CaseTransform)[@min(b.case, 5)],
        .new_extension = b.ext.text(),
    };
}

fn reasonText(r: br.Reason) []const u8 {
    return switch (r) {
        .empty => L.batchRename.text(.errEmpty),
        .invalid => L.batchRename.text(.errInvalid),
        .trailing => L.batchRename.text(.errTrailing),
        .invalid_chars => L.batchRename.text(.errInvalidChars),
        .duplicate_batch => L.batchRename.text(.errDuplicateBatch),
        .already_exists => L.batchRename.text(.errAlreadyExists),
    };
}

pub fn view(w: *Win, c: *ui.Context) void {
    const s = &w.view.dlg;
    const dlg = w.ui.dialog orelse return parts.hide(&s.batch);
    const entries = switch (dlg) {
        .batch_rename => |x| x.entries,
        else => return parts.hide(&s.batch),
    };
    const b = &s.b;
    if (parts.opening(&s.batch)) {
        b.* = .{};
        b.start.set("1");
        s.focus = true;
    }
    const box = ui.dialog(c, &s.batch, .{ .width = .{ .px = 640 } }) orelse return close(w);
    _ = c.open(.{ .width = .fill, .gap = 10 }, "batch-rename-dialog");
    parts.title(c, "pencil", .primary, L.batchRename.t(c, .title, .{ .count = c.print("{d}", .{entries.len}) }));
    ui.text(c, L.batchRename.text(.description), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted, .wrap = true });
    const modes = [_][]const u8{ L.batchRename.text(.modeReplace), L.batchRename.text(.modeAffix), L.batchRename.text(.modeNumber), L.batchRename.text(.modeCase) };
    _ = ui.tabs(c, &modes, &b.mode, .{});
    fields(c, s);
    var plan = br.plan(w.ex.gpa, entries, options(b), glue.actions_extra.siblingNames(w, c.alloc())) catch {
        c.end();
        box.end();
        return;
    };
    defer plan.deinit();
    preview(c, &plan);
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12, .align_items = .center, .padding = .{ .top = 4 } }, null);
    ui.text(c, L.batchRename.t(c, .changedOf, .{ .changed = c.print("{d}", .{plan.changed_count}), .total = c.print("{d}", .{entries.len}) }), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted });
    if (plan.error_count > 0) ui.text(c, if (plan.error_count == 1) L.batchRename.text(.issueOne) else L.batchRename.t(c, .issueMany, .{ .count = c.print("{d}", .{plan.error_count}) }), .{ .size = theme.fontSize(c, 12), .color = c.theme.danger });
    ui.spacer(c);
    _ = c.open(.{}, "batch-rename-cancel");
    const cancel = ui.button(c, L.common.text(.cancel), .{ .size = 13 }).clicked;
    c.end();
    const can = plan.error_count == 0 and plan.changed_count > 0;
    _ = c.open(.{}, "batch-rename-submit");
    const label = if (plan.changed_count == 1) L.batchRename.text(.renameOne) else L.batchRename.t(c, .renameMany, .{ .count = c.print("{d}", .{plan.changed_count}) });
    const ok = ui.button(c, label, .{ .size = 13, .variant = .primary, .disabled = !can }).clicked;
    c.end();
    c.end();
    c.end();
    box.end();
    if (ok and can) {
        if (glue.actions_extra.applyBatchRename(w, &plan)) close(w);
    } else if (cancel or !s.batch.open) close(w);
}

fn close(w: *Win) void {
    w.view.dlg.batch.close();
    w.ui.closeDialog();
}

fn input(c: *ui.Context, s: *state.DialogState, buf: *ui.TextBuffer, title: []const u8, placeholder: []const u8, key: []const u8, focus: bool) void {
    _ = c.open(.{ .grow = 1, .gap = 4 }, null);
    parts.label(c, title);
    var f = focus and s.focus;
    _ = parts.field(c, buf, &f, key, .{ .width = .fill, .placeholder = placeholder });
    if (focus) s.focus = false;
    c.end();
}

fn row(c: *ui.Context) void {
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12, .align_items = .end }, null);
}

fn fields(c: *ui.Context, s: *state.DialogState) void {
    const b = &s.b;
    _ = c.open(.{ .width = .fill, .gap = 8, .min_height = 110 }, null);
    defer c.end();
    switch (b.mode) {
        0 => {
            row(c);
            input(c, s, &b.find, L.batchRename.text(.find), L.batchRename.text(.findPlaceholder), "batch-find-input", true);
            input(c, s, &b.replace, L.batchRename.text(.replaceWith), L.batchRename.text(.replacePlaceholder), "batch-replace-input", false);
            c.end();
            row(c);
            _ = ui.checkbox(c, L.batchRename.text(.matchCase), &b.case_sensitive);
            _ = ui.checkbox(c, L.batchRename.text(.includeExt), &b.include_ext);
            c.end();
        },
        1 => {
            row(c);
            input(c, s, &b.prefix, L.batchRename.text(.prefix), L.batchRename.text(.prefixPlaceholder), "batch-prefix-input", true);
            input(c, s, &b.suffix, L.batchRename.text(.suffix), L.batchRename.text(.suffixPlaceholder), "batch-suffix-input", false);
            c.end();
        },
        2 => {
            row(c);
            input(c, s, &b.base, L.batchRename.text(.baseName), L.batchRename.text(.baseNamePlaceholder), "batch-base-input", true);
            input(c, s, &b.start, L.batchRename.text(.startAt), "1", "batch-start-input", false);
            c.end();
            row(c);
            const pads = [_][]const u8{ L.batchRename.t(c, .digits, .{ .count = "1" }), L.batchRename.t(c, .digits, .{ .count = "2" }), L.batchRename.t(c, .digits, .{ .count = "3" }), L.batchRename.t(c, .digits, .{ .count = "4" }) };
            picker(c, L.batchRename.text(.padding), &b.pad, &pads, &b.pad_select);
            const pos = [_][]const u8{ L.batchRename.text(.suffix), L.batchRename.text(.prefix) };
            picker(c, L.batchRename.text(.position), &b.position, &pos, &b.pos_select);
            const seps = [_][]const u8{ L.batchRename.text(.sepUnderscore), L.batchRename.text(.sepDash), L.batchRename.text(.sepSpace), L.batchRename.text(.sepNone) };
            picker(c, L.batchRename.text(.separator), &b.sep, &seps, &b.sep_select);
            c.end();
        },
        else => {
            row(c);
            const cases = [_][]const u8{ L.batchRename.text(.caseKeep), L.batchRename.text(.caseLower), L.batchRename.text(.caseUpper), L.batchRename.text(.caseTitle), L.batchRename.text(.caseKebab), L.batchRename.text(.caseSnake) };
            picker(c, L.batchRename.text(.nameCasing), &b.case, &cases, &b.case_select);
            input(c, s, &b.ext, L.batchRename.text(.newExtension), L.batchRename.text(.newExtensionPlaceholder), "batch-ext-input", true);
            c.end();
        },
    }
}

fn picker(c: *ui.Context, title: []const u8, sel: *usize, opts: []const []const u8, st: *ui.SelectState) void {
    _ = c.open(.{ .grow = 1, .gap = 4 }, null);
    parts.label(c, title);
    _ = ui.select(c, sel, opts, st, .{ .width = .fill, .size = theme.fontSize(c, 13), .label = title });
    c.end();
}

fn preview(c: *ui.Context, plan: *const br.Plan) void {
    const th = c.theme;
    const tk = theme.tokens(c);
    _ = c.open(.{ .width = .fill, .height = .{ .px = 220 }, .scroll = true, .radius = 8, .background = tk.secondary, .padding = .all(6), .gap = 2 }, "batch-preview");
    defer c.end();
    const shown = @min(plan.items.len, 300);
    for (plan.items[0..shown], 0..) |it, i| {
        c.next_key_int = i;
        _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .padding = .xy(6, 3), .align_items = .center }, null);
        const fi = icons.forFile(it.entry.name, it.entry.is_dir, icons.kindOf(it.entry.kind));
        icons.icon(c, fi.name, .{ .size = 14, .tone = fi.tone });
        _ = c.open(.{ .width = .{ .px = 200 } }, null);
        common.fitText(c, it.entry.name, .{ .size = theme.fontSize(c, 12), .color = th.muted }, 200);
        c.end();
        icons.icon(c, "arrow-right", .{ .size = 12, .tone = .muted });
        _ = c.open(.{ .grow = 1 }, null);
        const changed = it.status != .unchanged;
        common.fitText(c, it.next_name, .{ .size = theme.fontSize(c, 12), .weight = if (changed) .medium else .regular, .color = switch (it.status) {
            .unchanged => th.muted,
            .ready => th.text,
            .conflict, .invalid => th.danger,
        } }, 230);
        c.end();
        if (it.reason) |r| ui.text(c, reasonText(r), .{ .size = theme.fontSize(c, 11), .color = th.danger });
        c.end();
    }
}
