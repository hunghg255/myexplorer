//! Tests of updater.zig (updater.test.tsx as schedule/state tests).
const std = @import("std");
const t = std.testing;
const up = @import("updater.zig");

const v040: up.Update = .{ .version = "0.4.0", .notes = "Release notes", .url = "https://example.invalid/v0.4.0", .can_install = true };

test "download cancel returns to available, retry reaches ready" {
    var u = up.Updater.init(t.allocator);
    defer u.deinit();
    try t.expect(!try u.silentResult(v040, false, 0, false));
    try t.expectEqual(up.Status.available, u.status);
    try t.expect(u.beginDownload(.{}));
    try t.expect(!u.beginDownload(.{}));
    u.downloadProgress(.{ .received = 512 * 1024, .total = 2 * 1024 * 1024 });
    try t.expectEqual(@as(?u8, 25), u.progressPercent());
    try t.expect(u.cancelDownload());
    u.downloadProgress(.{ .received = 1024 * 1024, .total = 2 * 1024 * 1024 }); // ignored while cancelling
    try t.expect(!try u.downloadFinished(.aborted));
    try t.expectEqual(up.Status.available, u.status);
    try t.expect(u.error_message == null and u.progress == null and !u.cancelling);
    try t.expect(u.beginDownload(.{ .auto_queue_on_quit = true }));
    u.downloadProgress(.{ .received = 2 * 1024 * 1024, .total = 2 * 1024 * 1024 });
    try t.expect(try u.downloadFinished(.ok));
    try t.expectEqual(up.Status.ready, u.status);
    try t.expectEqual(@as(?u8, 100), u.progressPercent());
    u.installQueued();
    try t.expect(u.install_queued_on_quit);
}

test "quiet download failure keeps available; loud one errors" {
    var u = up.Updater.init(t.allocator);
    defer u.deinit();
    try t.expect(try u.silentResult(v040, false, 0, true));
    try t.expect(u.beginDownload(.{ .quiet = true }));
    _ = try u.downloadFinished(.{ .failed = "net" });
    try t.expectEqual(up.Status.available, u.status);
    try t.expect(u.beginDownload(.{}));
    _ = try u.downloadFinished(.{ .failed = "disk full" });
    try t.expectEqual(up.Status.@"error", u.status);
    try t.expectEqualStrings("disk full", u.error_message.?);
}

test "startup check retries twice then stops; success stops retries" {
    var u = up.Updater.init(t.allocator);
    defer u.deinit();
    u.schedule(0, true);
    try t.expect(!u.silentCheckDue(3_999));
    try t.expect(u.silentCheckDue(4_000));
    try t.expect(!u.silentCheckDue(4_001)); // in flight
    _ = try u.silentResult(null, true, 5_000, false);
    try t.expect(!u.silentCheckDue(34_999));
    try t.expect(u.silentCheckDue(35_000));
    _ = try u.silentResult(null, true, 36_000, false);
    try t.expect(u.silentCheckDue(156_000));
    _ = try u.silentResult(null, true, 157_000, false);
    // Capped: no third retry, only the periodic check is left.
    try t.expect(!u.silentCheckDue(up.periodic_interval_ms - 1));
    try t.expect(u.silentCheckDue(up.periodic_interval_ms));
    _ = try u.silentResult(null, true, up.periodic_interval_ms + 1, false);
    try t.expect(u.next_startup_ms == null);

    var w = up.Updater.init(t.allocator);
    defer w.deinit();
    w.schedule(0, true);
    try t.expect(w.silentCheckDue(4_000));
    _ = try w.silentResult(null, true, 4_100, false);
    try t.expect(w.silentCheckDue(34_100));
    _ = try w.silentResult(.{ .version = "0.4.2", .notes = "", .url = "", .can_install = true }, false, 34_200, false);
    try t.expectEqualStrings("0.4.2", w.available.?.version);
    try t.expect(w.next_startup_ms == null);

    var dev = up.Updater.init(t.allocator);
    defer dev.deinit();
    dev.schedule(0, false);
    try t.expect(!dev.silentCheckDue(10_000));
    try t.expect(!dev.beginManual(false));
    try t.expectEqual(up.Status.dev, dev.status);
}

test "manual check statuses" {
    var u = up.Updater.init(t.allocator);
    defer u.deinit();
    try t.expect(u.beginManual(true));
    try t.expectEqual(up.Status.checking, u.status);
    try t.expect(!u.beginManual(true));
    _ = try u.manualResult(.{ .found = null }, true);
    try t.expectEqual(up.Status.up_to_date, u.status);
    try t.expect(u.beginManual(true));
    _ = try u.manualResult(.{ .failed = "timeout" }, true);
    try t.expectEqual(up.Status.@"error", u.status);
    try t.expect(u.beginManual(true));
    try t.expect(try u.manualResult(.{ .found = v040 }, true));
}

test "tray presentation, release url, post-update notes" {
    try t.expectEqual(up.TrayAction.install, up.describeTray(.ready, "1.0.0", null).action);
    try t.expect(up.describeTray(.available, "1.0.0", null).badge);
    try t.expectEqual(@as(?u8, 40), up.describeTray(.downloading, "1.0.0", 40).pct);
    try t.expectEqual(up.TrayAction.check, up.describeTray(.ready, "", null).action);
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings(up.repo_url ++ "/releases/tag/v1.2.3", up.releaseUrl(&buf, " v1.2.3 "));
    try t.expectEqualStrings(up.repo_url ++ "/releases", up.releaseUrl(&buf, ""));

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try up.postUpdate(a, null, "1.0.0", null, null, false);
    try t.expect(first.write_last_seen and first.show == null);
    const same = try up.postUpdate(a, "1.0.0", "1.0.0", null, null, false);
    try t.expect(!same.write_last_seen);
    const pending = try up.pendingNotesJson(a, .{ .version = "1.1.0", .notes = "New stuff", .url = "https://example.invalid/r", .source = .available });
    const changed = try up.postUpdate(a, "1.0.0", "1.1.0", pending, null, false);
    try t.expect(changed.remove_pending);
    try t.expectEqualStrings("New stuff", changed.show.?.notes);
    try t.expectEqualStrings("https://example.invalid/r", changed.show.?.url);
    const bundled = try up.postUpdate(a, "1.0.0", "1.1.0", "{\"version\":\"0.9\"}", .{ .version = "1.1.0", .notes = "Bundled", .url = "", .source = .current }, false);
    try t.expectEqualStrings("Bundled", bundled.show.?.notes);
    try t.expectEqualStrings(up.repo_url ++ "/releases/tag/v1.1.0", bundled.show.?.url);
    const none = try up.postUpdate(a, "1.0.0", "1.1.0", null, null, false);
    try t.expect(none.write_last_seen and none.show == null);
}
