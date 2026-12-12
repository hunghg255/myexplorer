//! Settings' `GitHooks` over the explorer's git state (glue/git_state.zig):
//! the detected CLI, a probe with a custom path, Clear cache.
const Explorer = @import("explorer.zig").Explorer;
const settings_glue = @import("settings_glue.zig");

pub fn of(ex: *Explorer) settings_glue.GitHooks {
    return .{ .ctx = ex, .info = info, .reprobe = reprobe, .clear_cache = clear };
}

fn exOf(ctx: ?*anyopaque) *Explorer {
    return @ptrCast(@alignCast(ctx.?));
}

fn info(ctx: ?*anyopaque) settings_glue.GitInfo {
    const g = &exOf(ctx).git;
    return .{ .available = g.available, .version = g.version_text, .path = g.exe_path };
}

fn reprobe(ctx: ?*anyopaque, custom_path: []const u8) void {
    exOf(ctx).git.reprobe(custom_path);
}

fn clear(ctx: ?*anyopaque) void {
    const ex = exOf(ctx);
    ex.git.clear();
    ex.redraw();
}

test "git hooks read the explorer's git state" {
    const std = @import("std");
    const Fixture = @import("explorer_test.zig").Fixture;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const h = of(f.ex);
    const i = h.info.?(h.ctx);
    try std.testing.expectEqual(f.ex.git.available, i.available);
    h.clear_cache.?(h.ctx);
}
