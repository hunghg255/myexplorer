//! What the dialogs share: the title row, field labels, a focused text
//! field, the inline error and the Cancel / action button row.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const theme = @import("../theme.zig");
const icons = @import("../icons.zig");
const L = @import("../../i18n/i18n.zig").L;

/// The dialog's data is gone: its overlay closes.
pub fn hide(s: *ui.OverlayState) void {
    s.open = false;
}

/// True on the frame the dialog shows (fields are filled then).
pub fn opening(s: *ui.OverlayState) bool {
    if (s.open or s.shown) return false;
    s.show();
    return true;
}

pub fn title(c: *ui.Context, icon: []const u8, tone: icons.Tone, text: []const u8) void {
    _ = c.open(.{ .direction = .row, .gap = 10, .align_items = .center }, null);
    icons.icon(c, icon, .{ .size = 18, .tone = tone });
    ui.text(c, text, .{ .size = theme.fontSize(c, 15), .weight = .semibold, .wrap = true });
    c.end();
}

pub fn label(c: *ui.Context, text: []const u8) void {
    ui.text(c, text, .{ .size = theme.fontSize(c, 12), .weight = .medium, .color = c.theme.muted });
}

/// A text field in a box keyed `key`; takes the focus once when `focus` is set.
pub fn field(c: *ui.Context, buf: *ui.TextBuffer, focus: *bool, key: []const u8, opts: ui.TextFieldOptions) ui.TextFieldResult {
    _ = c.open(.{ .width = opts.width }, key);
    if (focus.*) {
        c.focus = c.peekId(null);
        focus.* = false;
    }
    var o = opts;
    o.width = .fill;
    if (o.size == 14) o.size = theme.fontSize(c, 13);
    const r = ui.textField(c, buf, o);
    c.end();
    return r;
}

pub fn errorText(c: *ui.Context, err: ?[]const u8) void {
    const e = err orelse return;
    ui.text(c, e, .{ .size = theme.fontSize(c, 12), .color = c.theme.danger, .wrap = true });
}

pub const Buttons = struct { ok: bool = false, cancel: bool = false };

/// Cancel and the action (Enter presses neither: fields submit).
pub fn buttons(c: *ui.Context, action: []const u8, variant: @FieldType(ui.ButtonOptions, "variant")) Buttons {
    var b: Buttons = .{};
    _ = c.open(.{ .direction = .row, .width = .fill, .justify = .end, .gap = 8, .padding = .{ .top = 8 } }, null);
    b.cancel = ui.button(c, L.common.text(.cancel), .{ .size = 13 }).clicked;
    b.ok = ui.button(c, action, .{ .size = 13, .variant = variant }).clicked;
    c.end();
    return b;
}

/// A label and value row (Properties).
pub fn fact(c: *ui.Context, name: []const u8, value: []const u8) void {
    _ = c.open(.{ .direction = .row, .width = .fill, .gap = 12, .align_items = .start }, null);
    _ = c.open(.{ .width = .{ .px = 96 } }, null);
    ui.text(c, name, .{ .size = theme.fontSize(c, 12), .color = c.theme.muted });
    c.end();
    _ = c.open(.{ .grow = 1 }, null);
    ui.text(c, value, .{ .size = theme.fontSize(c, 13), .wrap = true });
    c.end();
    c.end();
}

test {
    std.testing.refAllDecls(@This());
}
