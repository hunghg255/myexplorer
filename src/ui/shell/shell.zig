//! The window chrome around the file panes: title bar with tabs, address
//! bar, command bar, status bar, overlays and the keymap.
pub const state = @import("state.zig");
pub const labels = @import("labels.zig");
pub const title_bar = @import("title_bar.zig");
pub const address_bar = @import("address_bar.zig");
pub const command_bar = @import("command_bar.zig");
pub const status_bar = @import("status_bar.zig");
pub const overlays = @import("overlays.zig");
pub const keymap = @import("keymap.zig");
pub const shelf_panel = @import("shelf_panel.zig");
pub const tab_drag = @import("tab_drag.zig");

test {
    _ = @import("shell_test.zig");
    _ = @import("os_test.zig");
    _ = @import("drag_test.zig");
    _ = @import("tab_drag.zig");
}
