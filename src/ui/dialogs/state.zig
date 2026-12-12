//! What the dialogs keep between frames (fields, overlay states, the
//! batch rename options), owned by the window's view state.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;

pub const BatchUi = struct {
    mode: usize = 0,
    find: ui.TextBuffer = .{},
    replace: ui.TextBuffer = .{},
    prefix: ui.TextBuffer = .{},
    suffix: ui.TextBuffer = .{},
    base: ui.TextBuffer = .{},
    start: ui.TextBuffer = .{},
    ext: ui.TextBuffer = .{},
    case_sensitive: bool = false,
    include_ext: bool = false,
    /// Padding digits - 1 (1..4).
    pad: usize = 1,
    /// 0 suffix, 1 prefix.
    position: usize = 0,
    /// Underscore, dash, space, none.
    sep: usize = 0,
    /// keep, lower, upper, title, kebab, snake.
    case: usize = 1,
    sep_select: ui.SelectState = .{},
    case_select: ui.SelectState = .{},
    pad_select: ui.SelectState = .{},
    pos_select: ui.SelectState = .{},
};

pub const DialogState = struct {
    compress: ui.OverlayState = .{},
    extract: ui.OverlayState = .{},
    password: ui.OverlayState = .{},
    batch: ui.OverlayState = .{},
    props: ui.OverlayState = .{},
    name: ui.TextBuffer = .{},
    secret: ui.TextBuffer = .{},
    format: usize = 0,
    format_select: ui.SelectState = .{},
    show_after: bool = true,
    focus: bool = false,
    /// An inline error under the fields (static or i18n text).
    err: ?[]const u8 = null,
    b: BatchUi = .{},
};
