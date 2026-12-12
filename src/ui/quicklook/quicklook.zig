//! Quick Look: the modal previewing the chosen entry (Space), and the
//! details pane's preview. Previews are read on core/jobs workers by
//! core/preview; this area draws them.
//!
//!     // Per window, kept while it lives (its address must not change):
//!     ql: quicklook.State = .init(gpa, io),
//!     ql_panel: quicklook.State = .initPanel(gpa, io),
//!
//!     // In the window's view, while the window's Quick Look entry is set:
//!     const r = quicklook.view(c, &w.ql, .{ .entry = e, .can_step = n > 1 });
//!     if (r.step != 0) ... stepQuickLook(visible, r.step);
//!     if (r.open_external) ... open the entry;  if (r.close) ... closeQuickLook();
//!
//!     // In the details pane, for the one chosen file:
//!     quicklook.panel(c, &w.ql_panel, e);
const modal = @import("modal.zig");

pub const State = @import("state.zig").State;
pub const Context = modal.Context;
pub const Hooks = modal.Hooks;
pub const Result = modal.Result;
pub const view = modal.view;
pub const panel = @import("panel.zig").panel;
pub const Camera = @import("raster.zig").Camera;

test {
    _ = @import("raster.zig");
    _ = @import("pixels.zig");
    _ = @import("state.zig");
    _ = @import("modal.zig");
    _ = @import("bodies.zig");
    _ = @import("media.zig");
    _ = @import("model_view.zig");
    _ = @import("panel.zig");
    _ = @import("audio_player.zig");
    _ = @import("tests.zig");
}
