//! The pane's context menus through the whole window (ui.Tester): Quick
//! Look on files, the archive rows (Browse 3MF, Browse in new tab, inner
//! files' Quick Look / Open externally / Extract), the blank menu's
//! Undo / Redo and Group by; and the conflict count, toasts' error text,
//! the Home status bar.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const app = @import("../../app/app.zig");
const theme = @import("../theme.zig");
const root = @import("../root.zig");
const actions = @import("../../glue/actions.zig");
const fs = @import("../../core/fs/fs.zig");
const Fixture = @import("../../glue/explorer_test.zig").Fixture;

const t = std.testing;

fn open(tr: *ui.Tester, f: *Fixture) !void {
    try tr.init(t.allocator, .init(f.w, root.view), .{ .width = 1220, .height = 780 });
    tr.settle(0.5);
}

fn rightClickText(tr: *ui.Tester, s: []const u8) !void {
    const r = tr.findText(s) orelse return error.TextNotFound;
    tr.rightClick(r.x + r.w / 2, r.y + r.h / 2);
    tr.settle(0.3);
}

fn writeFile(f: *Fixture, name: []const u8, data: []const u8) !void {
    const p = try f.path(name);
    defer t.allocator.free(p);
    try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p, .data = data });
}

fn refresh(f: *Fixture, tr: *ui.Tester) !void {
    f.w.tabs.bumpRefreshTick(null);
    tr.settle(0.2);
    try f.settle();
    tr.settle(0.3);
}

/// A zip holding `in.txt` ("hello"), stored.
fn tinyZip(buf: []u8) []const u8 {
    const name = "in.txt";
    const data = "hello";
    const crc = std.hash.Crc32.hash(data);
    var w: std.Io.Writer = .fixed(buf);
    const le = std.builtin.Endian.little;
    // Local header, data.
    w.writeInt(u32, 0x04034b50, le) catch unreachable;
    for ([_]u16{ 20, 0, 0, 0, 0x21 }) |v| w.writeInt(u16, v, le) catch unreachable;
    for ([_]u32{ crc, data.len, data.len }) |v| w.writeInt(u32, v, le) catch unreachable;
    for ([_]u16{ name.len, 0 }) |v| w.writeInt(u16, v, le) catch unreachable;
    w.writeAll(name ++ data) catch unreachable;
    const cd_at: u32 = @intCast(w.end);
    // Central directory.
    w.writeInt(u32, 0x02014b50, le) catch unreachable;
    for ([_]u16{ 20, 20, 0, 0, 0, 0x21 }) |v| w.writeInt(u16, v, le) catch unreachable;
    for ([_]u32{ crc, data.len, data.len }) |v| w.writeInt(u32, v, le) catch unreachable;
    for ([_]u16{ name.len, 0, 0, 0, 0 }) |v| w.writeInt(u16, v, le) catch unreachable;
    for ([_]u32{ 0, 0 }) |v| w.writeInt(u32, v, le) catch unreachable;
    w.writeAll(name) catch unreachable;
    const cd_len: u32 = @as(u32, @intCast(w.end)) - cd_at;
    // End of central directory.
    w.writeInt(u32, 0x06054b50, le) catch unreachable;
    for ([_]u16{ 0, 0, 1, 1 }) |v| w.writeInt(u16, v, le) catch unreachable;
    for ([_]u32{ cd_len, cd_at }) |v| w.writeInt(u32, v, le) catch unreachable;
    w.writeInt(u16, 0, le) catch unreachable;
    return w.buffered();
}

test "the file menu opens Quick Look" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(actions.createEntry(f.w, "notes.txt", false));
    f.w.tabs.clearSelection(null);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try rightClickText(&tr, "notes.txt");
    try t.expect(tr.hasText("Quick Look"));
    try tr.clickText("Quick Look");
    tr.settle(0.3);
    try t.expect(f.w.ui.quick_look != null);
}

test "an archive file browses here, in a new tab, and 3MF says so" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var buf: [512]u8 = undefined;
    try writeFile(&f, "box.zip", tinyZip(&buf));
    try writeFile(&f, "part.3mf", tinyZip(&buf));
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try refresh(&f, &tr);
    try rightClickText(&tr, "part.3mf");
    try t.expect(tr.hasText("Browse 3MF contents"));
    tr.key(.escape);
    tr.settle(0.3);
    try rightClickText(&tr, "box.zip");
    try t.expect(tr.hasText("Browse archive"));
    try t.expect(!tr.hasText("Quick Look"));
    const n = f.w.tabs.tabs.items.len;
    try tr.clickText("Browse in new tab");
    tr.settle(0.3);
    try t.expectEqual(n + 1, f.w.tabs.tabs.items.len);
    try t.expect(app.paths.isArchiveView(f.w.tabs.currentPath()));
}

test "inside an archive: Quick Look, open externally, extract to the other pane" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var buf: [512]u8 = undefined;
    try writeFile(&f, "box.zip", tinyZip(&buf));
    try t.expect(actions.createEntry(f.w, "out", true));
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try refresh(&f, &tr);
    // Dual pane: the right pane shows "out", the left the archive.
    try f.w.tabs.toggleDualPane();
    const out = try f.path("out");
    defer t.allocator.free(out);
    const box = try f.path("box.zip");
    defer t.allocator.free(box);
    try f.w.tabs.navigate(out, .right, .{});
    f.w.tabs.setActivePane(.left);
    @import("../../glue/archive_ops.zig").browse(f.w, box, false, .left);
    tr.settle(0.3);
    try f.settle();
    tr.settle(0.5);
    try rightClickText(&tr, "in.txt");
    try t.expect(tr.hasText("Quick Look"));
    try t.expect(tr.hasText("Open externally"));
    try t.expect(tr.hasText("Extract to host folder"));
    try tr.clickText("Extract to other pane");
    tr.settle(0.3);
    try f.settle();
    tr.settle(0.3);
    const got = try f.path("out/in.txt");
    defer t.allocator.free(got);
    try t.expect(fs.exists(t.io, got));
    try rightClickText(&tr, "in.txt");
    try tr.clickText("Quick Look");
    tr.settle(0.3);
    try t.expect(f.w.ui.quick_look != null);
}

test "the blank menu has Undo / Redo and Group by" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(actions.createEntry(f.w, "a.txt", false));
    f.w.tabs.clearSelection(null);
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try f.ex.layouts.setGroupBy(f.root, .kind);
    tr.settle(0.2);
    tr.rightClick(700, 600);
    tr.settle(0.3);
    try t.expect(tr.hasText("Undo"));
    try t.expect(tr.hasText("Redo"));
    try t.expect(tr.hasText("Group by"));
    const g = tr.findText("Group by").?;
    tr.moveTo(g.x + g.w / 2, g.y + g.h / 2);
    tr.settle(0.5);
    try tr.clickText("(None)");
    tr.settle(0.3);
    try t.expectEqual(app.ordering.GroupBy.none, f.w.tabs.layout(null).group_by);
}

test "one conflict reads 1 of 1; toasts never show error names" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    const e: fs.FileEntry = .{ .name = "x.txt", .path = "/a/x.txt", .is_dir = false, .is_hidden = false, .size = 1, .modified_ms = 0, .extension = "txt", .kind = .file };
    try f.w.ui.askConflict(.{ .kind = .copy, .dest_dir = "/b", .source = e, .existing = e, .conflict_index = 0, .total_conflicts = 1 });
    tr.settle(0.3);
    try t.expect(tr.hasText("Conflict 1 of 1"));
    actions.answerConflict(f.w, .cancel, false);
    tr.settle(0.3);
    f.ex.toast(f.w, "OpenFailed", .@"error");
    f.ex.toast(f.w, "“a.txt” already exists.", .@"error");
    const items = f.w.ui.toasts.items.items;
    try t.expectEqualStrings("The operation could not be completed.", items[items.len - 2].message);
    try t.expectEqualStrings("“a.txt” already exists.", items[items.len - 1].message);
}

test "Home counts what it shows in the status bar" {
    defer theme.reset();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var tr: ui.Tester = undefined;
    try open(&tr, &f);
    defer tr.deinit();
    try f.w.tabs.navigate(app.paths.home_view, null, .{});
    tr.settle(0.3);
    const ex = f.ex;
    const n = ex.prefs.quick_grid.items.len + ex.prefs.favorites.items.len + ex.shared.drives.len + f.w.tabs.recent.items.len;
    var buf: [32]u8 = undefined;
    const want = if (n == 1) "1 item" else try std.fmt.bufPrint(&buf, "{d} items", .{n});
    try t.expect(tr.hasText(want));
}
