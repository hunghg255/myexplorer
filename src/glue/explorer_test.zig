//! Explorer model tests: a real temp dir through the real file backend.
//! Never the clipboard (no copy hook), never a window.
const std = @import("std");
const app = @import("../app/app.zig");
const fs = @import("../core/fs/fs.zig");
const Explorer = @import("explorer.zig").Explorer;
const Win = @import("window.zig").Win;
const actions = @import("actions.zig");
const Fake = @import("os_fake.zig").Fake;

const t = std.testing;

/// An explorer on the real backend with window "main" at a temp dir.
pub const Fixture = struct {
    tmp: t.TmpDir,
    root: [:0]u8,
    ex: *Explorer,
    w: *Win,
    /// The fake OS shell (its Recycle Bin in `<tmp>/.trash`).
    os: *Fake,

    pub fn init(f: *Fixture) !void {
        const gpa = t.allocator;
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.root = try f.tmp.dir.realPathFileAlloc(t.io, ".", gpa);
        errdefer gpa.free(f.root);
        f.os = try gpa.create(Fake);
        errdefer gpa.destroy(f.os);
        const trash = try std.fs.path.join(gpa, &.{ f.root, ".trash" });
        defer gpa.free(trash);
        f.os.* = try Fake.init(gpa, t.io, trash);
        errdefer f.os.deinit();
        f.ex = try Explorer.create(gpa, t.io, .{ .os = f.os.iface() });
        errdefer f.ex.destroy();
        f.ex.now_override = 1_000_000;
        f.w = try f.ex.attachWindow("main");
        try f.w.tabs.navigate(f.root, null, .{});
        f.w.sync();
    }

    pub fn deinit(f: *Fixture) void {
        f.settle() catch {};
        f.ex.destroy();
        f.os.deinit();
        t.allocator.destroy(f.os);
        t.allocator.free(f.root);
        f.tmp.cleanup();
    }

    /// `name` ('/'-separated) under the root, with native separators.
    pub fn path(f: *Fixture, name: []const u8) ![]u8 {
        const out = try std.fs.path.join(t.allocator, &.{ f.root, name });
        std.mem.replaceScalar(u8, out[f.root.len..], '/', std.fs.path.sep);
        return out;
    }

    /// Ticks until transfers and deletes finish (they run on threads).
    pub fn settle(f: *Fixture) !void {
        var n: usize = 0;
        while (f.ex.tasks.items.len > 0 or f.ex.deletes.items.len > 0 or f.ex.trash_jobs.items.len > 0) : (n += 1) {
            if (n > 5000) return error.Timeout;
            f.ex.tick();
            try t.io.sleep(.fromMilliseconds(2), .awake);
        }
        f.w.sync();
    }

    pub fn names(f: *Fixture, a: std.mem.Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (f.w.tabs.visibleEntries(null)) |e| try out.append(a, e.name);
        return out.items;
    }

    pub fn has(f: *Fixture, name: []const u8) bool {
        for (f.w.tabs.visibleEntries(null)) |e| if (std.mem.eql(u8, e.name, name)) return true;
        return false;
    }

    pub fn select(f: *Fixture, name: []const u8) !void {
        const p = try f.path(name);
        defer t.allocator.free(p);
        try f.w.tabs.selectOnly(p, null);
    }
};

test "create, rename, copy/paste and delete through the model" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(actions.createEntry(f.w, "Folder A", true));
    try t.expect(actions.createEntry(f.w, "note.txt", false));
    f.w.sync();
    try t.expect(f.has("Folder A"));
    try t.expect(f.has("note.txt"));
    // Blank names are refused with a toast.
    try t.expect(!actions.createEntry(f.w, "   ", true));

    // Rename note.txt -> renamed.txt.
    try f.select("note.txt");
    actions.startRename(f.w);
    try f.w.ui.setInlineDraft("renamed.txt");
    actions.commitRename(f.w);
    f.w.sync();
    try t.expect(f.has("renamed.txt"));
    try t.expect(!f.has("note.txt"));

    // Copy renamed.txt, paste into Folder A.
    try f.select("renamed.txt");
    actions.setClipboard(f.w, .copy);
    const folder = try f.path("Folder A");
    defer t.allocator.free(folder);
    try f.w.tabs.navigate(folder, null, .{});
    f.w.sync();
    actions.paste(f.w);
    try f.settle();
    try t.expect(f.has("renamed.txt"));

    // Delete it again (permanent, after confirm).
    const copy = try std.fs.path.join(t.allocator, &.{ folder, "renamed.txt" });
    defer t.allocator.free(copy);
    try f.w.tabs.selectOnly(copy, null);
    actions.requestDelete(f.w);
    try t.expect(f.w.confirm != null);
    actions.confirmDelete(f.w);
    try f.settle();
    try t.expect(!f.has("renamed.txt"));
    try t.expect(!fs.exists(t.io, copy));
}

test "back, forward, up and tabs open/close/reopen" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(actions.createEntry(f.w, "sub", true));
    const sub = try f.path("sub");
    defer t.allocator.free(sub);
    try f.w.tabs.navigate(sub, null, .{});
    try t.expectEqualStrings(sub, f.w.tabs.currentPath());
    try f.w.tabs.goBack(null);
    try t.expectEqualStrings(f.root, f.w.tabs.currentPath());
    try f.w.tabs.goForward(null);
    try t.expectEqualStrings(sub, f.w.tabs.currentPath());
    try f.w.tabs.goUp(null);
    try t.expectEqualStrings(f.root, f.w.tabs.currentPath());

    const before = f.w.tabs.tabs.items.len;
    try f.w.tabs.openNewTab(sub, null);
    try t.expectEqual(before + 1, f.w.tabs.tabs.items.len);
    try t.expectEqualStrings(sub, f.w.tabs.currentPath());
    try f.w.tabs.closeTab(f.w.tabs.activeTab().id);
    try t.expectEqual(before, f.w.tabs.tabs.items.len);
    try t.expect(f.w.tabs.canReopenClosedTab());
    try f.w.tabs.reopenClosedTab();
    try t.expectEqual(before + 1, f.w.tabs.tabs.items.len);
    try t.expectEqualStrings(sub, f.w.tabs.currentPath());
}

test "view mode and sorting come from the folder layouts" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(actions.createEntry(f.w, "b.txt", false));
    try t.expect(actions.createEntry(f.w, "a.txt", false));
    try t.expect(actions.createEntry(f.w, "zdir", true));
    f.w.sync();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const n1 = try f.names(arena.allocator());
    try t.expectEqualStrings("zdir", n1[0]);
    try t.expectEqualStrings("a.txt", n1[1]);

    try f.ex.layouts.setSortDirection(f.root, .desc);
    f.w.sync();
    const n2 = try f.names(arena.allocator());
    // Descending: b.txt now comes before a.txt.
    const ia = for (n2, 0..) |n, i| {
        if (std.mem.eql(u8, n, "a.txt")) break i;
    } else unreachable;
    const ib = for (n2, 0..) |n, i| {
        if (std.mem.eql(u8, n, "b.txt")) break i;
    } else unreachable;
    try t.expect(ib < ia);

    try f.ex.layouts.setViewMode(f.root, .grid);
    try t.expectEqual(app.folder_layouts.ViewMode.grid, f.w.tabs.layout(null).view_mode);
}

test "a second window opens and closes on the model" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.ex.openWindow(.{ .initial_path = f.root });
    try t.expectEqual(@as(usize, 2), f.ex.wins.items.len);
    const second = f.ex.wins.items[1];
    try t.expectEqualStrings(f.root, second.tabs.currentPath());
    f.ex.requestClose(second);
    try t.expectEqual(@as(usize, 1), f.ex.wins.items.len);
}
