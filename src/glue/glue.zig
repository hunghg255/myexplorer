//! glue: wiring between app/ (state) and core/ (backends). `Explorer` owns
//! the app-wide stores and the windows (`Win`); `FsBackend` is the real
//! `app.Backend` over core/fs; `actions` are the commands views call; the
//! tick polls jobs on a timer while they run. Others import only this file.
pub const FsBackend = @import("backend_fs.zig").FsBackend;
const explorer = @import("explorer.zig");
pub const Explorer = explorer.Explorer;
pub const Hooks = explorer.Hooks;
pub const Options = explorer.Options;
pub const Win = @import("window.zig").Win;
pub const actions = @import("actions.zig");
pub const actions_extra = @import("actions_extra.zig");
pub const archive_ops = @import("archive_ops.zig");
pub const git_state = @import("git_state.zig");
pub const disktree_state = @import("disktree_state.zig");
pub const props = @import("props.zig");
pub const launch = @import("launch.zig");
pub const suggest = @import("suggest.zig");
pub const drop = @import("drop.zig");
pub const dircache = @import("dircache.zig");
pub const os = @import("os.zig");
pub const trash_ops = @import("trash_ops.zig");
pub const trash_bin = @import("trash_bin.zig");
pub const shell_menu = @import("shell_menu.zig");
pub const shell_actions = @import("shell_actions.zig");
pub const sys_icons = @import("sys_icons.zig");
pub const os_fake = @import("os_fake.zig");
pub const services = @import("services.zig");
pub const native_errors = @import("native_errors.zig");
pub const hist_text = @import("hist_text.zig");

test {
    _ = explorer;
    _ = actions;
    _ = launch;
    _ = @import("persistence.zig");
    _ = @import("tick.zig");
    _ = @import("git_state.zig");
    _ = @import("features_test.zig");
    _ = @import("os.zig");
    _ = @import("trash_ops.zig");
    _ = @import("trash_bin.zig");
    _ = @import("shell_menu.zig");
    _ = @import("shell_actions.zig");
    _ = @import("sys_icons.zig");
    _ = @import("name_order.zig");
    _ = @import("native_errors.zig");
    _ = @import("hist_text.zig");
}
