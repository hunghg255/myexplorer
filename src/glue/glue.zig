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
pub const launch = @import("launch.zig");
pub const suggest = @import("suggest.zig");
pub const drop = @import("drop.zig");
pub const dircache = @import("dircache.zig");

test {
    _ = explorer;
    _ = actions;
    _ = launch;
    _ = @import("persistence.zig");
    _ = @import("tick.zig");
}
