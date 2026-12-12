//! The window's dialogs over the panes: compress, extract, archive
//! password, batch rename and properties. Each shows while its data is
//! in the window's `WindowUi` (or `Win.props`).
const myzig = @import("myzig");
const ui = myzig.ui;
const glue = @import("../../glue/glue.zig");
const Win = glue.Win;

pub const state = @import("state.zig");
pub const parts = @import("parts.zig");
pub const archive = @import("archive.zig");
pub const batch_rename = @import("batch_rename.zig");
pub const properties = @import("properties.zig");

pub fn view(w: *Win, c: *ui.Context) void {
    archive.compress(w, c);
    archive.extract(w, c);
    archive.password(w, c);
    batch_rename.view(w, c);
    properties.view(w, c);
}

test {
    _ = parts;
    _ = @import("dialogs_test.zig");
}
