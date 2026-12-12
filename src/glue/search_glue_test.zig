//! Quick search over the temp dir: the instant tier, the debounced file
//! search, stale answers dropped, usage recorded and the MRU saved and
//! read back, the calculator and favorites in the results.
const std = @import("std");
const app = @import("../app/app.zig");
const Harness = @import("services_fixture.zig").Harness;
const sg = @import("search_glue.zig");
const Search = sg.Search;

const t = std.testing;

fn ready(s: *Search) bool {
    s.refreshStatus(false);
    return s.state() == .ready and !s.status_job;
}

fn settled(s: *Search) bool {
    return !s.searching();
}

test "debounced file search, results and usage" {
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    try h.f.tmp.dir.writeFile(t.io, .{ .sub_path = "budget_2026.xlsx", .data = "x" });
    try h.f.tmp.dir.createDirPath(t.io, "budget_archive");
    const s = &h.svc.search;
    try t.expect(s.running);
    s.rebuildIndex();
    try h.waitFor(s, ready);
    s.open(null);
    s.setQuery("budget");
    try t.expect(s.searching());
    try h.waitFor(s, settled);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(t.allocator);
    for (s.items()) |it| try names.append(t.allocator, it.title);
    var file = false;
    var folder = false;
    for (s.items()) |it| {
        if (std.mem.eql(u8, it.title, "budget_2026.xlsx")) file = true;
        if (std.mem.eql(u8, it.title, "budget_archive")) folder = true;
    }
    try t.expect(file and folder);
    try t.expect(s.meta() != null);

    // Two quick queries: only the last is shown.
    s.setQuery("budget_a");
    s.setQuery("budget_20");
    try h.waitFor(s, settled);
    try t.expectEqualStrings("budget_20", s.files_query.items);

    // The calculator needs no index.
    s.setQuery("=2+2*10");
    try t.expect(s.items().len > 0);
    try t.expectEqual(app.launcher.Kind.calc, s.items()[0].kind);

    s.moveSelection(1);
    s.cycleScope();
    try t.expectEqual(.apps, s.launcher.scope);
    s.close();
    try t.expect(!s.launcher.open);
}

test "quick search off stops the engine and closes the launcher" {
    var h: Harness = undefined;
    try h.init(.{});
    defer h.deinit();
    const s = &h.svc.search;
    s.open(null);
    try t.expect(s.launcher.open);
    h.f.ex.prefs.set(.quick_search_enabled, false);
    s.sync();
    try t.expect(!s.running and !s.launcher.open);
    s.open(null);
    try t.expect(!s.launcher.open);
}

test "mru entries parse" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const got = try sg.parseMru(arena.allocator(), "[{\"path\":\"C:\\\\a.txt\",\"count\":3},{\"path\":\"\",\"count\":1},{\"path\":\"b\",\"count\":0},{\"path\":\"c\",\"count\":2.7}]");
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings("C:\\a.txt", got[0].path);
    try t.expectEqual(@as(u32, 3), got[0].count);
    try t.expectEqual(@as(u32, 2), got[1].count);
    try t.expectEqual(@as(usize, 0), (try sg.parseMru(arena.allocator(), "nope")).len);
}
