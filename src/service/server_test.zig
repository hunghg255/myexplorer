//! Service request handling over a temp tree (every OS).
const std = @import("std");
const testing = std.testing;
const server = @import("server.zig");
const Server = server.Server;
const protocol = @import("../core/search/protocol.zig");
const consts = @import("../core/search/consts.zig");
const Tree = @import("../core/search/search_test.zig").Tree;

fn ask(s: *Server, a: std.mem.Allocator, line: []const u8) !protocol.Response {
    const out = try s.handleLine(a, line);
    try testing.expect(std.mem.endsWith(u8, out, "\n"));
    return protocol.decodeResponse(a, out);
}

fn waitReady(s: *Server, a: std.mem.Allocator) !protocol.Status {
    var tries: usize = 0;
    while (tries < 500) : (tries += 1) {
        // Read the corpus directly so polling does not count as activity.
        s.lock.lockSharedUncancelable(s.io);
        const state = s.state;
        s.lock.unlockShared(s.io);
        // The scan task trims and sets this last.
        if (state == .ready and s.trimmed_since_activity.load(.acquire)) return (try ask(s, a, "{\"cmd\":\"status\"}")).status;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "service wakes from standby, indexes and answers requests" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    const roots = [_][]const u8{tree.root};
    const s = try Server.create(gpa, testing.io, .{ .roots = &roots });
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect(s.is_standby.load(.acquire));
    const first = try ask(s, a, "{\"cmd\":\"status\"}");
    // The first status wakes the service; the scan runs in the background.
    try testing.expect(std.mem.eql(u8, first.status.state, "indexing") or std.mem.eql(u8, first.status.state, "ready"));
    const st = try waitReady(s, a);
    try testing.expectEqual(@as(u32, 15), st.indexed_files);
    try testing.expectEqual(@as(usize, 1), st.indexed_volumes.len);
    try testing.expectEqualStrings(consts.bundled_version, st.service_version.?);
    try testing.expect(st.error_message == null);

    const found = try ask(s, a, "{\"cmd\":\"search\",\"query\":\"notes\",\"scope\":\"all\",\"current_dir\":\"\",\"limit\":50}");
    try testing.expectEqual(@as(usize, 1), found.search.items.len);
    try testing.expectEqualStrings("notes.txt", found.search.items[0].name);
    try testing.expectEqual(@as(u32, 15), found.search.total_indexed);
    const clamped = try ask(s, a, "{\"cmd\":\"search\",\"query\":\"report\",\"scope\":\"files\",\"current_dir\":\"\",\"limit\":0}");
    try testing.expectEqual(@as(usize, 1), clamped.search.items.len);

    try testing.expectEqualStrings("ok", (try ask(s, a, "{\"cmd\":\"heartbeat\"}")).ack);
    // Going idle after a search trims once; repeating does not.
    const trims = s.trims.load(.acquire);
    try testing.expectEqualStrings("idle", (try ask(s, a, "{\"cmd\":\"set_idle\",\"idle\":true}")).ack);
    try testing.expectEqual(trims + 1, s.trims.load(.acquire));
    try testing.expect(s.usn_needs_catchup.load(.acquire));
    try testing.expectEqualStrings("ok", (try ask(s, a, "{\"cmd\":\"heartbeat\",\"idle\":true}")).ack);
    try testing.expectEqual(trims + 1, s.trims.load(.acquire));
    try testing.expectEqualStrings("active", (try ask(s, a, "{\"cmd\":\"set_idle\",\"idle\":false}")).ack);

    const bad = try ask(s, a, "{\"cmd\":\"explode\"}");
    try testing.expect(std.mem.startsWith(u8, bad.err, "Malformed IPC request: "));
    try testing.expect(std.mem.startsWith(u8, (try ask(s, a, "not json")).err, "Malformed IPC request: "));

    try testing.expectEqualStrings("Rebuild triggered", (try ask(s, a, "{\"cmd\":\"rebuild\",\"include_drives\":[\"C\"]}")).ack);
    _ = try waitReady(s, a);

    // 20 s without requests: back to standby with the index freed.
    s.watchdogStep(s.nowMs() + server.idle_standby_ms + 1);
    try testing.expect(s.is_standby.load(.acquire));
    try testing.expectEqual(@as(usize, 0), s.volumes.items.len);
    const after = try ask(s, a, "{\"cmd\":\"search\",\"query\":\"vacation\",\"scope\":\"all\",\"current_dir\":\"\",\"limit\":5}");
    // A search in standby wakes the index (results come once it is ready).
    try testing.expect(after.search.items.len <= 1);
    try testing.expect(!s.is_standby.load(.acquire));
    _ = try waitReady(s, a);
}

test "light sleep trims once per activity" {
    const gpa = testing.allocator;
    var tree = try Tree.init(gpa);
    defer tree.deinit(gpa);
    const roots = [_][]const u8{tree.root};
    const s = try Server.create(gpa, testing.io, .{ .roots = &roots });
    defer s.destroy();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Standby: the watchdog does nothing.
    s.watchdogStep(s.nowMs() + 60_000);
    try testing.expectEqual(@as(u32, 0), s.trims.load(.acquire));
    _ = try ask(s, a, "{\"cmd\":\"search\",\"query\":\"x\",\"scope\":\"all\",\"current_dir\":\"\",\"limit\":5}");
    _ = try waitReady(s, a);
    _ = try ask(s, a, "{\"cmd\":\"search\",\"query\":\"x\",\"scope\":\"all\",\"current_dir\":\"\",\"limit\":5}");
    const t0 = s.trims.load(.acquire);
    const quiet = s.nowMs() + server.light_sleep_idle_ms + 1;
    s.watchdogStep(quiet);
    try testing.expectEqual(t0 + 1, s.trims.load(.acquire));
    s.watchdogStep(quiet + 100);
    try testing.expectEqual(t0 + 1, s.trims.load(.acquire));
    try testing.expect(!s.is_standby.load(.acquire));
}
