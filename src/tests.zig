//! Every area's tests. Add your area's root file here.
test {
    _ = @import("core/jobs.zig");
    _ = @import("i18n/i18n.zig");
    _ = @import("core/fs/types.zig");
    _ = @import("core/fs/fs.zig");
    _ = @import("core/disktree/disktree.zig");
    _ = @import("core/git/git.zig");
    _ = @import("ui/widgets/widgets.zig");
    _ = @import("app/app.zig");
    _ = @import("core/archive/archive.zig");
    _ = @import("glue/glue.zig");
    _ = @import("ui/root.zig");
    _ = @import("core/shell/shell.zig");
    _ = @import("core/preview/preview.zig");
    _ = @import("ui/quicklook/quicklook.zig");
    _ = @import("core/search/search.zig");
    _ = @import("service/service.zig");
    _ = @import("glue/services.zig");
    _ = @import("glue/hotkey_glue.zig");
    _ = @import("glue/tray_glue.zig");
    _ = @import("ui/settings/settings.zig");
    _ = @import("ui/launcher/launcher.zig");
    _ = @import("ui/banners/banners.zig");
}
