//! The Quick Launcher view's own state (kept by glue/search_glue.zig's
//! `Search`, one per app: one launcher is open at a time).
const myzig = @import("myzig");
const ui = myzig.ui;

pub const State = struct {
    /// The query field (the app state's `Launcher.query` follows it).
    input: ui.TextBuffer = .{},
    /// The `Launcher.focus_seq` last given the keyboard focus.
    focus_seen: u32 = 0,
    /// The selected row last scrolled into view.
    scrolled_to: usize = 0,
    dialog: ui.OverlayState = .{},
};
