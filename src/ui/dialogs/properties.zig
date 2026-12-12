//! PropertiesDialog (`properties-dialog`): icon, name, type, location
//! (copy), size with bytes, contents of folders (computed on a worker),
//! created, modified, hidden and read-only, a file's SHA-256 on demand
//! (`properties-sha256`) and "more…", the system's own properties sheet.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const glue = @import("../../glue/glue.zig");
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const common = @import("../widgets/common.zig");
const entry = @import("../files/entry.zig");
const L = @import("../../i18n/i18n.zig").L;
const parts = @import("parts.zig");
const Win = glue.Win;
const props = glue.props;

pub fn view(w: *Win, c: *ui.Context) void {
    const s = &w.view.dlg;
    const e = w.ui.properties orelse return parts.hide(&s.props);
    _ = parts.opening(&s.props);
    const box = ui.dialog(c, &s.props, .{ .width = .{ .px = 460 } }) orelse return close(w);
    const th = c.theme;
    const p = w.props;
    _ = c.open(.{ .width = .fill, .gap = 10 }, "properties-dialog");
    const fi = entry.icon(e);
    _ = c.open(.{ .direction = .row, .gap = 12, .align_items = .center }, null);
    icons.icon(c, fi.name, .{ .size = 40, .tone = fi.tone });
    _ = c.open(.{ .gap = 2, .grow = 1 }, null);
    ui.text(c, e.name, .{ .size = theme.fontSize(c, 15), .weight = .semibold, .wrap = true });
    ui.text(c, entry.kindText(c, e), .{ .size = theme.fontSize(c, 12), .color = th.muted });
    c.end();
    c.end();
    _ = c.leaf(.{ .width = .fill, .height = .{ .px = 1 }, .background = th.border }, .none, null);
    const info = if (p) |x| x.info else null;
    // Location with a copy button.
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .align_items = .center }, null);
    _ = c.open(.{ .grow = 1 }, null);
    parts.fact(c, L.common.text(.location), app.paths.parentDir(e.path) orelse e.path);
    c.end();
    if (common.iconButton(c, "copy", .{ .size = 24, .icon_size = 13, .label = L.common.text(.copyPath) }).clicked) w.ex.copyText(e.path);
    c.end();
    var b1: [32]u8 = undefined;
    if (info) |i| {
        parts.fact(c, L.common.text(.size), L.properties.t(c, .sizeBytes, .{ .formatted = app.format.bytes(&b1, i.total_bytes), .bytes = c.print("{d}", .{i.total_bytes}) }));
        if (i.is_dir) parts.fact(c, L.properties.text(.contains), L.properties.t(c, .containsValue, .{ .files = c.print("{d}", .{i.file_count}), .folders = c.print("{d}", .{i.folder_count}) }));
        var d1: [32]u8 = undefined;
        var d2: [32]u8 = undefined;
        if (i.created_ms > 0) parts.fact(c, L.properties.text(.created), app.format.date(&d1, i.created_ms, w.ex.tz_min));
        parts.fact(c, L.properties.text(.modified), app.format.date(&d2, i.modified_ms, w.ex.tz_min));
        _ = c.open(.{ .direction = .row, .gap = 16 }, null);
        var hidden = i.is_hidden;
        var ro = i.is_readonly;
        _ = ui.checkbox(c, L.properties.text(.hidden), &hidden);
        _ = ui.checkbox(c, L.properties.text(.readOnly), &ro);
        c.end();
    } else if (p != null and p.?.loading) {
        if (!e.is_dir) parts.fact(c, L.common.text(.size), app.format.bytes(&b1, e.size));
        _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center }, null);
        ui.spinner(c, .{ .size = 14 });
        ui.text(c, L.properties.text(.calculatingStats), .{ .size = theme.fontSize(c, 12), .color = th.muted });
        c.end();
        c.animationFrame();
    } else if (p) |x| if (x.failed) |f| parts.errorText(c, f);
    if (!e.is_dir) sha(w, c, p);
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 8, .padding = .{ .top = 8 }, .align_items = .center }, null);
    const more = w.ex.hooks.show_system_properties != null and ui.button(c, L.properties.text(.systemProperties), .{ .size = 13, .variant = .ghost }).clicked;
    ui.spacer(c);
    const done = ui.button(c, L.common.text(.close), .{ .size = 13, .variant = .primary }).clicked;
    c.end();
    c.end();
    box.end();
    if (more) _ = props.openSystem(w);
    if (done or !s.props.open) close(w);
}

fn sha(w: *Win, c: *ui.Context, p: ?*props.Props) void {
    const th = c.theme;
    _ = c.open(.{ .width = .fill, .gap = 4 }, "properties-sha256");
    defer c.end();
    parts.label(c, "SHA-256");
    const x = p orelse return;
    if (x.sha) |h| {
        _ = c.open(.{ .direction = .row, .width = .fill, .gap = 6, .align_items = .center }, null);
        _ = c.open(.{ .grow = 1 }, null);
        ui.text(c, &h, .{ .size = theme.fontSize(c, 11), .wrap = true, .mono = true });
        c.end();
        if (common.iconButton(c, "copy", .{ .size = 24, .icon_size = 13, .label = L.properties.text(.copyHash) }).clicked) w.ex.copyText(&h);
        c.end();
    } else if (x.hashing) {
        _ = c.open(.{ .direction = .row, .gap = 8, .align_items = .center }, null);
        ui.spinner(c, .{ .size = 14 });
        ui.text(c, L.properties.text(.calculating), .{ .size = theme.fontSize(c, 12), .color = th.muted });
        c.end();
        c.animationFrame();
    } else {
        if (ui.button(c, L.properties.text(.calculateSha256), .{ .size = 12 }).clicked) props.computeSha(w);
        parts.errorText(c, x.sha_error);
    }
}

fn close(w: *Win) void {
    w.view.dlg.props.close();
    props.close(w);
}
