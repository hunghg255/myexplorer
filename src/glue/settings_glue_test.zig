//! Settings effects without the shell: the theme's font family, the
//! display language, section requests and the git hooks.
const std = @import("std");
const myzig = @import("myzig");
const Fixture = @import("explorer_test.zig").Fixture;
const sg = @import("settings_glue.zig");

const t = std.testing;

test "font family of the theme follows the pref" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const p = &f.ex.prefs;
    try t.expectEqualStrings(sg.bundled_family, sg.fontFamily(p).?);
    try p.setFontFamily("system");
    try t.expect(sg.fontFamily(p) == null);
    try p.setFontFamily("Cascadia Code");
    try t.expectEqualStrings("Cascadia Code", sg.fontFamily(p).?);
    try t.expect(sg.cpuCount() >= 1);
}

test "language changes apply on sync" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer myzig.i18n.setLocale("en");
    var s: sg.Settings = undefined;
    s.init(f.ex, .{ .probe = false });
    defer s.deinit();
    try t.expectEqualStrings("zh", sg.localeOf(t.allocator, .@"zh-CN"));
    try t.expectEqualStrings("en", sg.localeOf(t.allocator, .system));
    f.ex.prefs.set(.language, .@"zh-CN");
    s.sync();
    try t.expectEqualStrings("zh", myzig.i18n.locale());
    f.ex.prefs.set(.language, .en);
    s.sync();
    try t.expectEqualStrings("en", myzig.i18n.locale());
    s.request(.git);
    try t.expectEqual(@as(?@import("../ui/settings/state.zig").Section, .git), s.view.requested);
}

const Git = struct {
    path: [64]u8 = undefined,
    len: usize = 0,
    clears: usize = 0,
    fn info(_: ?*anyopaque) sg.GitInfo {
        return .{ .available = false };
    }
    fn reprobe(ctx: ?*anyopaque, p: []const u8) void {
        const g: *Git = @ptrCast(@alignCast(ctx.?));
        @memcpy(g.path[0..p.len], p);
        g.len = p.len;
    }
    fn clear(ctx: ?*anyopaque) void {
        const g: *Git = @ptrCast(@alignCast(ctx.?));
        g.clears += 1;
    }
};

test "git path applies through the hooks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var g: Git = .{};
    var s: sg.Settings = undefined;
    s.init(f.ex, .{ .probe = false, .git = .{ .ctx = &g, .info = Git.info, .reprobe = Git.reprobe, .clear_cache = Git.clear } });
    defer s.deinit();
    try t.expectEqual(@as(?bool, false), s.gitInfo().available);
    s.applyGitPath("  D:\\tools\\git.exe ");
    try t.expectEqualStrings("D:\\tools\\git.exe", f.ex.prefs.git_executable_path);
    try t.expectEqualStrings("D:\\tools\\git.exe", g.path[0..g.len]);
    s.applyGitPath("");
    try t.expectEqual(@as(usize, 0), g.len);
    s.clearGitCache();
    try t.expectEqual(@as(usize, 1), g.clears);
}
