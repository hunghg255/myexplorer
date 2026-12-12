//! The app's own widgets, where myzig has none: generic, data in through
//! parameters and state structs. Colours from `ui/theme.zig`.
pub const theme = @import("../theme.zig");
pub const icons = @import("../icons.zig");
pub const common = @import("common.zig");
pub const tab_strip = @import("tab_strip.zig");
pub const split = @import("split.zig");
pub const columns_header = @import("columns_header.zig");
pub const selection = @import("selection.zig");
pub const virtual_layout = @import("virtual_layout.zig");
pub const virtual_list = @import("virtual_list.zig");
pub const marquee = @import("marquee.zig");
pub const breadcrumb = @import("breadcrumb.zig");
pub const miller = @import("miller.zig");
pub const treemap = @import("treemap.zig");
pub const menu_row = @import("menu_row.zig");
pub const feedback = @import("feedback.zig");
pub const gallery = @import("gallery.zig");

test {
    _ = theme;
    _ = icons;
    _ = common;
    _ = tab_strip;
    _ = split;
    _ = columns_header;
    _ = selection;
    _ = virtual_layout;
    _ = virtual_list;
    _ = marquee;
    _ = breadcrumb;
    _ = breadcrumb.edit;
    _ = miller;
    _ = treemap;
    _ = menu_row;
    _ = feedback;
    _ = @import("gallery_test.zig");
    _ = @import("virtual_list_test.zig");
}
