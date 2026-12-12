//! The archive dialogs (VeloFiles' ExplorerDialogs): compress (name,
//! format, optional password), extract (destination with a folder
//! picker, show when complete) and the archive password prompt.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const fs = @import("../../core/fs/fs.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;
const parts = @import("parts.zig");
const Win = glue.Win;
const archive_ops = glue.archive_ops;

pub const formats = [_]fs.types.ArchiveFormat{ .zip, .seven_z, .tar_gz, .tar_xz, .tar };
const format_labels = [_][]const u8{ "ZIP", "7z", "TAR.GZ", "TAR.XZ", "TAR" };

/// zip and 7z carry a password.
fn takesPassword(f: fs.types.ArchiveFormat) bool {
    return f == .zip or f == .seven_z;
}

pub fn compress(w: *Win, c: *ui.Context) void {
    const s = &w.view.dlg;
    const dlg = w.ui.dialog orelse return parts.hide(&s.compress);
    const d = switch (dlg) {
        .compress => |x| x,
        else => return parts.hide(&s.compress),
    };
    if (parts.opening(&s.compress)) {
        s.name.set(d.default_name);
        s.name.select(0, s.name.len);
        s.secret.clear();
        s.format = 0;
        s.err = null;
        s.focus = true;
    }
    const box = ui.dialog(c, &s.compress, .{ .width = .{ .px = 420 } }) orelse return close(w);
    parts.title(c, "file-archive", .archive, L.dialogs.text(.compressTitle));
    parts.label(c, L.dialogs.text(.archiveName));
    const r = parts.field(c, &s.name, &s.focus, "dialog-compress-name-input", .{ .width = .fill, .placeholder = L.dialogs.text(.enterName) });
    parts.label(c, L.dialogs.text(.format));
    _ = ui.select(c, &s.format, &format_labels, &s.format_select, .{ .width = .fill, .label = L.dialogs.text(.format) });
    const fmt = formats[@min(s.format, formats.len - 1)];
    var r2: ui.TextFieldResult = .{};
    if (takesPassword(fmt)) {
        parts.label(c, L.dialogs.text(.compressPassword));
        _ = c.open(.{ .width = .fill }, "dialog-compress-password-input");
        r2 = ui.textField(c, &s.secret, .{ .width = .fill, .password = true, .placeholder = L.dialogs.text(.compressPasswordPlaceholder) });
        c.end();
    }
    parts.errorText(c, s.err);
    const b = parts.buttons(c, L.dialogs.text(.compressAction), .primary);
    box.end();
    if (b.ok or r.submitted or r2.submitted) {
        const name = app.strings.trim(s.name.text());
        if (name.len == 0) {
            s.err = L.dialogs.text(.enterName);
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const paths = app.strings.dupeList(a, d.paths) catch return;
        const n = a.dupe(u8, name) catch return;
        const pw = a.dupe(u8, if (takesPassword(fmt)) s.secret.text() else "") catch return;
        const dest = a.dupe(u8, w.tabs.paneState(d.pane).path) catch return;
        const pane = d.pane;
        s.secret.clear();
        s.compress.close();
        w.ui.closeDialog();
        archive_ops.startCompress(w, paths, dest, fmt, n, pw, pane);
    } else if (b.cancel or !s.compress.open) close(w);
}

fn close(w: *Win) void {
    const s = &w.view.dlg;
    s.compress.close();
    s.extract.close();
    s.secret.clear();
    w.ui.closeDialog();
}

pub fn extract(w: *Win, c: *ui.Context) void {
    const s = &w.view.dlg;
    const dlg = w.ui.dialog orelse return parts.hide(&s.extract);
    const d = switch (dlg) {
        .extract => |x| x,
        else => return parts.hide(&s.extract),
    };
    if (parts.opening(&s.extract)) {
        s.name.set(d.default_dest_dir);
        s.name.select(0, s.name.len);
        s.show_after = true;
        s.err = null;
        s.focus = true;
    }
    const box = ui.dialog(c, &s.extract, .{ .width = .{ .px = 480 } }) orelse return close(w);
    parts.title(c, "file-archive", .archive, L.dialogs.text(.extractTitle));
    ui.text(c, d.entry.name, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted });
    parts.label(c, L.dialogs.text(.extractDestLabel));
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center }, null);
    // A fixed width: a long path must not push the button out.
    _ = c.open(.{ .width = .{ .px = 330 }, .clip = true }, null);
    const r = parts.field(c, &s.name, &s.focus, "dialog-extract-dest-input", .{ .width = .fill, .placeholder = L.dialogs.text(.extractDestPlaceholder) });
    c.end();
    _ = c.open(.{}, "dialog-extract-browse-btn");
    const browse = ui.button(c, L.dialogs.text(.extractBrowse), .{ .size = 13 }).clicked;
    c.end();
    c.end();
    _ = c.open(.{}, "dialog-extract-show-switch");
    _ = ui.toggle(c, L.dialogs.text(.extractShowFiles), &s.show_after);
    c.end();
    parts.errorText(c, s.err);
    const b = parts.buttons(c, L.dialogs.text(.extractAction), .primary);
    box.end();
    if (browse) pickFolder(w, s);
    if (b.ok or r.submitted) {
        const dest = app.strings.trim(s.name.text());
        if (dest.len == 0) {
            s.err = L.dialogs.text(.enterDestPath);
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(w.ex.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const e = app.strings.cloneEntry(a, d.entry) catch return;
        const dd = a.dupe(u8, dest) catch return;
        const pane = d.pane;
        const show = s.show_after;
        s.extract.close();
        w.ui.closeDialog();
        archive_ops.extractEntry(w, e, false, pane, dd, show);
    } else if (b.cancel or !s.extract.open) close(w);
}

/// The native folder picker (the Explorer's hook, else myzig's dialog).
fn pickFolder(w: *Win, s: anytype) void {
    const gpa = w.ex.gpa;
    const start = app.strings.trim(s.name.text());
    if (w.ex.hooks.pick_folder) |f| {
        const got = f(w.ex.hooks.ctx, gpa, start, L.dialogs.text(.extractBrowseTitle)) orelse return;
        defer gpa.free(got);
        s.name.set(got);
        s.err = null;
        return;
    }
    if (@import("builtin").is_test) return;
    const picked = (myzig.dialog.open(gpa, .{ .title = L.dialogs.text(.extractBrowseTitle), .directory = start, .files = false, .directories = true }) catch null) orelse return;
    defer myzig.dialog.freePaths(gpa, picked);
    if (picked.len > 0) {
        s.name.set(picked[0]);
        s.err = null;
    }
}

pub fn password(w: *Win, c: *ui.Context) void {
    const s = &w.view.dlg;
    const dlg = w.ui.dialog orelse return parts.hide(&s.password);
    const d = switch (dlg) {
        .archive_password => |x| x,
        else => return parts.hide(&s.password),
    };
    if (parts.opening(&s.password)) {
        s.secret.clear();
        s.err = if (d.invalid_attempt) L.dialogs.text(.wrongPassword) else null;
        s.focus = true;
    }
    const box = ui.dialog(c, &s.password, .{ .width = .{ .px = 400 } }) orelse return cancelPassword(w);
    parts.title(c, "lock", .warning, if (d.invalid_attempt) L.dialogs.text(.wrongPasswordTitle) else L.dialogs.text(.archivePasswordTitle));
    ui.text(c, d.archive_name, .{ .size = theme.fontSize(c, 13), .weight = .medium, .wrap = true });
    ui.text(c, L.dialogs.text(.encryptedArchiveDesc), .{ .size = theme.fontSize(c, 12), .color = c.theme.muted, .wrap = true });
    parts.label(c, L.dialogs.text(.passwordLabel));
    const r = parts.field(c, &s.secret, &s.focus, "dialog-password-input", .{ .width = .fill, .password = true, .placeholder = L.dialogs.text(.passwordPlaceholder) });
    parts.errorText(c, s.err);
    const b = parts.buttons(c, L.dialogs.text(.unlockAction), .primary);
    box.end();
    if (b.ok or r.submitted) {
        if (s.secret.len == 0) {
            s.err = L.dialogs.text(.enterPassword);
            return;
        }
        var buf: [1024]u8 = undefined;
        const pw = buf[0..s.secret.len];
        @memcpy(pw, s.secret.text());
        defer std.crypto.secureZero(u8, pw);
        s.secret.clear();
        s.password.close();
        archive_ops.answerPassword(w, pw);
    } else if (b.cancel or !s.password.open) cancelPassword(w);
}

fn cancelPassword(w: *Win) void {
    const s = &w.view.dlg;
    s.secret.clear();
    s.password.close();
    archive_ops.answerPassword(w, null);
}
