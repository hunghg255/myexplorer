//! Updates with a fake release source (no network): a manual check finds
//! a release, the download stages it, install on quit and install & restart
//! hand it to the source, a failed check reads as an error, and "What's
//! new" shows once after an update from the persisted pending notes.
const std = @import("std");
const app = @import("../app/app.zig");
const Fixture = @import("explorer_test.zig").Fixture;
const ug = @import("updater_glue.zig");
const Updates = ug.Updates;

const t = std.testing;

const Fake = struct {
    staged_path: []const u8 = "",
    fail_check: bool = false,
    checks: std.atomic.Value(u32) = .init(0),
    installed: ?[]const u8 = null,
    relaunched: bool = false,

    fn check(ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?ug.Found {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        _ = f.checks.fetchAdd(1, .acq_rel);
        if (f.fail_check) return error.NetworkDown;
        return .{ .version = try arena.dupe(u8, "1.2.0"), .notes = "## Fixed\n- things" };
    }
    fn download(ctx: *anyopaque, _: std.mem.Allocator, p: *ug.Progress) anyerror![]const u8 {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        p.total.store(100, .release);
        p.received.store(100, .release);
        return f.staged_path;
    }
    fn install(ctx: *anyopaque, staged: []const u8) anyerror!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.installed = staged;
    }
    fn relaunch(ctx: *anyopaque) anyerror!void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.relaunched = true;
    }
    fn source(f: *Fake) ug.Source {
        return .{ .ctx = f, .check = check, .download = download, .install = install, .relaunch = relaunch };
    }
};

fn waitIdle(f: *Fixture, up: *Updates) !void {
    var n: usize = 0;
    while (up.busy) : (n += 1) {
        if (n > 2500) return error.Timeout;
        f.ex.now_override.? += 10;
        _ = up.tick(f.ex.now());
        try t.io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "manual check, download, install on quit and install & restart" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ex.prefs.auto_download_updates = false;
    var fake: Fake = .{ .staged_path = f.root };
    var up: Updates = undefined;
    up.init(f.ex, .{ .current = "1.0.0", .packaged = true, .source = fake.source() });
    defer up.deinit();
    up.start();
    up.checkNow();
    try waitIdle(&f, &up);
    try t.expectEqual(app.updater.Status.available, up.u.status);
    try t.expectEqualStrings("1.2.0", up.u.available.?.version);
    up.download(.{});
    try waitIdle(&f, &up);
    try t.expectEqual(app.updater.Status.ready, up.u.status);
    try t.expectEqualStrings(f.root, up.staged.?);
    try t.expectEqual(app.updater.TrayAction.install, up.tray().action);
    up.installOnQuit();
    try t.expect(up.u.install_queued_on_quit);
    up.onQuit();
    try t.expectEqualStrings(f.root, fake.installed.?);
    fake.installed = null;
    up.installNow();
    try t.expect(fake.installed != null and fake.relaunched and up.quit_requested);
}

test "a failed check is an error; dev builds never check" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var fake: Fake = .{ .fail_check = true };
    var up: Updates = undefined;
    up.init(f.ex, .{ .current = "1.0.0", .packaged = true, .source = fake.source() });
    defer up.deinit();
    up.checkNow();
    try waitIdle(&f, &up);
    try t.expectEqual(app.updater.Status.@"error", up.u.status);

    var dev: Updates = undefined;
    dev.init(f.ex, .{ .current = "1.0.0", .packaged = false, .source = fake.source() });
    defer dev.deinit();
    const before = fake.checks.load(.acquire);
    dev.checkNow();
    try waitIdle(&f, &dev);
    try t.expectEqual(before, fake.checks.load(.acquire));
    try t.expectEqual(app.updater.Status.dev, dev.u.status);
}

test "what's new shows once after an update from the pending notes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(t.io, "cfg");
    f.ex.config_dir = try f.tmp.dir.openDir(t.io, "cfg", .{});
    const store: app.persist.Store = .{ .io = t.io, .dir = f.ex.config_dir.? };
    try store.write(app.persist.keys.last_seen_version, "1.0.0");
    const pending = try app.updater.pendingNotesJson(t.allocator, .{ .version = "1.2.0", .notes = "- New launcher", .url = "https://example.invalid/v1.2.0", .source = .post_update });
    defer t.allocator.free(pending);
    try store.write(app.persist.keys.pending_release_notes, pending);

    var up: Updates = undefined;
    up.init(f.ex, .{ .current = "1.2.0" });
    up.start();
    try t.expect(up.notes_open);
    try t.expectEqualStrings("- New launcher", up.notes.?.notes);
    up.closeReleaseNotes();
    up.deinit();

    var again: Updates = undefined;
    again.init(f.ex, .{ .current = "1.2.0" });
    defer again.deinit();
    again.start();
    try t.expect(!again.notes_open);
}

test "release urls" {
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings(ug.repo_url ++ "/releases/tag/v1.2.3", ug.releaseUrl(&buf, "v1.2.3"));
    try t.expectEqualStrings(ug.repo_url ++ "/releases", ug.releaseUrl(&buf, ""));
}
